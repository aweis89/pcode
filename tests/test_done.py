import asyncio
import subprocess
from dataclasses import replace
from types import SimpleNamespace

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.messages import ModelRequest, ModelResponse, TextPart, ToolCallPart, UserPromptPart

from pcode import done as d
from pcode.extensions import done as ext
from pcode.tasks import TaskStore


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    monkeypatch.setattr(d, "trusted_checks", lambda workspace: True)


def script(directory, name, body):
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / name
    path.write_text("#!/bin/sh\n" + body + "\n")
    path.chmod(0o755)
    return path


def git_repo(path):
    path.mkdir(parents=True, exist_ok=True)
    for args in (
        ["init", "-q", "-b", "main"],
        ["config", "user.email", "t@example.com"],
        ["config", "user.name", "t"],
        ["commit", "-q", "--allow-empty", "-m", "init"],
    ):
        subprocess.run(["git", *args], cwd=path, check=True)
    return path


def test_definition_parses_prose_and_checks_with_placeholders():
    definition = d.parse_definition(
        "Merged and deployed.\n\nchecks:\n- clean-tree\n- deployed staging {commit}\n"
        "- pr-merged {pr} --repo {repo}/x\n"
    )
    assert definition.text == "Merged and deployed."
    assert [str(c) for c in definition.checks] == [
        "clean-tree",
        "deployed staging {commit}",
        "pr-merged {pr} --repo {repo}/x",
    ]
    assert definition.facts == ("commit", "pr", "repo")
    check = definition.checks[2]
    assert check.argv({"pr": "482", "repo": "a b"}) == ["482", "--repo", "a b/x"]
    assert "report fact `pr`, `repo`" in definition.render()


def test_overrides_add_to_or_replace_the_default():
    base = d.parse_definition("Merged.\nchecks:\n- merged main")
    known = {"merged", "pr-open"}.__contains__
    added = d.Override.parse("+ deployed to staging; pr-open {pr}").apply(base, known)
    assert added.text == "Merged.\n\ndeployed to staging"
    assert [c.name for c in added.checks] == ["merged", "pr-open"]
    replaced = d.Override.parse("= PR opened, do not merge").apply(base, known)
    assert replaced.text == "PR opened, do not merge" and replaced.checks == ()
    assert d.Override.parse("just text").mode == "+"
    assert d.Override.parse("  ") is None


def test_project_definition_wins_over_the_user_one(tmp_path):
    (tmp_path / "config").mkdir()
    (tmp_path / "config" / "done.md").write_text("User default.")
    assert d.default_definition(tmp_path).text == "User default."
    (tmp_path / ".pcode").mkdir()
    (tmp_path / ".pcode" / "done.md").write_text("Project default.")
    assert d.default_definition(tmp_path).sources == (".pcode/done.md",)


def test_checks_pass_pend_fail_and_get_facts_as_argv(tmp_path):
    checks = tmp_path / ".pcode" / "checks"
    script(checks, "ok", 'echo "got $1 on $PCODE_BRANCH"')
    script(checks, "later", 'echo "CI running"; exit 75')
    script(checks, "bad", 'echo "nope"; echo detail; exit 3')
    git_repo(tmp_path)
    definition = d.parse_definition(
        "checks:\n- ok {pr}\n- later\n- bad\n- missing-check\n- ok {other}"
    )
    results = asyncio.run(d.run_checks(definition, {"pr": "4; rm -rf /"}, tmp_path, "s1"))
    assert [(r.status, r.message) for r in results] == [
        ("passed", "got 4; rm -rf / on main"),
        ("pending", "CI running"),
        ("failed", "nope"),
        ("failed", "No check named 'missing-check'"),
        ("failed", "Missing fact other"),
    ]
    assert results[2].output == "nope\ndetail"


def test_untrusted_repo_checks_are_ignored_but_user_and_builtin_ones_run(tmp_path, monkeypatch):
    monkeypatch.setattr(d, "trusted_checks", lambda workspace: False)
    script(tmp_path / ".pcode" / "checks", "repo-only", "exit 0")
    script(tmp_path / "config" / "checks", "mine", "exit 0")
    assert d.resolve_check("repo-only", tmp_path) is None
    assert d.resolve_check("mine", tmp_path) is not None
    assert d.resolve_check("clean-tree", tmp_path)[:2] == ["sh", "-c"]
    assert d.resolve_check("../escape", tmp_path) is None
    assert "mine" in d.available_checks(tmp_path)


def test_builtin_clean_tree_and_merged(tmp_path):
    repo = git_repo(tmp_path / "repo")
    run = lambda line: asyncio.run(  # noqa: E731
        d.run_checks(d.parse_definition(f"checks:\n- {line}"), {}, repo, "s")
    )[0]
    assert run("clean-tree").status == "passed"
    (repo / "f").write_text("x")
    dirty = run("clean-tree")
    assert dirty.status == "failed" and "?? f" in dirty.output
    assert run("merged main").status == "passed"
    subprocess.run(["git", "checkout", "-q", "-b", "feature"], cwd=repo, check=True)
    subprocess.run(["git", "add", "f"], cwd=repo, check=True)
    subprocess.run(["git", "commit", "-q", "-m", "f"], cwd=repo, check=True)
    assert run("merged main").status == "failed"


def test_task_fields_round_trip_and_clear(tmp_path):
    store = TaskStore(tmp_path)
    task = store.create("Ship it")
    store.bind_session(task.id, "sess")
    verdict = d.Verdict("blocked", "needs a token", needs="GH token")
    store.set_session_fields("sess", d.task_fields(verdict))
    extra = dict(store.get(task.id).extra)
    assert extra["verdict"] == "blocked" and extra["verdict_needs"] == "GH token"
    assert "verdict_verified" not in extra
    store.set_session_fields("sess", d.task_fields(None), done=True)
    again = store.get(task.id)
    assert again.done and not any(k.startswith("verdict") for k, _ in again.extra)


# The extension


class FakeAPI:
    def __init__(self, workspace, session_dir):
        self.workspace = workspace
        self.session_dir = session_dir
        self.id = "pcode.ext.done"
        self.is_worker = False
        self.notes = []
        self.ui = SimpleNamespace(notify=lambda text, level="info": self.notes.append(text))
        self.commands = {}
        self.capabilities = []
        self.hook = {}
        self.closers = []
        self.hooks = SimpleNamespace(on=self)

    def __getattr__(self, name):
        if name.startswith(("before_", "after_")) or name == "run":

            def register(fn):
                self.hook[name] = fn
                return fn

            return register
        raise AttributeError(name)

    def add_capability(self, capability):
        self.capabilities.append(capability)

    def register_command(self, name, description, handler, **_):
        self.commands[name] = handler

    def on_close(self, fn):
        self.closers.append(fn)
        return fn

    @property
    def report_status(self):
        toolset = self.capabilities[0].get_toolset()
        return toolset.tools["report_status"].function


def ctx(run_id="r1"):
    return SimpleNamespace(
        agent=SimpleNamespace(name="pcode"),
        run_id=run_id,
        conversation_id="sess",
        messages=[],
        retry=0,
        max_retries=2,
    )


@pytest.fixture
def api(tmp_path):
    workspace = git_repo(tmp_path / "repo")
    sessions = tmp_path / "sessions"
    (sessions / "sess").mkdir(parents=True)
    api = FakeAPI(workspace, sessions)
    return api


def setup(api, definition=""):
    if definition:
        (api.workspace / ".pcode").mkdir(exist_ok=True)
        (api.workspace / ".pcode" / "done.md").write_text(definition)
    ext.setup(api)
    return api


def test_report_done_runs_checks_and_closes_the_bound_task(api):
    script(api.workspace / ".pcode" / "checks", "pr-merged", '[ "$1" = 7 ] || exit 1; echo merged')
    setup(api, "PR merged.\nchecks:\n- pr-merged {pr}")
    assert "Definition of done (from .pcode/done.md)" in api.capabilities[0].get_instructions()[0]
    store = TaskStore(api.workspace)
    task = store.create("Feature")
    store.bind_session(task.id, "sess")

    report = lambda **kw: asyncio.run(api.report_status(ctx(), **kw))  # noqa: E731
    assert "requires facts `pr`" in report(status="done", reason="shipped")
    reply = report(status="done", reason="shipped", facts={"pr": "8"})
    assert reply.startswith("Not done; checks failed")
    assert not store.get(task.id).done
    reply = report(status="done", reason="shipped", facts={"pr": 7})
    assert reply.startswith("Recorded as done (verified)")
    task = store.get(task.id)
    assert task.done and dict(task.extra)["verdict_verified"] == "true"
    verdict = d.load_verdict(api.session_dir, "sess")
    assert verdict.verified and verdict.facts == {"pr": "7"}


def test_repeated_check_failures_record_stuck(api):
    script(api.workspace / ".pcode" / "checks", "never", "echo red; exit 1")
    setup(api, "checks:\n- never")
    for _ in range(ext.MAX_FAILED_REPORTS - 1):
        assert "Not done" in asyncio.run(api.report_status(ctx(), status="done", reason="x"))
    reply = asyncio.run(api.report_status(ctx(), status="done", reason="x"))
    assert reply.startswith("Recorded as stuck")
    assert d.load_verdict(api.session_dir, "sess").status == "stuck"


def test_pending_check_waits_and_rechecks_until_done(api, monkeypatch):
    flag = api.workspace / "deployed"
    script(api.workspace / ".pcode" / "checks", "deploy", f'[ -e "{flag}" ] || exit 75; echo live')
    setup(api, "checks:\n- deploy")
    monkeypatch.setattr(ext, "RECHECK_SECONDS", 0.01)

    async def scenario():
        reply = await api.report_status(ctx(), status="done", reason="rolling out")
        assert reply.startswith("Recorded as waiting")
        assert d.load_verdict(api.session_dir, "sess").status == "waiting"
        flag.write_text("")
        for _ in range(200):
            await asyncio.sleep(0.02)
            if d.load_verdict(api.session_dir, "sess").status == "done":
                break
        for closer in api.closers:
            await closer()

    asyncio.run(scenario())
    verdict = d.load_verdict(api.session_dir, "sess")
    assert verdict.status == "done" and verdict.verified and verdict.reason == "rolling out"


def response(*parts):
    return ModelResponse(parts=list(parts))


def test_turn_that_changed_files_is_nudged_once_for_a_verdict(api):
    setup(api, "Merged.")
    after_tool = api.hook["after_tool_execute"]
    after_model = api.hook["after_model_request"]
    end = response(TextPart("all done"))

    def model(c, resp=end):
        return asyncio.run(after_model(c, request_context=None, response=resp))

    # Nothing changed: no nudge.
    assert model(ctx()) is end
    shell = SimpleNamespace(name="shell")
    asyncio.run(after_tool(ctx(), call=None, tool_def=shell, args={"command": "ls"}, result="."))
    assert model(ctx()) is end
    asyncio.run(
        after_tool(ctx(), call=None, tool_def=shell, args={"command": "git commit -m x"}, result="")
    )
    # A tool call is not the end of the turn.
    call = response(ToolCallPart("grep", {}))
    assert model(ctx(), call) is call
    with pytest.raises(ModelRetry):
        model(ctx())
    assert model(ctx()) is end  # Only once per run.
    # A side question never is.
    side = ctx("r2")
    side.agent.name = "worker"
    edit = SimpleNamespace(name="edit_file")
    asyncio.run(after_tool(side, call=None, tool_def=edit, args={}, result=""))
    assert model(side) is end


def test_no_definition_and_no_task_means_no_nudge(api):
    setup(api)
    assert api.capabilities[0].get_instructions()[0] == ext.DORMANT
    edit = SimpleNamespace(name="edit_file")
    asyncio.run(api.hook["after_tool_execute"](ctx(), call=None, tool_def=edit, args={}, result=""))
    end = response(TextPart("ok"))
    assert asyncio.run(api.hook["after_model_request"](ctx(), request_context=None, response=end))


def test_new_changes_clear_the_last_verdict_and_reopen_its_task(api):
    setup(api)
    store = TaskStore(api.workspace)
    task = store.create("Feature")
    store.bind_session(task.id, "sess")
    asyncio.run(api.report_status(ctx(), status="done", reason="did it"))
    assert store.get(task.id).done  # No checks: the claim closes it.
    edit = SimpleNamespace(name="write_file")
    asyncio.run(
        api.hook["after_tool_execute"](ctx("r2"), call=None, tool_def=edit, args={}, result="")
    )
    assert d.load_verdict(api.session_dir, "sess") is None
    assert not store.get(task.id).done


def test_done_command_overrides_and_tells_the_model_once(api):
    setup(api, "Merged.\nchecks:\n- merged main")
    note = api.hook["before_model_request"]

    def send():
        request = ModelRequest(parts=[UserPromptPart("go")])
        c = ctx()
        c.messages = [request]
        asyncio.run(note(c, SimpleNamespace(messages=[request])))
        return [p.content for p in request.parts[1:]]

    assert send() == []  # Learns the session id.
    api.commands["/done"]("= PR opened; clean-tree")
    assert "PR opened" in api.notes[-1]
    [text] = send()
    assert "PR opened" in text and "`clean-tree`" in text and "merged main" not in text
    assert send() == []
    assert d.load_override(api.session_dir, "sess") == d.Override("=", "PR opened; clean-tree")
    api.commands["/done"]("reset")
    [text] = send()
    assert "merged main" in text
    assert d.load_override(api.session_dir, "sess") is None
    api.commands["/done"]("")
    assert api.notes[-1].startswith("Definition of done:")


def test_facts_that_look_like_options_are_refused(tmp_path):
    script(tmp_path / ".pcode" / "checks", "ok", "exit 0")
    definition = d.parse_definition("checks:\n- ok {branch}")
    [result] = asyncio.run(d.run_checks(definition, {"branch": "--upload-pack=x"}, tmp_path, "s"))
    assert result.status == "failed" and "must not start with '-'" in result.message


def test_untrusted_repo_definition_keeps_prose_but_drops_checks(tmp_path, monkeypatch):
    monkeypatch.setattr(d, "trusted_checks", lambda workspace: False)
    (tmp_path / ".pcode").mkdir()
    (tmp_path / ".pcode" / "done.md").write_text("Merged.\nchecks:\n- merged --upload-pack=x")
    definition = d.default_definition(tmp_path)
    assert definition.text == "Merged." and definition.checks == ()


def test_missing_facts_do_not_count_as_a_report(api):
    setup(api, "checks:\n- clean-tree {pr}")
    edit = SimpleNamespace(name="edit_file")
    asyncio.run(api.hook["after_tool_execute"](ctx(), call=None, tool_def=edit, args={}, result=""))
    assert "requires facts" in asyncio.run(api.report_status(ctx(), status="done", reason="x"))
    end = response(TextPart("bye"))
    with pytest.raises(ModelRetry):
        asyncio.run(api.hook["after_model_request"](ctx(), request_context=None, response=end))


def test_nudge_leaves_the_last_output_retry_alone(api):
    setup(api, "Merged.")
    edit = SimpleNamespace(name="edit_file")
    asyncio.run(api.hook["after_tool_execute"](ctx(), call=None, tool_def=edit, args={}, result=""))
    end = response(TextPart("bye"))
    spent = ctx()
    spent.retry = 1
    assert asyncio.run(api.hook["after_model_request"](spent, request_context=None, response=end))


def test_done_before_the_first_request_survives(api):
    setup(api)
    api.commands["/done"]("+ deployed")
    assert "deployed" in api.notes[-1]
    request = ModelRequest(parts=[UserPromptPart("go")])
    c = ctx()
    c.messages = [request]
    asyncio.run(api.hook["before_model_request"](c, SimpleNamespace(messages=[request])))
    assert "deployed" in request.parts[-1].content
    assert d.load_override(api.session_dir, "sess") == d.Override("+", "deployed")


def test_a_board_task_session_is_told_once_what_done_means(api):
    setup(api)
    store = TaskStore(api.workspace)
    task = store.create("Feature")
    store.bind_session(task.id, "sess")
    store.set_session_fields("sess", {"done_when": "PR opened"})

    def send():
        request = ModelRequest(parts=[UserPromptPart("go")])
        c = ctx()
        c.messages = [request]
        asyncio.run(api.hook["before_model_request"](c, SimpleNamespace(messages=[request])))
        return [p.content for p in request.parts[1:]]

    [note] = send()
    assert "board" in note and "PR opened" in note and "report_status" in note
    assert send() == []


def real_agent(api, script_steps):
    from pydantic_ai import Agent
    from pydantic_ai.models.function import FunctionModel

    from pcode.agent import tool_retries
    from pcode.ext import ExtensionAPI, ExtensionUI

    real = ExtensionAPI("done", api.workspace, ExtensionUI(), session_dir=api.session_dir)
    ext.setup(real)
    api.real = real
    seen = []

    def model(messages, info):
        seen.append(messages[-1])
        step = script_steps[len(seen) - 1]
        if isinstance(step, BaseException):
            raise step
        return step

    agent = Agent(FunctionModel(model), capabilities=real.capabilities(), retries=tool_retries())

    @agent.tool_plain
    def edit_file(path: str) -> str:
        return "edited"

    @agent.tool_plain
    def shell(command: str) -> str:
        if command.startswith("touch "):
            (api.workspace / command.split()[1]).write_text("")
        return ""

    return agent, seen


def test_real_run_nudges_then_records(api):
    (api.workspace / ".pcode").mkdir()
    (api.workspace / ".pcode" / "done.md").write_text("Merged.")
    agent, seen = real_agent(
        api,
        [
            response(ToolCallPart("edit_file", {"path": "x"})),
            response(TextPart("All done!")),
            response(ToolCallPart("report_status", {"status": "done", "reason": "edited"})),
            response(),  # An empty response still gets its own retry after the nudge.
            response(TextPart("ok")),
        ],
    )
    result = asyncio.run(agent.run("do it", conversation_id="sess"))
    assert result.output == "ok"
    assert d.load_verdict(api.session_dir, "sess").reason == "edited"


def test_real_run_with_a_spent_retry_is_not_nudged_into_failure(api):
    (api.workspace / ".pcode").mkdir()
    (api.workspace / ".pcode" / "done.md").write_text("Merged.")
    agent, seen = real_agent(
        api,
        [
            response(ToolCallPart("edit_file", {"path": "x"})),
            response(),
            response(TextPart("All done!")),
        ],
    )
    result = asyncio.run(agent.run("do it", conversation_id="sess"))
    assert result.output == "All done!"


def run(api, steps, prompt="Fix the export button"):
    agent, _ = real_agent(api, steps)
    return asyncio.run(agent.run(prompt, conversation_id="sess"))


def bound(api):
    return TaskStore(api.workspace).tasks_for_session("sess")


EDIT = response(ToolCallPart("edit_file", {"path": "x"}))


def report(status, reason="r"):
    return response(ToolCallPart("report_status", {"status": status, "reason": reason}))


def test_unreported_turn_files_one_auto_task_where_done_is_defined(api):
    (api.workspace / ".pcode").mkdir()
    (api.workspace / ".pcode" / "done.md").write_text("Merged.")
    for _ in range(2):  # The model ignores the nudge both times.
        run(api, [EDIT, response(TextPart("bye")), response(TextPart("bye"))])
    [task] = bound(api)
    extra = dict(task.extra)
    assert task.title == "Fix the export button" and not task.done
    assert extra["auto"] == "true" and extra["verdict"] == "unreported"
    assert "without a verdict" in task.body


def test_unreported_without_a_definition_files_nothing(api):
    run(api, [EDIT, response(TextPart("bye"))])
    assert bound(api) == []


def test_blocked_verdict_files_a_task(api):
    define(api)
    run(api, [EDIT, report("blocked", "needs a token"), response(TextPart("ok"))])
    [task] = bound(api)
    assert dict(task.extra)["verdict"] == "blocked"
    assert dict(task.extra)["verdict_reason"] == "needs a token"


def test_done_and_chat_turns_file_nothing(api):
    run(api, [EDIT, report("done"), response(TextPart("ok"))])
    run(api, [report("blocked"), response(TextPart("ok"))])  # No changes: chat.
    assert bound(api) == []


def test_a_later_done_closes_the_auto_task(api):
    define(api)
    run(api, [EDIT, report("stuck"), response(TextPart("ok"))])
    run(api, [EDIT, report("done", "fixed"), response(TextPart("ok"))])
    [task] = bound(api)
    assert task.done and dict(task.extra)["verdict"] == "done"


def test_shell_changes_are_seen_through_git(api):
    define(api)
    run(
        api,
        [
            response(ToolCallPart("shell", {"command": "touch new.txt"})),
            report("waiting"),
            response(TextPart("ok")),
        ],
    )
    [task] = bound(api)
    assert dict(task.extra)["verdict"] == "waiting"


def test_untrack_removes_the_auto_task_and_sticks_until_track(api):
    define(api)
    run(api, [EDIT, report("stuck"), response(TextPart("ok"))])
    assert len(bound(api)) == 1
    api.real.commands[0].handler("untrack")
    assert bound(api) == []
    run(api, [EDIT, report("stuck"), response(TextPart("ok"))])
    assert bound(api) == []
    api.real.commands[0].handler("track")
    [task] = bound(api)
    assert dict(task.extra)["auto"] == "true"


def test_a_card_dropped_to_backlog_stops_new_ones(api):
    define(api)
    store = TaskStore(api.workspace)
    store.set_session_fields("none", {})
    task = store.create("Mine")
    store.save(replace(task, extra=(("unbound_from", "sess"),)))
    run(api, [EDIT, report("stuck"), response(TextPart("ok"))])
    assert bound(api) == []
    api.real.commands[0].handler("track")  # Rebinds the dropped card, not a new one.
    [again] = bound(api)
    assert again.id == task.id and "unbound_from" not in dict(again.extra)


def define(api, text="Merged."):
    (api.workspace / ".pcode").mkdir(exist_ok=True)
    (api.workspace / ".pcode" / "done.md").write_text(text)


def turns(api, *scripts, monkeypatch, wait=0.0):
    """Run each script as a turn of one session in one event loop; errors are kept."""
    monkeypatch.setattr(ext, "FOLLOW_UP_SECONDS", 0.05)
    errors = []

    async def scenario():
        agent, seen = real_agent(api, [step for script in scripts for step in script])
        for _ in scripts:
            try:
                await agent.run("Fix the export button", conversation_id="sess")
            except BaseException as error:  # noqa: BLE001
                errors.append(type(error))
        await asyncio.sleep(wait)

    asyncio.run(scenario())
    return errors


def test_failed_turn_with_changes_files_a_task_once_nothing_retries(api, monkeypatch):
    define(api)
    errors = turns(
        api, [EDIT, RuntimeError("provider exploded")], monkeypatch=monkeypatch, wait=0.3
    )
    assert errors == [RuntimeError]
    [task] = bound(api)
    assert dict(task.extra)["verdict"] == "failed"
    assert "provider exploded" in dict(task.extra)["verdict_reason"]


def test_interrupted_turn_with_changes_files_a_task(api, monkeypatch):
    define(api)
    errors = turns(api, [EDIT, asyncio.CancelledError()], monkeypatch=monkeypatch, wait=0.3)
    assert errors == [asyncio.CancelledError]
    [task] = bound(api)
    assert dict(task.extra)["verdict"] == "interrupted"


def test_a_retried_run_carries_the_changes_and_files_no_failure(api, monkeypatch):
    define(api)
    turns(
        api,
        [EDIT, RuntimeError("overloaded")],
        # pcode's retry re-runs the turn: it only writes the summary, and reports.
        [report("blocked", "needs review"), response(TextPart("ok"))],
        monkeypatch=monkeypatch,
        wait=0.3,
    )
    [task] = bound(api)
    assert dict(task.extra)["verdict"] == "blocked"


def test_a_failure_after_done_keeps_the_card_closed(api, monkeypatch):
    define(api)
    errors = turns(
        api, [EDIT, report("done"), RuntimeError("late")], monkeypatch=monkeypatch, wait=0.3
    )
    assert errors == [RuntimeError] and bound(api) == []


def test_failures_file_nothing_where_verdicts_are_not_asked_for(api, monkeypatch):
    turns(api, [EDIT, RuntimeError("x")], monkeypatch=monkeypatch, wait=0.3)
    assert bound(api) == []


def test_another_writer_during_a_read_only_turn_is_not_a_change(api, monkeypatch):
    define(api)
    (api.workspace / "theirs.txt").write_text("another session")
    turns(
        api,
        [response(ToolCallPart("shell", {"command": "ls"})), response(TextPart("ok"))],
        monkeypatch=monkeypatch,
    )
    assert bound(api) == []
