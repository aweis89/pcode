"""Async /compact owns the same terminal cancellation/queue gates as model runs."""

import asyncio
from io import StringIO
from unittest.mock import Mock, patch

import pytest
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from pydantic_ai import Agent
from pydantic_ai.models.test import TestModel
from rich.console import Console

from pcode.app import PreviewApp
from pcode.compaction import CompactionResult
from pcode.live import AgentRuntime
from pcode.preferences import load_preferences, save_preferences, set_project_root
from pcode.runtime import Message
from pcode.sessions import SavedSession, read_info
from pcode.ui import create_prompt


@pytest.mark.parametrize(
    "outcome",
    ["success", "success-idle", "noop", "burst", "failure", "cancel", "early-cancel", "quit"],
)
def test_compact_cancellation_busy_gates_and_prompt_queue(outcome, caplog):
    async def run():
        started = asyncio.Event()
        finish = asyncio.Event()
        cleaned = asyncio.Event()
        calls = []
        output = StringIO()

        class Runtime:
            session = None
            recovery_blocked = ""

            async def compact(self, focus):
                calls.append(("compact", focus))
                started.set()
                try:
                    await finish.wait()
                    if outcome == "failure":
                        raise ValueError("summary unavailable")
                    return CompactionResult([], 50000, 12000, outcome != "noop")
                finally:
                    cleaned.set()

            async def stream(self, text):
                assert cleaned.is_set()
                calls.append(("prompt", text))
                yield Message("response")

        app = PreviewApp(
            model="test:local",
            runtime=Runtime(),
            console=Console(file=output, color_system=None, width=140),
        )
        with create_pipe_input() as pipe:
            session = None

            def prompt(*args, **kwargs):
                nonlocal session
                session = create_prompt(*args, input=pipe, output=DummyOutput(), **kwargs)
                return session

            async def wait_for(predicate):
                for _ in range(500):
                    if predicate():
                        return
                    await asyncio.sleep(0.01)
                raise AssertionError(f"Timed out: {output.getvalue()}")

            async def drive():
                await wait_for(lambda: session is not None and session.app.is_running)
                if outcome == "early-cancel":
                    pipe.send_text("/compact keep tests\r\x03")
                    await wait_for(lambda: "Pending model command cancelled" in output.getvalue())
                    pipe.send_text("/quit\r")
                    return
                pipe.send_text(
                    "/compact keep {tests}\r"
                    + ("continue after summary\r" if outcome == "burst" else "")
                )
                await started.wait()
                await wait_for(lambda: app.activity.prompt == "Compacting context")
                assert app.activity.prompt_kind == "system"
                assert app.activity.prompt_detail == "keep {tests}"
                assert app.activity.prompt_state == "running"
                pipe.send_text("/new\r/resume\r/compact again\r")
                await wait_for(lambda: "/compact is unavailable" in output.getvalue())
                assert "/new is unavailable" in output.getvalue()
                # A hosted terminal resumes another session in a host of its own,
                # leaving this one working; in-process that would replace it.
                assert ("/resume is unavailable" in output.getvalue()) != app.hosted
                assert calls == [("compact", "keep {tests}")]
                if outcome == "quit":
                    pipe.send_text("/quit\r")
                    await cleaned.wait()
                    return
                if outcome not in {"burst", "success-idle", "noop"}:
                    pipe.send_text("continue after summary\r")
                if outcome not in {"success-idle", "noop"}:
                    await wait_for(lambda: bool(app.activity.queued_prompts))
                assert len(calls) == 1
                if outcome == "cancel":
                    pipe.send_text("\x03")
                else:
                    finish.set()
                await cleaned.wait()
                await wait_for(lambda: not app.activity.busy)
                if outcome in {"success", "burst"}:
                    assert ("prompt", "continue after summary") in calls
                else:
                    assert len(calls) == 1
                    assert not app.activity.queued_prompts
                    assert app.activity.prompt == "Compacting context"
                    assert app.activity.prompt_kind == "system"
                    expected = {"cancel": "cancelled", "failure": "failed"}.get(outcome, "done")
                    assert app.activity.prompt_state == expected
                pipe.send_text("/quit\r")

            with patch("pcode.app.create_prompt", prompt):
                await asyncio.wait_for(asyncio.gather(app.run_async(), drive()), timeout=10)
        text = output.getvalue()
        if outcome == "early-cancel":
            assert not calls
        elif outcome in {"success", "success-idle", "burst"}:
            assert "50k → ~12k" in text
        elif outcome == "noop":
            assert "Nothing to compact" in text
        elif outcome == "failure":
            assert "Compaction failed" in text
            if not app.hosted:
                assert "Compaction failed in session" in caplog.text
        elif outcome == "quit" and app.hosted:
            # Quitting stopped the host, compaction and all.
            assert "Stopped the session host." in text
        else:
            assert "Compaction cancelled" in text

    asyncio.run(run())


def test_manual_command_preview_rejection_and_autocompact_preference(monkeypatch):
    preview = PreviewApp(console=Console(file=StringIO()))
    with pytest.raises(ValueError, match="live model"):
        preview.controller.compact("focus")
    runtime = AgentRuntime(Agent(TestModel()))
    app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
    assert runtime.auto_compact
    monkeypatch.delenv("PCODE_CONTEXT_WINDOW", raising=False)
    with pytest.raises(ValueError, match="Unknown context window"):
        app.controller.context_limit.command("on")
    assert load_preferences().get("autocompact") is None
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "128000")
    app.controller.context_limit.command("on")
    assert runtime.auto_compact
    assert load_preferences()["autocompact"] == "on"
    assert AgentRuntime(Agent(TestModel())).auto_compact
    app.controller.context_limit.command("off")
    assert not runtime.auto_compact
    assert load_preferences()["autocompact"] == "off"
    app.controller.start_compact = Mock()
    app.registry.dispatch("/compact retain exact {identifiers}")
    app.controller.start_compact.assert_called_once_with("retain exact {identifiers}")
    # Mid-turn changes are allowed: AutoCompaction reads them per request.
    app.activity.busy = True
    app.registry.dispatch("/autocompact on")
    assert runtime.auto_compact


def test_autocompact_token_cap_sets_threshold_footer_and_preference(monkeypatch):
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "128000")
    runtime = AgentRuntime(Agent(TestModel()))
    app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
    assert runtime.auto_compact_limit is None
    assert app.controller.context_label().endswith("/128k")
    app.controller.context_limit.command("off")
    app.registry.dispatch("/autocompact 60K")
    assert runtime.auto_compact and runtime.auto_compact_limit == 60_000
    assert load_preferences()["autocompact_tokens"] == "60000"
    assert load_preferences()["autocompact"] == "on"
    assert app.controller.context_label().endswith("/60k")
    assert app.controller.context_limit.describe() == "on at 60k"
    assert AgentRuntime(Agent(TestModel())).auto_compact_limit == 60_000
    # A cap above the window never raises the footer's budget.
    app.controller.context_limit.command("1m")
    assert app.controller.context_label().endswith("/128k")
    for bad in ("lots", "20k", "inf"):
        with pytest.raises(ValueError):
            app.controller.context_limit.command(bad)
    assert runtime.auto_compact_limit == 1_000_000
    app.controller.context_limit.command("auto")
    assert runtime.auto_compact and runtime.auto_compact_limit is None
    assert "autocompact_tokens" not in load_preferences()
    # Off hides the cap from the footer, since nothing will compact there.
    app.controller.context_limit.command("200k")
    app.controller.context_limit.command("off")
    assert app.controller.context_label().endswith("/128k")


def test_context_limit_is_the_sessions_own_until_saved_as_the_default(monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "1000000")
    saved = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(TestModel()), saved)
    app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
    controller = app.controller
    assert controller.context_limit.state() == {
        "limit": 400_000,
        "minimum": 50_000,
        "maximum": 1_000_000,
        "own": False,
        "saved_default": {},
        "project_default": False,
        "default_limit": 400_000,
    }

    controller.context_limit.set(250_000)
    assert runtime.auto_compact_limit == 250_000
    assert controller.context_label().endswith("/250k")
    assert "autocompact_tokens" not in load_preferences()
    state = controller.context_limit.state()
    assert (state["limit"], state["own"], state["default_limit"]) == (250_000, True, 400_000)
    # It is in the manifest already, so the session's next host has it; others don't.
    info = read_info(saved.directory)
    assert info.context_limit == 250_000
    saved.close()
    resumed = SavedSession.open(saved.info.id, tmp_path / "sessions")
    assert AgentRuntime(Agent(TestModel()), resumed).auto_compact_limit == 250_000
    resumed.close()
    assert AgentRuntime(Agent(TestModel())).auto_compact_limit is None

    controller.context_limit.set_default(300_000)
    assert load_preferences()["autocompact_tokens"] == "300000"
    assert controller.context_limit.state()["limit"] == 250_000
    controller.context_limit.set(None)
    assert controller.context_limit.state()["limit"] == 300_000
    controller.context_limit.restore_default({})
    assert not {"autocompact", "autocompact_tokens"} & load_preferences().keys()


def test_context_limit_ends_with_the_session_and_yields_to_the_command(monkeypatch):
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "1000000")
    runtime = AgentRuntime(Agent(TestModel()))
    app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
    controller = app.controller
    # A limit of its own turns compaction on here, though new sessions have it off.
    save_preferences(autocompact="off", autocompact_tokens="300000")
    runtime.set_context_limit(None)
    assert not runtime.auto_compact
    controller.context_limit.set(200_000)
    assert runtime.auto_compact
    state = controller.context_limit.state()
    assert state["default_limit"] == 1_000_000
    # Saving a default and undoing it brings back both settings, the unused cap too.
    controller.context_limit.set_default(200_000)
    assert controller.context_limit.state()["default_limit"] == 200_000
    controller.context_limit.restore_default(state["saved_default"])
    assert load_preferences()["autocompact"] == "off"
    assert load_preferences()["autocompact_tokens"] == "300000"
    with pytest.raises(ValueError):
        controller.context_limit.restore_default({"autocompact": "sometimes"})
    runtime.reset()  # /new
    assert not runtime.auto_compact and runtime.context_limit is None

    controller.context_limit.set(200_000)
    controller.context_limit.command("on")
    assert runtime.auto_compact and runtime.auto_compact_limit == 300_000
    assert not controller.context_limit.state()["own"]
    with pytest.raises(ValueError):
        controller.context_limit.set(20_000)


def test_context_limit_is_not_offered_without_room_to_choose(monkeypatch):
    runtime = AgentRuntime(Agent(TestModel()))
    app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
    monkeypatch.delenv("PCODE_CONTEXT_WINDOW", raising=False)
    assert app.controller.context_limit.state() is None
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "50000")
    assert app.controller.context_limit.state() is None


def test_a_projects_context_limit_never_becomes_the_users_default(monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_CONTEXT_WINDOW", "1000000")
    settings = tmp_path / ".pcode" / "preferences.json"
    settings.parent.mkdir()
    settings.write_text('{"autocompact_tokens": "150000"}')
    set_project_root(tmp_path)
    try:
        runtime = AgentRuntime(Agent(TestModel()))
        app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
        state = app.controller.context_limit.state()
    finally:
        set_project_root(None)
    assert state["project_default"]
    assert (state["default_limit"], state["saved_default"]) == (150_000, {})
