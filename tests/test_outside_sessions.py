"""Copying other coding tools' sessions into pcode, and catching up with them."""

import asyncio
import json
import os
import subprocess
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from pydantic_ai.messages import ModelRequest, ModelResponse, TextPart, ToolCallPart, ToolReturnPart

from pcode.outside import cli, own, readers, store
from pcode.outside.readers import Found, OutsideError
from pcode.outside.turns import Call, Say, Turn, model_messages, rows, translated
from pcode.sessions import SavedSession, list_sessions

CLAUDE_ID = "11111111-2222-4333-8444-555555555555"
CODEX_ID = "019aaaaa-bbbb-7ccc-8ddd-eeeeeeeeeeee"


def uid(number: int) -> str:
    return f"00000000-0000-4000-8000-{number:012d}"


class ClaudeLog:
    """A Claude Code transcript, written as the CLI writes one."""

    def __init__(self, home: Path, cwd: Path, entrypoint: str = "cli") -> None:
        import re

        self.cwd, self.entrypoint = cwd, entrypoint
        folder = home / "projects" / re.sub(r"[^a-zA-Z0-9]", "-", str(cwd.resolve()))
        folder.mkdir(parents=True, exist_ok=True)
        self.path = folder / f"{CLAUDE_ID}.jsonl"
        self.count = 0
        self.last = None

    def add(self, kind: str, parent: str | None = None, **fields) -> str:
        self.count += 1
        row = {
            "type": kind,
            "uuid": uid(self.count),
            "parentUuid": parent or self.last,
            "sessionId": CLAUDE_ID,
            "isSidechain": False,
            "cwd": str(self.cwd.resolve()),
            "entrypoint": self.entrypoint,
            "gitBranch": "main",
            "timestamp": f"2026-12-01T10:00:{self.count:02d}.000Z",
            **fields,
        }
        with self.path.open("a") as file:
            file.write(json.dumps(row) + "\n")
        self.last = row["uuid"]
        return self.last

    def user(self, content, **fields) -> str:
        return self.add("user", message={"role": "user", "content": content}, **fields)

    def assistant(self, *blocks, **fields) -> str:
        message = {"role": "assistant", "id": f"msg_{self.count}", "content": list(blocks)}
        return self.add("assistant", message=message, **fields)

    def said(self, text: str) -> str:
        return self.assistant({"type": "text", "text": text})

    def ran(self, name: str, args: dict, output, identity="toolu_1", error=False) -> None:
        self.assistant({"type": "tool_use", "id": identity, "name": name, "input": args})
        block = {"type": "tool_result", "tool_use_id": identity, "content": output}
        self.user([{**block, "is_error": error}])


@pytest.fixture
def project(tmp_path, monkeypatch):
    path = tmp_path / "project"
    path.mkdir()
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", str(tmp_path / "claude"))
    monkeypatch.setenv("CODEX_HOME", str(tmp_path / "codex"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setattr(readers.shutil, "which", lambda name: None)
    return path


@pytest.fixture
def claude(project, tmp_path):
    log = ClaudeLog(tmp_path / "claude", project)
    log.user("Fix the parser")
    log.ran("Bash", {"command": "make test", "description": "Run tests"}, "1 failed")
    log.said("Fixed it.")
    return log


def test_claude_turns_leave_out_what_the_user_did_not_write(claude):
    claude.user("<local-command-stdout>noise</local-command-stdout>")
    claude.user([{"type": "text", "text": "[Request interrupted by user]"}])
    claude.user("<command-name>/review</command-name><command-args>all</command-args>")
    claude.add(
        "attachment",
        attachment={"type": "queued_command", "prompt": "and the docs", "commandMode": "prompt"},
    )
    claude.said("Reviewed.")
    turns = readers.claude_turns(CLAUDE_ID)
    assert [turn.prompt for turn in turns] == ["Fix the parser", "/review all", "and the docs"]
    call, said = turns[0].steps
    assert (call.name, call.args) == ("shell", {"command": "make test", "purpose": "Run tests"})
    assert call.output == "1 failed" and said == Say("Fixed it.")
    assert turns[-1].key == claude.last


def test_claude_turns_after_a_message_continue_a_turn_that_was_still_running(claude):
    seen = claude.last
    assert readers.claude_turns(CLAUDE_ID, seen) == []
    claude.said("One more thing.")
    claude.user("Thanks")
    first, second = readers.claude_turns(CLAUDE_ID, seen)
    assert first.steps == [Say("One more thing.")] and second.prompt == "Thanks"


def test_a_claude_session_rewound_past_the_copy_says_so(claude):
    seen = claude.last
    claude.user("Instead, revert it", parent=uid(1))
    claude.said("Reverted.")
    with pytest.raises(OutsideError, match="rewound"):
        readers.claude_turns(CLAUDE_ID, seen)


def test_a_compacted_claude_session_is_read_whole(claude):
    seen = claude.last
    claude.user("Before the compaction")
    before = claude.said("Done before.")
    claude.last = None
    claude.add("system", subtype="compact_boundary", logicalParentUuid=before)
    claude.user("Summary of it all", isCompactSummary=True)
    claude.user("After it")
    claude.said("Done after.")
    prompts = ["Fix the parser", "Before the compaction", "After it"]
    assert [turn.prompt for turn in readers.claude_turns(CLAUDE_ID)] == prompts
    assert [turn.prompt for turn in readers.claude_turns(CLAUDE_ID, seen)] == prompts[1:]


def test_a_claude_call_still_running_comes_over_with_its_result(claude):
    claude.user("Run both")
    seen = claude.said("Running.")
    for name in ("a", "b"):
        claude.assistant(
            {"type": "tool_use", "id": name, "name": "Bash", "input": {"command": name}}
        )
    claude.user([{"type": "tool_result", "tool_use_id": "b", "content": "out b"}])
    turn = readers.claude_turns(CLAUDE_ID)[-1]
    assert turn.key == seen and turn.steps == [Say("Running.")]
    claude.user([{"type": "tool_result", "tool_use_id": "a", "content": "out a"}])
    (rest,) = readers.claude_turns(CLAUDE_ID, seen)
    assert [(call.args["command"], call.output) for call in rest.steps] == [
        ("a", "out a"),
        ("b", "out b"),
    ]


@pytest.mark.parametrize("identity", ["../../etc/passwd", "*", ""])
def test_an_id_cannot_name_another_file(claude, identity):
    assert readers.claude_file(identity) is None and readers.codex_file(identity) is None


def test_listing_leaves_out_sessions_run_through_the_sdk(claude, project):
    listed = asyncio.run(store.find(project)).sessions
    assert [item.found.ref for item in listed] == [f"claude:{CLAUDE_ID}"]
    text = claude.path.read_text().replace('"cli"', '"sdk-py"')
    claude.path.write_text(text)
    assert asyncio.run(store.find(project)).sessions == []


def write_codex(home: Path, cwd: Path, *, source="cli", compress=False) -> None:
    def item(**payload):
        return {"timestamp": "2026-12-01T10:00:00Z", "type": "response_item", "payload": payload}

    def message(role, text):
        kind = "output_text" if role == "assistant" else "input_text"
        return item(type="message", role=role, content=[{"type": kind, "text": text}])

    lines = [
        {
            "type": "session_meta",
            "payload": {"id": CODEX_ID, "cwd": str(cwd), "source": source, "git": {"branch": "x"}},
        },
        message("user", "<environment_context>\n  <cwd>/x</cwd>\n</environment_context>"),
        message("user", "List the files"),
        item(
            type="function_call",
            name="shell",
            arguments=json.dumps({"command": ["bash", "-lc", "ls"]}),
            call_id="call_1",
        ),
        item(type="function_call_output", call_id="call_1", output="a.py"),
        item(type="custom_tool_call", name="apply_patch", input="*** Begin Patch", call_id="c2"),
        item(type="custom_tool_call_output", call_id="c2", output="ok"),
        message("assistant", "There is a.py."),
    ]
    data = "".join(json.dumps(line) + "\n" for line in lines).encode()
    folder = home / "sessions" / "2026" / "12" / "01"
    folder.mkdir(parents=True)
    name = f"rollout-2026-12-01T10-00-00-{CODEX_ID}.jsonl"
    if compress:
        from compression import zstd

        name, data = name + ".zst", zstd.compress(data)
    (folder / name).write_bytes(data)


@pytest.mark.parametrize("compress", [False, True])
def test_codex_sessions_are_listed_and_read(project, tmp_path, compress):
    write_codex(tmp_path / "codex", project, compress=compress)
    (item,) = asyncio.run(store.find(project)).sessions
    assert (item.found.title, item.found.branch) == ("List the files", "x")
    (turn,) = readers.codex_conversation(CODEX_ID).turns
    shell, patch, said = turn.steps
    assert (shell.name, shell.args, shell.output) == ("shell", {"command": "ls"}, "a.py")
    assert not patch.known and said == Say("There is a.py.")


def codex_file(home: Path) -> Path:
    return next((home / "sessions").glob("**/*.jsonl"))


def test_codex_keeps_markup_the_user_typed_and_drops_rewound_turns(project, tmp_path):
    write_codex(tmp_path / "codex", project)

    def said(role, text):
        content = [{"type": "text", "text": text}]
        payload = {"type": "message", "role": role, "content": content}
        return {"type": "response_item", "payload": payload}

    rows = [
        said("user", "Dropped"),
        said("assistant", "Never mind"),
        {"type": "event_msg", "payload": {"type": "thread_rolled_back", "num_turns": 1}},
        said("user", "<div class='x'> why is this broken?"),
    ]
    with codex_file(tmp_path / "codex").open("a") as file:
        file.writelines(json.dumps(row) + "\n" for row in rows)
    prompts = [turn.prompt for turn in readers.codex_conversation(CODEX_ID).turns]
    assert prompts == ["List the files", "<div class='x'> why is this broken?"]


def test_one_malformed_codex_file_does_not_hide_the_others(project, tmp_path):
    write_codex(tmp_path / "codex", project)
    bad = {"type": "response_item", "payload": {"type": "message", "role": "user", "content": 5}}
    good = codex_file(tmp_path / "codex")
    good.with_name("rollout-bad.jsonl").write_text(json.dumps(bad) + "\n")
    assert len(asyncio.run(store.find(project)).sessions) == 1


def test_a_turn_copied_midway_goes_on_when_catching_up():
    def turns(*steps):
        made = [Turn("One", steps=[Say("1")]), Turn("Two", steps=list(steps))]
        readers._number(made)
        return made

    running = Call("shell", {"command": "ls"}, "1", known=True)
    early = turns(Say("a"), running)
    assert early[-1].steps == [Say("a")]
    late = turns(Say("a"), Call("shell", {"command": "ls"}, "1", "out", known=True), Say("b"))
    (rest,) = readers._after(late, early[-1].key, "Codex")
    assert [type(step) for step in rest.steps] == [Call, Say]
    assert readers._after(late, late[-1].key, "Codex") == []
    assert readers._after(late, "7:abc:1", "Codex") is None


@pytest.mark.parametrize("source", ["exec", {"subagent": "review"}])
def test_codex_scripts_and_sub_agents_are_not_listed(project, tmp_path, source):
    write_codex(tmp_path / "codex", project, source=source)
    assert asyncio.run(store.find(project)).sessions == []


def test_acp_replay_becomes_turns():
    def chunk(kind, text):
        return {"sessionUpdate": kind, "content": {"type": "text", "text": text}}

    (first, second) = readers.acp_turns(
        [
            chunk("user_message_chunk", "Read "),
            chunk("user_message_chunk", "it"),
            chunk("agent_message_chunk", "On "),
            chunk("agent_message_chunk", "it."),
            {
                "sessionUpdate": "tool_call",
                "toolCallId": "1",
                "name": "view_file",
                "rawInput": {"Path": "/a"},
            },
            {
                "sessionUpdate": "tool_call_update",
                "toolCallId": "1",
                "status": "completed",
                "content": [{"type": "content", "content": {"type": "text", "text": "hi"}}],
            },
            chunk("agent_message_chunk", "Done."),
            chunk("user_message_chunk", "Thanks"),
        ]
    )
    said, call, done = first.steps
    assert (first.prompt, said, done) == ("Read it", Say("On it."), Say("Done."))
    assert (call.name, call.args, call.output) == ("read_file", {"path": "/a"}, "hi")
    assert second.prompt == "Thanks" and first.key != second.key


def test_a_tool_pcode_lacks_is_told_in_prose_not_called():
    known = translated("Read", {"file_path": "/a"}, "1")
    other = translated("Task", {"prompt": "look"}, "2")
    known.output, other.output = "text", "found"
    turn = Turn("Go", steps=[known, other, Say("Done.")])
    (messages,) = model_messages([turn], "Claude Code")
    assert [type(message) for message in messages] == [
        ModelRequest,
        ModelResponse,
        ModelRequest,
        ModelResponse,
    ]
    assert messages[0].parts[0].content.endswith("Go")
    assert isinstance(messages[1].parts[0], ToolCallPart)
    assert isinstance(messages[2].parts[0], ToolReturnPart)
    assert "Task" in messages[3].parts[0].content
    # A row for each, whichever it was.
    assert len(rows(turn, "run")) == 5


def test_a_turn_without_an_answer_still_ends_on_a_response():
    (messages,) = model_messages([Turn("Hello?")], "Codex")
    assert isinstance(messages[-1], ModelResponse)


def test_a_call_missing_what_pcode_requires_is_not_passed_off_as_pcodes():
    assert not translated("Edit", {"file_path": "/a"}, "1").known
    assert not translated("mcp__pcode__shell", {}, "1").known
    assert translated("mcp__pcode__shell", {"command": "ls"}, "1") == Call(
        "shell", {"command": "ls"}, "1", known=True
    )


def saved_import(project, root) -> SavedSession:
    identity = asyncio.run(store.import_session(f"claude:{CLAUDE_ID}", project, "claude:x", root))
    return SavedSession.open(identity, root)


def test_an_import_reopens_with_its_history_and_transcript(claude, project, tmp_path):
    before = claude.path.read_bytes()
    session = saved_import(project, tmp_path / "sessions")
    history = asyncio.run(session.recover())
    assert history[-1].parts == [TextPart("Fixed it.")]
    kinds = [record["kind"] for record in session.transcript_records()]
    assert kinds == ["turn_started", "ToolSummary", "Message", "turn_completed"]
    assert session.info.turns == 1 and session.info.outside["seen"] == claude.last
    assert next(session.records())["time"].startswith("2026-12-01")
    session.close()
    assert claude.path.read_bytes() == before
    # Offered again, it is known to be here already.
    (item,) = asyncio.run(store.find(project, tmp_path / "sessions")).sessions
    assert item.imported == session.info.id


def test_a_failed_import_leaves_no_session(claude, project, tmp_path, monkeypatch):
    monkeypatch.setattr(store, "rows", Mock(side_effect=RuntimeError("boom")))
    with pytest.raises(RuntimeError):
        saved_import(project, tmp_path / "sessions")
    assert list_sessions(tmp_path / "sessions") == []


class Runtime:
    """What `OutsideSessions` uses of `AgentRuntime`."""

    def __init__(self, session):
        self.session, self.turns, self.recovery_blocked = session, session.info.turns, None

    @property
    def tree(self):
        return self.session.tree

    async def navigate(self, identity):
        self.history = await self.session.history_at(identity)
        self.session.append("tree_selected", node_id=identity)


def controller_for(session, project):
    from contextlib import nullcontext

    from pcode.outside.session import OutsideSessions

    controller = SimpleNamespace(
        runtime=Runtime(session),
        workspace=project,
        activity=SimpleNamespace(
            busy=False, queued_prompts=[], waiting=lambda label: nullcontext()
        ),
        view=Mock(),
        changing_branch=nullcontext,
        branch_changed=Mock(),
    )
    controller.outside = OutsideSessions(controller)
    return controller


def settle(log: ClaudeLog) -> None:
    """Make the file one that nothing has written to for a while."""
    before = datetime.now().timestamp() - 60
    os.utime(log.path, (before, before))


def test_catching_up_adds_only_what_is_new(claude, project, tmp_path):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    asyncio.run(controller.outside.catch_up(""))
    controller.view.flash.assert_called_once_with("Nothing new in Claude Code.")
    claude.user("Now the docs")
    claude.said("Documented.")
    settle(claude)
    asyncio.run(controller.outside.check())
    controller.outside._checked = 0
    asyncio.run(controller.outside.check())
    controller.view.note.assert_called_once()
    assert "1 new turn in Claude Code" in controller.view.note.call_args[0][0]
    asyncio.run(controller.outside.catch_up(""))
    assert controller.runtime.history[-1].parts == [TextPart("Documented.")]
    assert [node.prompt for node in session.tree.nodes.values()] == [
        "Fix the parser",
        "Now the docs",
    ]
    assert session.info.turns == 2
    controller.view.flash.reset_mock()
    asyncio.run(controller.outside.catch_up(""))
    controller.view.flash.assert_called_once_with("Nothing new in Claude Code.")
    session.close()


def test_a_failed_catch_up_leaves_the_conversation_where_it_was(
    claude, project, tmp_path, monkeypatch
):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    tip, shared = session.tree.active, dict(session.info.outside)
    for prompt in ("One", "Two"):
        claude.user(prompt)
        claude.said("OK")
    save = session.store.save_snapshot
    monkeypatch.setattr(
        session.store, "save_snapshot", AsyncMock(side_effect=[None, OSError("disk full")])
    )
    with pytest.raises(OSError):
        asyncio.run(controller.outside.catch_up(""))
    assert session.tree.active == tip and session.info.outside == shared
    monkeypatch.setattr(session.store, "save_snapshot", save)
    asyncio.run(controller.outside.catch_up(""))
    assert len(session.tree.path(session.tree.active)) == 3
    session.close()


def test_opening_again_waits_until_the_last_visit_is_caught_up(claude, project, tmp_path):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    first = session.tree.active
    asyncio.run(
        store.write_turns(
            session, [Turn("Ours", steps=[Say("Yes")])], label="x", parent=first, history=[]
        )
    )
    claude.user("Theirs")
    claude.said("OK")
    with pytest.raises(ValueError, match="left behind"):
        asyncio.run(controller.outside.open_in_claude())
    assert session.info.outside["id"] == CLAUDE_ID
    session.close()


def test_catching_up_after_both_moved_on_makes_a_branch(claude, project, tmp_path):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    first = session.tree.active
    ours = asyncio.run(
        store.write_turns(
            session, [Turn("Ours", steps=[Say("Yes")])], label="x", parent=first, history=[]
        )
    )
    claude.user("Theirs")
    claude.said("OK")
    asyncio.run(controller.outside.catch_up(""))
    assert session.tree.active == ours
    theirs = session.info.outside["node"]
    assert session.tree.nodes[theirs].parent == first
    assert "/tree" in controller.view.note.call_args[0][0]
    # What comes next in Claude Code goes on from there, not from our tip.
    claude.user("More")
    claude.said("Sure")
    asyncio.run(controller.outside.catch_up(""))
    assert session.tree.nodes[session.info.outside["node"]].parent == theirs
    assert session.tree.active == ours
    session.close()


def test_the_check_stays_quiet_about_an_unchanged_file(claude, project, tmp_path, monkeypatch):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    outside = controller.outside
    settle(claude)
    asyncio.run(outside.check())
    outside._checked = 0
    reading = AsyncMock()
    monkeypatch.setattr("pcode.outside.session.newer_turns", reading)
    asyncio.run(outside.check())
    reading.assert_not_awaited()
    controller.view.note.assert_not_called()
    session.close()


def test_catch_up_waits_for_the_running_turn_and_needs_a_link(claude, project, tmp_path):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    controller.activity.busy = True
    with pytest.raises(ValueError, match="unavailable while working"):
        asyncio.run(controller.outside.catch_up(""))
    session.info.outside = None
    with pytest.raises(ValueError, match="isn't shared"):
        asyncio.run(controller.outside.catch_up(""))
    session.close()


def test_opening_an_untouched_import_reopens_the_original(claude, project, tmp_path, monkeypatch):
    session = saved_import(project, tmp_path / "sessions")
    controller = controller_for(session, project)
    opened = asyncio.run(controller.outside.open_in_claude())
    home = tmp_path / "claude"
    assert opened["command"] == f"env CLAUDE_CONFIG_DIR={home} claude --resume {CLAUDE_ID}"
    # The default profile, which has no variable to name it.
    (tmp_path / ".claude").symlink_to(home)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("CLAUDE_CONFIG_DIR")
    opened = asyncio.run(controller.outside.open_in_claude())
    assert opened["command"] == f"env -u CLAUDE_CONFIG_DIR claude --resume {CLAUDE_ID}"
    session.close()


def test_opening_in_claude_code_forks_the_session_with_the_last_answer(
    project, tmp_path, monkeypatch
):
    session = SavedSession.create("claude:x", project, tmp_path / "sessions")
    controller = controller_for(session, project)
    with pytest.raises(ValueError, match="send a message first"):
        asyncio.run(controller.outside.open_in_claude())
    turn = Turn("Go", steps=[Say("Fixed it.")])
    asyncio.run(store.write_turns(session, [turn], label="x", parent=None, history=[]))
    controller.runtime.history = [ModelResponse([TextPart("Fixed it.")], provider_name="grok")]
    with pytest.raises(ValueError, match="claude: model"):
        asyncio.run(controller.outside.open_in_claude())
    log = ClaudeLog(tmp_path / "claude", project, entrypoint="sdk-py")
    log.user("Go")
    log.said("Fixed it.")
    log.user("Later, from another branch")
    controller.runtime.history = [
        ModelResponse([TextPart("Fixed it.")], provider_name="claude", provider_response_id="msg_1")
    ]
    opened = asyncio.run(controller.outside.open_in_claude())
    shared = session.info.outside
    assert opened["directory"] == str(project) and opened["command"].endswith(shared["id"])
    assert shared["id"] != CLAUDE_ID and shared["node"] == session.tree.active
    # The fork stops at that answer, and holds nothing pcode has not seen.
    assert len(readers.claude_turns(shared["id"])) == 1
    assert readers.claude_turns(shared["id"], shared["seen"]) == []
    session.close()


def found(identity, cwd, updated) -> Found:
    return Found("grok", identity, "t", str(cwd), updated)


def test_pcodes_own_sessions_are_left_out(project, tmp_path):
    now = datetime.now().timestamp()

    def stamp(ago):
        return datetime.fromtimestamp(now - ago, timezone.utc).isoformat()

    info = SimpleNamespace(
        workspace=str(project.resolve()), created=stamp(9_000), updated=stamp(-9_000)
    )
    during, before = found("during", project, now - 5_000), found("before", project, now - 20_000)
    worker = found("worker", project / ".worktrees" / "task-0123456789ab", now - 20_000)
    since, ours = found("since", project, now + 5_000), found("ours", project, now + 5_000)
    own.record("grok", "ours")
    # From before the record began, told by folder and time; from after, by ID alone.
    listed = [during, before, worker, since, ours]
    assert own.without_own("grok", listed, [info]) == [before, since]


def test_listing_begins_the_record(project):
    """So a session made in the other tool from now on is never taken for pcode's."""
    now = datetime.now().timestamp()
    info = SimpleNamespace(
        workspace=str(project.resolve()),
        created=datetime.fromtimestamp(now - 9_000, timezone.utc).isoformat(),
        updated=datetime.fromtimestamp(now + 9_000, timezone.utc).isoformat(),
    )
    own.without_own("grok", [], [info])
    later = found("later", project, now + 5_000)
    assert own.without_own("grok", [later], [info]) == [later]


def test_one_tool_failing_does_not_hide_the_others(claude, project, monkeypatch):
    monkeypatch.setattr(readers, "available", lambda tool: tool in {"claude", "grok"})
    real = readers.sessions

    async def sessions(tool, workspace):
        if tool == "grok":
            raise TimeoutError
        return await real(tool, workspace)

    monkeypatch.setattr(readers, "sessions", sessions)
    listing = asyncio.run(store.find(project))
    assert len(listing.sessions) == 1 and listing.unreachable == ["Grok Build"]


def test_the_offer_is_for_projects_new_to_pcode(claude, project, tmp_path):
    root = tmp_path / "sessions"
    now = datetime.now().timestamp()
    os.utime(claude.path, (now, now))
    recent = asyncio.run(store.recent_for_new_project(project, root))
    assert store.offer(recent) == "1 Claude Code session"
    os.utime(claude.path, (now - 40 * 86_400,) * 2)
    assert asyncio.run(store.recent_for_new_project(project, root)) == []
    os.utime(claude.path, (now, now))
    saved_import(project, root).close()
    assert asyncio.run(store.recent_for_new_project(project, root)) == []


def test_the_command_lists_and_imports(claude, project, tmp_path, capsys):
    root = str(tmp_path / "sessions")
    common = ["-C", str(project), "--session-dir", root, "--json"]
    assert cli.main(common) == 0
    (listed,) = json.loads(capsys.readouterr().out)["sessions"]
    assert listed["ref"] == f"claude:{CLAUDE_ID}" and listed["imported"] == ""
    assert cli.main([listed["ref"], "-m", "claude:x", *common]) == 0
    identity = json.loads(capsys.readouterr().out)["id"]
    assert list_sessions(Path(root))[0].id == identity
    assert cli.main(["nonsense", *common]) == 1
    assert "nonsense" in json.loads(capsys.readouterr().out)["error"]
