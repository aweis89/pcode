"""Session ownership and on-demand loading of the bundled work extension."""

import asyncio
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent, ModelRetry
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode import remote_profile, schedules
from pcode.aside_guard import AsideGuard
from pcode.ext import ExtensionUI, discover_extensions, load_extension
from pcode.live import AgentRuntime
from pcode.sessions import SavedSession
from pcode.work_items import WorkStore


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    monkeypatch.setenv("PCODE_SCHEDULE_DIR", str(tmp_path / "timers"))
    monkeypatch.delenv(schedules.RUN_ENV, raising=False)
    path = tmp_path / "project"
    path.mkdir()
    return path


def extension(project, **options):
    bundled = next(e for e in discover_extensions(project) if e.name == "work")
    assert bundled.scope == "bundled"
    notes = []
    ui = ExtensionUI(notify=lambda text, level: notes.append(text))
    loaded = load_extension(
        bundled, project, ui, session_dir=project.parent / "sessions", **options
    )
    assert loaded.loaded, loaded.error
    return loaded, notes


@pytest.fixture
def tools(project):
    loaded, _ = extension(project)
    return {t.name: t.function for t in loaded.capabilities[0].wrapped.tools}


def run_turn(project, model, prompt, **options):
    loaded, _ = extension(project)

    async def run():
        session = SavedSession.create("test:local", project, project.parent / "sessions")
        try:
            runtime = AgentRuntime(
                Agent(FunctionModel(stream_function=model), capabilities=loaded.capabilities),
                session,
            )
            _ = [event async for event in runtime.stream(prompt, **options)]
        finally:
            session.close()

    asyncio.run(run())


def define(root, text):
    path = root / ".agents/work-types/sign-off/WORK.md"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def test_slash_commands_refresh_without_writing(project):
    loaded, notes = extension(project)
    commands = {cmd.name: cmd.handler for cmd in loaded.commands if cmd.free_arguments}
    work = commands["/work"]
    assert work("") is None
    assert "investigation" in notes[-1]
    define(project.parent, "Personal instructions")
    assert work("sign-off") is None and "Personal instructions" in notes[-1]
    define(project, "Workspace instructions")
    assert work("sign-off") is None and "Workspace instructions" in notes[-1]
    assert work("../other not valid") is None
    assert "work_start" in work("sign-off ask for feedback")
    assert commands["/add-work-type"]("") is None
    assert "work_type_propose" in commands["/add-work-type"]("Gather a decision")
    assert "Omit private" in commands["/work-from-session"]("")
    assert "Focus: design" in commands["/work-from-session"]("design")
    assert not WorkStore(project).path.exists()
    assert not (project.parent / "timers").exists()


def test_first_turn_deferred_tools_saved_session_resume_and_review(project):
    loaded, _ = extension(project)
    root = project.parent / "sessions"
    store = WorkStore(project)
    define(project, "---\nboard: false\n---\nRequest an RFC review.")
    seen = []
    instructions = []

    async def model(messages, info):
        instructions.append(info.instructions)
        seen.append([p.content for m in messages for p in m.parts if isinstance(p, UserPromptPart)])
        names = {tool.name for tool in info.function_tools}
        if len(seen) == 1:
            assert "work_start" not in names
            yield {0: DeltaToolCall(name="load_capability", json_args='{"id":"ext.work"}')}
        elif len(seen) == 2:
            assert "work_start" in names
            yield {
                0: DeltaToolCall(
                    name="work_start", json_args='{"work_type":"sign-off","title":"RFC"}'
                )
            }
        else:
            yield "OK"

    def agent():
        return Agent(FunctionModel(stream_function=model), capabilities=loaded.capabilities)

    async def exercise():
        runtime = AgentRuntime(
            agent(), session_factory=lambda: SavedSession.create("test:local", project, root)
        )
        original = runtime.conversation_id
        command = next(cmd for cmd in loaded.commands if cmd.name == "/work")
        # A turn with settings preselects its conversation before opening the session.
        _ = [
            event
            async for event in runtime.stream(command.handler("sign-off get approval"), settings={})
        ]
        owner = runtime.session.info.id
        runtime.session.close()
        (item,) = store.list()
        assert item.session_id == owner != original
        assert not item.board
        review = store.path.parent / ".review-policy.json"
        review.write_text('{"review":"local"}')
        store.request_input(owner, item.id, "Proceed with revision?")
        store.create("other", "sign-off", "Private to another session")
        define(project, "Changed brief after restart")
        resumed = AgentRuntime(agent(), SavedSession.open(owner, root))
        try:
            await resumed.restore()
            for prompt in ("Review", "Can you clarify?"):
                _ = [event async for event in resumed.stream(prompt)]
                latest = str(seen[-1])
                assert "Human review is required" in instructions[-1]
                assert "Proceed with revision?" in latest
                assert "Private to another session" not in latest
                assert latest.count("Changed brief after restart") == 1
            store.complete(owner, item.id, "Accepted")
            _ = [event async for event in resumed.stream("Follow up")]
            assert "No active work" in str(seen[-1])
            assert review.read_text() == '{"review":"local"}'
        finally:
            resumed.session.close()

    asyncio.run(exercise())


def test_untyped_session_never_loads_definitions_or_injects_work(project, monkeypatch):
    monkeypatch.setattr("pcode.work_types.discover", lambda _: pytest.fail("eager discovery"))
    store = WorkStore(project)
    seen = []

    async def model(messages, info):
        seen.extend(p.content for m in messages for p in m.parts if isinstance(p, UserPromptPart))
        assert "work_start" not in {tool.name for tool in info.function_tools}
        yield "OK"

    run_turn(project, model, "Hello")
    assert seen == ["Hello"]
    assert not store.path.exists()


def test_scheduled_turn_in_existing_host_cannot_arm_another_wait(project):
    offered = []

    async def model(messages, info):
        offered.append({tool.name for tool in info.function_tools})
        if len(offered) == 1:
            yield {0: DeltaToolCall(name="load_capability", json_args='{"id":"ext.work"}')}
        else:
            yield "OK"

    run_turn(project, model, "Check result", source="schedule")
    assert "work_update" in offered[-1] and "work_wait" not in offered[-1]


def test_proposals_respect_maintenance_policy(project, tools):
    from pcode.work_edits import WorkEditor

    ctx = SimpleNamespace(metadata={"pcode_session_id": "main"})
    propose = tools["work_type_propose"]
    editor = WorkEditor(project)
    result = propose(ctx, "sign-off", "Request feedback", {"check.py": "raise SystemExit"})
    assert result["status"] == "proposed"
    assert editor.catalog()["proposals"][0]["id"] == result["id"]
    editor.set_policy("never")
    with pytest.raises(ModelRetry, match="never"):
        propose(ctx, "sign-off", "Try again")
    assert not (project / ".agents").exists()


def test_large_sessions_have_bounded_reminders_and_paged_details(project, tools):
    from pcode.extensions.work import _snapshot

    store = WorkStore(project)
    define(project, "large brief " * 4000)
    for i in range(21):
        store.create("main", "sign-off", f"RFC {i}")
    rows, briefs = _snapshot(project, store, "main")
    assert "9 more" in rows and len(briefs) < 13000
    ctx = SimpleNamespace(metadata={"pcode_session_id": "main"})
    first = tools["work_list"](ctx)
    second = tools["work_list"](ctx, offset=first["next_offset"])
    assert len(first["items"]) == 20 and len(second["items"]) == 1
    assert second["next_offset"] is None


def test_tool_access_and_session_scope(project, monkeypatch, tools):
    for option in ("is_worker", "is_conductor"):
        assert not extension(project, **{option: True})[0].capabilities
    with monkeypatch.context() as patch:
        patch.setattr(remote_profile, "active", lambda: object())
        assert not extension(project)[0].capabilities
    ctx = SimpleNamespace(metadata={"pcode_session_id": "main"})
    for bad in (
        SimpleNamespace(metadata=None),
        SimpleNamespace(metadata=ctx.metadata, agent=SimpleNamespace(name="worker")),
        SimpleNamespace(metadata=ctx.metadata, capabilities={"side": AsideGuard()}),
    ):
        with pytest.raises(ToolFailed):
            tools["work_start"](bad, "investigation", "Not allowed")
    item = tools["work_start"](ctx, "investigation", "Investigate")["item"]
    key = item["id"]
    other = SimpleNamespace(metadata={"pcode_session_id": "other"})
    assert tools["work_list"](other)["items"] == []
    with pytest.raises(ModelRetry):
        tools["work_complete"](other, key, "Not mine")
    ctx.metadata["pcode_source"] = "schedule"
    with pytest.raises(ToolFailed):
        tools["work_wait"](ctx, key, "feedback", "1h")
    ctx.metadata.pop("pcode_source")
    with monkeypatch.context() as patch:
        patch.setenv(schedules.RUN_ENV, "1")
        with pytest.raises(ToolFailed):
            tools["work_wait"](ctx, key, "feedback", "1h")
    assert tools["work_wait"](ctx, key, "feedback", "1h")["status"] == "waiting"
    tools["work_attach"](ctx, key, "file", "RFC.md")
    tools["work_request_input"](ctx, key, "Proceed?", ["Yes"])
    assert tools["work_update"](ctx, key, "Revised", "Ready")["question"] == ""
    tools["work_complete"](ctx, key, "Reviewed")
    assert tools["work_list"](ctx, key)["item"]["summary"] == "Reviewed"
