"""Focused tests for `/agents` CLI controls, completions, status, and app state."""

from __future__ import annotations

import asyncio
import json
import sys
import types
from dataclasses import dataclass
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from rich.console import Console

from pcode import implementation_routing as routing
from pcode.app import PreviewApp
from pcode.commands import SlashCompleter
from pcode.controller import TERMINAL_COMMANDS, bare_agents, runs_in_terminal
from pcode.fallback_chains import save_chain
from pcode.preferences import config_dir, save_preferences
from pcode.remote import COMPLETERS, RemoteController
from pcode.sessions import SavedSession
from pcode.teams import Team
from pcode.workers import Worker


def _make_agent_policy_stub() -> types.ModuleType:
    """Contract-compliant local test stub matching `decisions.md` when sibling module is absent."""
    mod = types.ModuleType("pcode.agent_policy")

    @dataclass(frozen=True)
    class AgentPolicy:
        usage: str = "auto"
        model: str = "same"
        max_concurrent: int = 3
        token_budget: int = 0
        allowed_models: tuple[str, ...] = ()

    def _read(path: Path) -> dict:
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except OSError, ValueError:
            return {}
        return data if isinstance(data, dict) else {}

    def load_policy(directory: Path | None = None) -> AgentPolicy:
        merged: dict = {}
        merged.update(_read(config_dir() / "agents.json"))
        if directory is not None:
            for key, value in _read(directory / "agents.json").items():
                if value is not None:
                    merged[key] = value
        usage = merged.get("usage", "auto")
        if usage not in ("off", "auto", "prefer"):
            usage = "auto"
        model = merged.get("model", "same")
        if not isinstance(model, str) or not model.strip():
            model = "same"
        max_concurrent = merged.get("max_concurrent", 3)
        if (
            not isinstance(max_concurrent, int)
            or isinstance(max_concurrent, bool)
            or max_concurrent < 0
        ):
            max_concurrent = 3
        token_budget = merged.get("token_budget", 0)
        if not isinstance(token_budget, int) or isinstance(token_budget, bool) or token_budget < 0:
            token_budget = 0
        raw_allowed = merged.get("allowed_models")
        if isinstance(raw_allowed, list):
            allowed = tuple(str(item) for item in raw_allowed if isinstance(item, str) and item)
        else:
            allowed = ()
        return AgentPolicy(
            usage=usage,
            model=model,
            max_concurrent=max_concurrent,
            token_budget=token_budget,
            allowed_models=allowed,
        )

    def set_session(directory: Path, key: str, value: str | None) -> None:
        if key == "usage" and value is not None and value not in ("off", "auto", "prefer"):
            raise ValueError(f"Invalid usage: {value!r}")
        path = directory / "agents.json"
        data = _read(path)
        if value is None:
            data.pop(key, None)
        else:
            data[key] = value
        directory.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

    mod.AgentPolicy = AgentPolicy
    mod.load_policy = load_policy
    mod.set_session = set_session
    return mod


@pytest.fixture(autouse=True)
def agent_policy_env(tmp_path, monkeypatch):
    """Isolate config dir and ensure `pcode.agent_policy` is importable for tests."""
    cfg = tmp_path / "config"
    cfg.mkdir()
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(cfg))
    routing.clear_caches()
    try:
        import pcode.agent_policy as existing

        return existing
    except ImportError:
        stub = _make_agent_policy_stub()
        monkeypatch.setitem(sys.modules, "pcode.agent_policy", stub)
        return stub


class _FakeRuntime:
    def __init__(self, session: SavedSession | None = None, session_factory=None) -> None:
        self.session = session
        self.session_factory = session_factory
        self.turns = 0
        self.input_tokens = 0
        self.output_tokens = 0
        self.totals = SimpleNamespace(cache_read=0, cache_write=0, uncached_input=0)
        self.agent = None
        self.tree = None
        self.mcp = None
        self.jobs = None
        self.history = ()
        self.context_history = ()
        self.request_parameters = None

    def _open_session(self) -> SavedSession | None:
        if self.session is None and self.session_factory is not None:
            self.session = self.session_factory()
        return self.session


def _make_app(tmp_path: Path, *, model: str | None = "anthropic:claude-opus-4-6", runtime=None):
    stream = StringIO()
    app = PreviewApp(
        console=Console(file=stream, width=400, color_system=None),
        workspace=tmp_path,
        model=model,
        runtime=runtime,
    )
    app.controller.startup_pending = False
    return app, stream


@pytest.mark.parametrize(
    "text, is_bare, terminal",
    [
        ("/agents", True, True),
        ("  /agents  ", True, True),
        ("/agents status", False, False),
        ("/agents off", False, False),
        ("/agents auto", False, False),
        ("/agents prefer", False, False),
        ("/agents inherit", False, False),
        ("/agents model", False, False),
        ("/agents model auto", False, False),
        ("/agentsx", False, False),
    ],
)
def test_bare_agents_and_runs_in_terminal_routing(text, is_bare, terminal):
    assert "/agents" not in TERMINAL_COMMANDS
    assert bare_agents(text) is is_bare
    assert runs_in_terminal(text) is terminal


def test_bare_agents_stays_terminal_viewer_in_app_and_dispatch(tmp_path):
    app, stream = _make_app(tmp_path)

    # Without any workers, bare /agents prints the existing note and does not open the popup.
    app.handle("/agents")
    assert "No sub-agents yet. They appear once the model delegates a task." in stream.getvalue()
    assert not app.worker_view_requested

    # With a worker, bare /agents requests the terminal viewer via both handle() and dispatch().
    app.activity.workers.items.append(Worker(call_id="c1", agent="worker", task="check"))
    app.handle("/agents")
    assert app.worker_view_requested

    app.worker_view_requested = False
    seen_terminal: list[str] = []

    async def fake_run_command(text: str, *, idle: bool, tag) -> None:
        seen_terminal.append(text)
        app.agents("")

    app.run_command = fake_run_command
    asyncio.run(app.controller.dispatch("/agents", idle=True))
    assert seen_terminal == ["/agents"]
    assert app.worker_view_requested


def test_agents_usage_overrides_persist_and_inherit(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        app, stream = _make_app(tmp_path, runtime=_FakeRuntime(session=saved))
        controller = app.controller
        changed = 0
        orig_changed = controller.view.session_changed

        def record_changed():
            nonlocal changed
            changed += 1
            orig_changed()

        controller.view.session_changed = record_changed

        # Global config sets prefer; session initially inherits it.
        (config_dir() / "agents.json").write_text(json.dumps({"usage": "prefer"}) + "\n")
        assert controller.session_state()["agents"]["usage"] == "prefer"
        assert controller.session_state()["agents"]["session_overrides"] == {}

        async def run():
            await controller.run_command("/agents off")
            assert json.loads((saved.directory / "agents.json").read_text()) == {"usage": "off"}
            assert controller.session_state()["agents"]["usage"] == "off"
            assert controller.session_state()["agents"]["session_overrides"] == {"usage": "off"}
            assert dict(controller.session_overview())["Sub-agents"] == "off (session)"

            await controller.run_command("/agents auto")
            assert json.loads((saved.directory / "agents.json").read_text()) == {"usage": "auto"}
            assert "auto (session)" in dict(controller.session_overview())["Sub-agents"]

            await controller.run_command("/agents prefer")
            assert json.loads((saved.directory / "agents.json").read_text()) == {"usage": "prefer"}

            await controller.run_command("/agents inherit")
            assert "usage" not in json.loads((saved.directory / "agents.json").read_text())
            assert controller.session_state()["agents"]["usage"] == "prefer"
            assert controller.session_state()["agents"]["session_overrides"] == {}

            # Invalid usages report an error and leave session config untouched.
            await controller.run_command("/agents off extra")
            await controller.run_command("/agents bogus")
            await controller.run_command("/agents inherit extra")

        asyncio.run(run())
        text = stream.getvalue()
        assert "Sub-agents for this session: off" in text
        assert "Sub-agents for this session: inherit (effective: prefer)." in text
        assert "Usage: /agents" in text
        assert changed >= 4
    finally:
        saved.close()


def test_agents_override_creates_saved_session_before_first_turn_and_refuses_no_save(tmp_path):
    created: list[SavedSession] = []

    def factory() -> SavedSession:
        session = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
        created.append(session)
        return session

    runtime = _FakeRuntime(session=None, session_factory=factory)
    app, stream = _make_app(tmp_path, runtime=runtime)
    controller = app.controller

    try:
        assert controller.session_state()["session_directory"] == ""
        assert controller.session_state()["agents"]["session_directory"] == ""
        assert controller.session_state()["agents"]["saving"] is True

        async def run():
            # `inherit` before turn 1 must not create an empty session directory.
            await controller.run_command("/agents inherit")
            assert not created
            assert controller.session_state()["session_directory"] == ""

            # Setting a session override opens the session and exposes session_directory.
            await controller.run_command("/agents prefer")
            assert len(created) == 1
            session_dir = created[0].directory
            assert json.loads((session_dir / "agents.json").read_text()) == {"usage": "prefer"}
            state = controller.session_state()
            assert state["session_directory"] == str(session_dir)
            assert state["agents"]["session_directory"] == str(session_dir)
            assert state["agents"]["session_path"] == str(session_dir / "agents.json")

        asyncio.run(run())
    finally:
        for session in created:
            session.close()

    # With saving disabled (--no-save), read-only commands and inherit work, writes refuse cleanly.
    no_save_app, no_save_stream = _make_app(
        tmp_path, runtime=_FakeRuntime(session=None, session_factory=None)
    )

    async def run_no_save():
        await no_save_app.controller.run_command("/agents status")
        await no_save_app.controller.run_command("/agents model")
        await no_save_app.controller.run_command("/agents inherit")
        await no_save_app.controller.run_command("/agents prefer")
        await no_save_app.controller.run_command("/agents model auto")

    asyncio.run(run_no_save())
    no_save_text = no_save_stream.getvalue()
    assert "Sub-agent policy:" in no_save_text
    assert "Sub-agent worker model:" in no_save_text
    assert "saving is disabled" in no_save_text


def test_agents_model_bare_shows_policy_routing_team_allowed_and_options(tmp_path):
    (config_dir() / "agents.json").write_text(
        json.dumps(
            {
                "model": "auto",
                "allowed_models": ["openai-codex:gpt-5.4", "anthropic:claude-sonnet-4-6"],
            }
        )
        + "\n"
    )
    (config_dir() / "implementation-routing.json").write_text(
        json.dumps(
            {
                "version": 1,
                "mode": "manual",
                "models": ["openai-codex:gpt-5.4"],
            }
        )
        + "\n"
    )
    runtime = _FakeRuntime(session=None, session_factory=None)
    app, stream = _make_app(tmp_path, runtime=runtime)
    app.controller.team = Team("duo", "anthropic:claude-opus-4-6", "openai-codex:gpt-5.4")

    asyncio.run(app.controller.run_command("/agents model"))
    text = stream.getvalue()
    assert (
        "Sub-agent worker model: auto (global; implementation routing -> openai-codex:gpt-5.4)"
        in text
    )
    assert "Active team: team:duo (anthropic:claude-opus-4-6 -> openai-codex:gpt-5.4)" in text
    assert "Allowed models: openai-codex:gpt-5.4, anthropic:claude-sonnet-4-6" in text
    assert "same     Use this session's model (anthropic:claude-opus-4-6)" in text
    assert "auto     Use implementation routing when configured, else same" in text
    assert "inherit  Follow global agents.json (currently: auto)" in text
    assert "Usage: /agents model [same | auto | inherit | MODEL]" in text

    # When routing picks a model blocked by allowed_models, say so clearly.
    (config_dir() / "implementation-routing.json").write_text(
        json.dumps({"version": 1, "mode": "manual", "models": ["openai:gpt-5"]}) + "\n"
    )
    stream.seek(0)
    stream.truncate()
    asyncio.run(app.controller.run_command("/agents model"))
    assert "route openai:gpt-5 blocked by allowed_models, falls back to same" in stream.getvalue()


def test_agents_model_overrides_validation_allowed_models_and_inherit(tmp_path, monkeypatch):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        save_chain("fast", ["openai:gpt-5", "anthropic:claude-sonnet-4-6"])
        app, stream = _make_app(tmp_path, runtime=_FakeRuntime(session=saved))
        controller = app.controller
        monkeypatch.setattr(
            controller,
            "model_suggestions",
            lambda: ["anthropic:claude-opus-4-6", "openai:gpt-5"],
        )

        async def run():
            await controller.run_command("/agents prefer")
            await controller.run_command("/agents model same")
            assert json.loads((saved.directory / "agents.json").read_text()) == {
                "usage": "prefer",
                "model": "same",
            }

            await controller.run_command("/agents model auto")
            assert controller.session_state()["agents"]["model"] == "auto"

            await controller.run_command("/agents model openai:gpt-5")
            assert controller.session_state()["agents"]["model"] == "openai:gpt-5"

            await controller.run_command("/agents model openai-codex@work:gpt-5.4")
            assert controller.session_state()["agents"]["model"] == "openai-codex@work:gpt-5.4"

            await controller.run_command("/agents model chain:fast")
            assert controller.session_state()["agents"]["model"] == "chain:fast"

            # Unknown catalog model warns but still saves.
            await controller.run_command("/agents model openai:gpt-custom")
            assert controller.session_state()["agents"]["model"] == "openai:gpt-custom"

            # Invalid specs and teams and missing chains are refused.
            await controller.run_command("/agents model bare-name")
            await controller.run_command("/agents model team:duo")
            await controller.run_command("/agents model chain:nope")
            await controller.run_command("/agents model same extra")
            assert controller.session_state()["agents"]["model"] == "openai:gpt-custom"

            # `model inherit` clears only `model` and preserves `usage`.
            await controller.run_command("/agents model inherit")
            assert json.loads((saved.directory / "agents.json").read_text()) == {"usage": "prefer"}
            assert controller.session_state()["agents"]["model"] == "same"

            # allowed_models rejects unlisted specs while allowing listed specs and keywords.
            (config_dir() / "agents.json").write_text(
                json.dumps({"allowed_models": ["openai:gpt-5"]}) + "\n"
            )
            await controller.run_command("/agents model anthropic:claude-opus-4-6")
            assert controller.session_state()["agents"]["model"] == "same"
            await controller.run_command("/agents model openai:gpt-5")
            assert controller.session_state()["agents"]["model"] == "openai:gpt-5"
            await controller.run_command("/agents model auto")
            assert controller.session_state()["agents"]["model"] == "auto"

        asyncio.run(run())
        text = stream.getvalue()
        assert "Not in the /model catalog, so check the spelling: openai:gpt-custom" in text
        assert "Invalid model entry" in text
        assert "lead-plus-worker team" in text
        assert "Unknown fallback chain: chain:nope" in text
        assert "is not permitted by allowed_models (openai:gpt-5)" in text
        assert "Sub-agent worker model for this session: inherit (effective: same)." in text
    finally:
        saved.close()


def test_agents_status_reports_effective_policy_sources_limits_and_legacy_context(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        (config_dir() / "agents.json").write_text(
            json.dumps(
                {
                    "usage": "auto",
                    "model": "auto",
                    "max_concurrent": 0,
                    "token_budget": 25000,
                }
            )
            + "\n"
        )
        (saved.directory / "agents.json").write_text(json.dumps({"usage": "prefer"}) + "\n")
        save_preferences(subagent_models="openai:gpt-5")
        app, stream = _make_app(tmp_path, runtime=_FakeRuntime(session=saved))
        app.controller.team = Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5")

        asyncio.run(app.controller.run_command("/agents status"))
        text = stream.getvalue()
        assert "Usage: prefer (session override)" in text
        assert "Worker model: auto (global; no active route, falls back to same)" in text
        assert "Max concurrent: unlimited (global)" in text
        assert "Token budget: 25,000 (global)" in text
        assert "Allowed models: any (default)" in text
        assert "Active team: team:duo (anthropic:claude-opus-4-6 -> openai:gpt-5)" in text
        assert "Legacy /subagents list: openai:gpt-5" in text
        assert f"Global config: {config_dir() / 'agents.json'}" in text
        assert f"Session config: {saved.directory / 'agents.json'}" in text

        overview = dict(app.controller.session_overview())["Sub-agents"]
        assert "prefer (session)" in overview
        assert "model: auto" in overview
        assert "max: unlimited" in overview
        assert "budget: 25,000" in overview
    finally:
        saved.close()


def test_agents_completions_local_and_hosted(tmp_path, monkeypatch):
    save_chain("fast", ["openai:gpt-5"])
    app, _ = _make_app(tmp_path)
    monkeypatch.setattr(
        app.controller,
        "model_suggestions",
        lambda: [
            "team:duo",
            "chain:fast",
            "anthropic:claude-opus-4-6",
            "openai:gpt-5",
            "openai:gpt-5.4",
        ],
    )
    completer = SlashCompleter(app.registry)

    def complete(text: str, comp=completer):
        return [
            (item.text, item.start_position)
            for item in comp.get_completions(Document(text), CompleteEvent())
        ]

    # Top-level subcommands with descriptions.
    top = list(completer.get_completions(Document("/agents "), CompleteEvent()))
    assert [item.text for item in top] == ["off", "auto", "prefer", "inherit", "model", "status"]
    assert all(item.display_meta_text for item in top)
    assert complete("/agents p") == [("prefer", -1)]
    assert complete("/agents st") == [("status", -2)]
    assert complete("/agents off ") == []
    assert complete("/agents status ") == []

    # `/agents model ` offers same/auto/inherit, chains, and latest single models (no team:).
    model_items = [text for text, _ in complete("/agents model ")]
    assert model_items[:4] == ["same", "auto", "inherit", "chain:fast"]
    assert "anthropic:claude-opus-4-6" in model_items
    assert "openai:gpt-5.4" in model_items
    assert "team:duo" not in model_items
    assert complete("/agents model aut") == [("auto", -3)]
    assert complete("/agents model claude") == [("anthropic:claude-opus-4-6", -6)]
    assert complete("/agents model auto ") == []

    # RemoteController completes identically via session_state + COMPLETERS.
    assert "agents_completions" in COMPLETERS
    remote = RemoteController(Mock(), app.activity)
    remote.apply_state(app.controller.session_state())
    remote_completer = SlashCompleter(remote.registry)
    assert [t for t, _ in complete("/agents ", remote_completer)] == [
        "off",
        "auto",
        "prefer",
        "inherit",
        "model",
        "status",
    ]
    remote_models = [t for t, _ in complete("/agents model ", remote_completer)]
    assert remote_models[:4] == ["same", "auto", "inherit", "chain:fast"]
    assert "team:duo" not in remote_models

    # With allowed_models configured, explicit completions restrict to allowed_models.
    (config_dir() / "agents.json").write_text(
        json.dumps({"allowed_models": ["openai:gpt-5"]}) + "\n"
    )
    assert [t for t, _ in complete("/agents model ")] == ["same", "auto", "inherit", "openai:gpt-5"]
    remote.apply_state(app.controller.session_state())
    assert [t for t, _ in complete("/agents model ", remote_completer)] == [
        "same",
        "auto",
        "inherit",
        "openai:gpt-5",
    ]


def test_controller_app_status_and_session_directory_exposure(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        (saved.directory / "agents.json").write_text(json.dumps({"usage": "prefer"}) + "\n")

        # Resumed session exposes session_directory and overrides while startup_pending.
        app, _ = _make_app(tmp_path, runtime=_FakeRuntime(session=None))
        app.controller._saved_session = saved
        app.controller.startup_pending = True
        pending_state = app.controller.session_state()
        assert pending_state["session_id"] == saved.info.id
        assert pending_state["session_directory"] == str(saved.directory)
        assert pending_state["agents"]["session_directory"] == str(saved.directory)
        assert pending_state["agents"]["session_path"] == str(saved.directory / "agents.json")
        assert pending_state["agents"]["usage"] == "prefer"
        assert pending_state["agents"]["session_overrides"] == {"usage": "prefer"}

        # External edit (simulating Mac UI PCodeAgentSettings writing session agents.json directly)
        # is reflected immediately in controller app status and /status.
        app.controller.startup_pending = False
        app.controller.runtime.session = saved
        (saved.directory / "agents.json").write_text(
            json.dumps({"usage": "off", "model": "openai:gpt-5"}) + "\n"
        )
        refreshed = app.controller.session_state()
        assert refreshed["session_directory"] == str(saved.directory)
        assert refreshed["agents"]["usage"] == "off"
        assert refreshed["agents"]["model"] == "openai:gpt-5"
        assert refreshed["agents"]["session_overrides"] == {
            "usage": "off",
            "model": "openai:gpt-5",
        }
        assert dict(app.controller.session_overview())["Sub-agents"] == "off (session)"
    finally:
        saved.close()


def test_hosted_session_exposes_session_directory_and_runs_agents_commands(tmp_path):
    import os
    import tempfile

    from pcode.host import SessionHost
    from pcode.host_protocol import HostEntry, socket_path

    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")

    async def run():
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-agents-") as short_dir:
            host_dir = Path(short_dir)
            entry = HostEntry(
                id="ag01",
                pid=os.getpid(),
                model="anthropic:claude-opus-4-6",
                workspace=str(tmp_path),
                session_id=saved.info.id,
            )
            host = SessionHost(entry, host_dir)
            host.controller.model = "anthropic:claude-opus-4-6"
            host.controller.workspace = tmp_path
            host.controller.runtime = _FakeRuntime(session=saved)
            host.controller.startup_pending = False
            host.controller.ready.set()
            await host.serve()
            host.push_state()
            host.start()
            try:
                view = Mock()
                remote, welcome = await RemoteController.connect(
                    socket_path(entry.id, host_dir), view, host.activity
                )
                try:
                    await remote.start(welcome)
                    assert welcome["session"]["session_directory"] == str(saved.directory)
                    assert welcome["session"]["agents"]["usage"] == "auto"
                    assert welcome["session"]["agents"]["session_directory"] == str(saved.directory)

                    remote.command("/agents prefer")
                    for _ in range(50):
                        if remote.state.get("agents", {}).get("usage") == "prefer":
                            break
                        await asyncio.sleep(0.02)

                    assert remote.state["session_directory"] == str(saved.directory)
                    assert remote.state["agents"]["usage"] == "prefer"
                    assert remote.state["agents"]["session_overrides"] == {"usage": "prefer"}
                finally:
                    await remote.detach()
            finally:
                host.stop()
                await host.close()

    try:
        asyncio.run(run())
    finally:
        saved.close()
