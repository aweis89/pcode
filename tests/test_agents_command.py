"""Focused tests for `/agents` CLI controls, completions, status, and app state."""

from __future__ import annotations

import asyncio
import json
import os
import tempfile
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from rich.console import Console

from pcode import agent_policy
from pcode import implementation_routing as routing
from pcode.app import PreviewApp
from pcode.commands import SlashCompleter
from pcode.controller import TERMINAL_COMMANDS, bare_agents, runs_in_terminal
from pcode.fallback_chains import save_chain
from pcode.host import SessionHost
from pcode.host_protocol import HostEntry, socket_path
from pcode.preferences import config_dir, save_preferences
from pcode.remote import COMPLETERS, RemoteController
from pcode.sessions import SavedSession
from pcode.teams import Team
from pcode.workers import Worker


@pytest.fixture(autouse=True)
def agent_policy_env(tmp_path, monkeypatch):
    cfg = tmp_path / "config"
    cfg.mkdir()
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(cfg))
    agent_policy.clear_caches()
    routing.clear_caches()
    yield
    agent_policy.clear_caches()
    routing.clear_caches()


def _runtime(
    session: SavedSession | None = None,
    session_factory=None,
    *,
    worker_tokens: int | None = None,
):
    rt = SimpleNamespace(
        session=session,
        session_factory=session_factory,
        turns=0,
        input_tokens=0,
        output_tokens=0,
        totals=SimpleNamespace(cache_read=0, cache_write=0, uncached_input=0),
        agent=SimpleNamespace(model=None) if worker_tokens is not None else None,
        tree=None,
        mcp=None,
        jobs=None,
        history=(),
        context_history=(),
        request_parameters=None,
        worker_tokens=lambda: worker_tokens or 0,
    )

    def _open_session():
        if rt.session is None and rt.session_factory is not None:
            rt.session = rt.session_factory()
        return rt.session

    rt._open_session = _open_session
    return rt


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
    app.handle("/agents")
    assert "No sub-agents yet. They appear once the model delegates a task." in stream.getvalue()
    assert app.next_step is None

    app.activity.workers.items.append(Worker(call_id="c1", agent="worker", task="check"))
    app.handle("/agents")
    assert app.next_step.func == app.conversation_pickers.read_workers

    app.next_step = None
    seen: list[str] = []

    async def fake_run_command(text: str, *, idle: bool, tag) -> None:
        seen.append(text)
        app.agents("")

    app.run_command = fake_run_command
    asyncio.run(app.controller.dispatch("/agents", idle=True))
    assert seen == ["/agents"]
    assert app.next_step.func == app.conversation_pickers.read_workers


def test_agents_global_and_session_usage_overrides_persist_and_inherit(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        app, stream = _make_app(tmp_path, runtime=_runtime(session=saved))
        controller = app.controller
        changed = 0
        orig = controller.view.session_changed

        def record_changed():
            nonlocal changed
            changed += 1
            orig()

        controller.view.session_changed = record_changed
        agent_policy.set_global("usage", "prefer")
        assert controller.session_state()["agents"]["usage"] == "prefer"
        assert controller.session_state()["agents"]["sources"]["usage"] == "global"
        assert controller.session_state()["agents"]["session_overrides"] == {}

        async def run():
            await controller.run_command("/agents off")
            assert json.loads((saved.directory / "agents.json").read_text()) == {
                "version": 1,
                "usage": "off",
            }
            assert controller.session_state()["agents"]["sources"]["usage"] == "session"
            assert controller.session_state()["agents"]["session_overrides"] == {"usage": "off"}
            assert dict(controller.overview.rows())["Sub-agents"] == "off (session)"

            await controller.run_command("/agents auto")
            assert "auto (session)" in dict(controller.overview.rows())["Sub-agents"]
            await controller.run_command("/agents prefer")
            assert controller.session_state()["agents"]["session_overrides"] == {"usage": "prefer"}

            await controller.run_command("/agents inherit")
            assert not (saved.directory / "agents.json").exists()
            assert controller.session_state()["agents"]["usage"] == "prefer"
            assert controller.session_state()["agents"]["sources"]["usage"] == "global"
            assert controller.session_state()["agents"]["session_overrides"] == {}

            for bad in ("/agents off extra", "/agents bogus", "/agents inherit extra"):
                await controller.run_command(bad)

        asyncio.run(run())
        text = stream.getvalue()
        assert "Sub-agents for this session: off." in text
        assert "Sub-agents for this session: inherit (effective: prefer)." in text
        assert "Usage: /agents" in text
        assert changed >= 4
    finally:
        saved.close()


def test_agents_override_creates_session_before_turn_one_and_refuses_no_save(tmp_path):
    created: list[SavedSession] = []

    def factory() -> SavedSession:
        session = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
        created.append(session)
        return session

    app, _ = _make_app(tmp_path, runtime=_runtime(session=None, session_factory=factory))
    controller = app.controller
    try:
        assert controller.session_state()["session_directory"] == ""
        assert controller.session_state()["saving"] is True

        async def run():
            await controller.run_command("/agents inherit")
            assert not created
            await controller.run_command("/agents prefer")
            assert len(created) == 1
            session_dir = created[0].directory
            assert json.loads((session_dir / "agents.json").read_text()) == {
                "version": 1,
                "usage": "prefer",
            }
            assert controller.session_state()["session_directory"] == str(session_dir)

        asyncio.run(run())
    finally:
        for session in created:
            session.close()

    no_save_app, no_save_stream = _make_app(tmp_path, runtime=_runtime())

    async def run_no_save():
        for cmd in (
            "/agents status",
            "/agents model",
            "/agents inherit",
            "/agents prefer",
            "/agents model auto",
        ):
            await no_save_app.controller.run_command(cmd)

    asyncio.run(run_no_save())
    no_save_text = no_save_stream.getvalue()
    assert "Sub-agents usage:" in no_save_text
    assert "Sub-agent worker model:" in no_save_text
    assert "saving is disabled" in no_save_text


def test_agents_model_bare_and_overrides_with_allowed_models(tmp_path, monkeypatch):
    agent_policy.set_global("model", "auto")
    agent_policy.set_global(
        "allowed_models", ["openai-codex:gpt-5.4", "anthropic:claude-sonnet-4-6"]
    )
    (config_dir() / "implementation-routing.json").write_text(
        json.dumps({"version": 1, "mode": "auto", "models": ["openai-codex:gpt-5.4"]}) + "\n"
    )
    app, stream = _make_app(tmp_path, runtime=_runtime())
    app.controller.session_model.set_team(
        Team("duo", "anthropic:claude-opus-4-6", "openai-codex:gpt-5.4")
    )

    asyncio.run(app.controller.run_command("/agents model"))
    text = stream.getvalue()
    assert "Sub-agent worker model: auto (global)" in text
    assert "Effective: openai-codex:gpt-5.4 (Model team: duo)" in text
    assert "Allowed models: openai-codex:gpt-5.4, anthropic:claude-sonnet-4-6" in text
    assert "inherit (global: auto)" in text

    # Disallowed route is skipped; fallback session model outside allowlist is shown as blocked.
    app.controller.session_model.set_team(None)
    (config_dir() / "implementation-routing.json").write_text(
        json.dumps({"version": 1, "mode": "auto", "models": ["openai:gpt-5"]}) + "\n"
    )
    stream.seek(0)
    stream.truncate()
    asyncio.run(app.controller.run_command("/agents model"))
    assert (
        "Effective: anthropic:claude-opus-4-6 (Default worker model) — blocked:"
        in stream.getvalue()
    )

    # Model overrides, validation, chains, catalog warning, inherit, and allowed_models fail-closed.
    agent_policy.set_global("allowed_models", None)
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        save_chain("fast", ["openai:gpt-5", "anthropic:claude-sonnet-4-6"])
        app, stream = _make_app(tmp_path, runtime=_runtime(session=saved))
        controller = app.controller
        monkeypatch.setattr(
            controller,
            "model_suggestions",
            lambda: ["anthropic:claude-opus-4-6", "openai:gpt-5"],
        )

        async def run():
            await controller.run_command("/agents prefer")
            for spec in (
                "same",
                "auto",
                "openai:gpt-5",
                "openai-codex@work:gpt-5.4",
                "chain:fast",
                "openai:gpt-custom",
            ):
                await controller.run_command(f"/agents model {spec}")
                assert controller.session_state()["agents"]["model"] == spec

            for bad in ("bare-name", "team:duo", "chain:nope", "same extra"):
                await controller.run_command(f"/agents model {bad}")
            assert controller.session_state()["agents"]["model"] == "openai:gpt-custom"

            await controller.run_command("/agents model inherit")
            assert json.loads((saved.directory / "agents.json").read_text()) == {
                "version": 1,
                "usage": "prefer",
            }
            assert controller.session_state()["agents"]["model"] == "auto"

            # allowed_models rejects unlisted specs while allowing listed specs and keywords.
            agent_policy.set_global("allowed_models", ["openai:gpt-5"])
            await controller.run_command("/agents model anthropic:claude-opus-4-6")
            assert controller.session_state()["agents"]["model"] == "auto"
            await controller.run_command("/agents model openai:gpt-5")
            assert controller.session_state()["agents"]["model"] == "openai:gpt-5"
            # `auto` clears the session override, the same as inherit.
            await controller.run_command("/agents model auto")
            assert controller.session_state()["agents"]["model"] == "auto"
            assert controller.session_state()["agents"]["sources"]["model"] == "global"
            assert "model" not in json.loads((saved.directory / "agents.json").read_text())

            # Malformed allowed_models fails closed.
            (config_dir() / "agents.json").write_text(
                json.dumps({"version": 1, "allowed_models": "not-a-list"}) + "\n"
            )
            await controller.run_command("/agents model openai:gpt-5")
            assert controller.session_state()["agents"]["model"] == "same"
            assert controller.session_state()["agents"]["sources"]["model"] == "default"

        asyncio.run(run())
        out = stream.getvalue()
        assert "Not in the /model catalog, so check the spelling: openai:gpt-custom" in out
        assert "Invalid model entry" in out
        assert "lead-plus-worker team" in out
        assert "Unknown fallback chain: chain:nope" in out
        assert "not in allowed_models (openai:gpt-5)" in out
        assert "allowed_models) in agents.json is malformed" in out
        assert "Sub-agent worker model for this session: inherit (effective: auto)." in out
        assert "inherit (auto now means inherit) (effective: auto)." in out
    finally:
        saved.close()


def test_agents_status_reuses_format_policy_status_and_overview(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        agent_policy.set_global("usage", "auto")
        agent_policy.set_global("model", "auto")
        agent_policy.set_global("max_concurrent", 0)
        agent_policy.set_global("token_budget", 25_000)
        agent_policy.set_session(saved.directory, "usage", "prefer")
        save_preferences(subagent_models="openai:gpt-5")
        app, stream = _make_app(tmp_path, runtime=_runtime(session=saved, worker_tokens=1_250))
        app.controller.session_model.set_team(
            Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5")
        )
        app.activity.workers.items.append(Worker(call_id="c1", agent="worker", task="check"))

        asyncio.run(app.controller.run_command("/agents status"))
        text = stream.getvalue()
        assert "Sub-agents usage: prefer (session)" in text
        assert "Configured model: auto (global)" in text
        assert "Effective worker model: openai:gpt-5 (Model team: duo)" in text
        assert "Max concurrent: unlimited (global), 1 active" in text
        assert "Token budget: 25,000 (global), 1,250 used" in text
        assert "Legacy /subagents list: openai:gpt-5" in text
        assert f"Global config: {agent_policy.global_policy_path()}" in text
        assert f"Session config: {agent_policy.session_policy_path(saved.directory)}" in text

        overview = dict(app.controller.overview.rows())["Sub-agents"]
        assert "prefer (session)" in overview
        assert "model: auto" in overview
        assert "max: unlimited" in overview
        assert "budget: 25,000" in overview

        agent_policy.set_global("model", None)
        stream.seek(0)
        stream.truncate()
        asyncio.run(app.controller.run_command("/agents status"))
        assert "Effective worker model: openai:gpt-5 (Model team: duo)" in stream.getvalue()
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

    top = list(completer.get_completions(Document("/agents "), CompleteEvent()))
    assert [item.text for item in top] == ["off", "auto", "prefer", "inherit", "model", "status"]
    assert all(item.display_meta_text for item in top)
    assert complete("/agents p") == [("prefer", -1)]
    assert complete("/agents off ") == []

    model_items = [text for text, _ in complete("/agents model ")]
    assert model_items[:3] == ["same", "inherit", "chain:fast"]
    assert "anthropic:claude-opus-4-6" in model_items
    assert "openai:gpt-5.4" in model_items
    assert "team:duo" not in model_items
    assert complete("/agents model claude") == [("anthropic:claude-opus-4-6", -6)]
    assert complete("/agents model same ") == [("--save", 0)]
    assert complete("/agents model openai:gpt-5 --s") == [("--save", -3)]
    assert complete("/agents model same --save ") == []

    assert "agents_completions" in COMPLETERS
    remote = RemoteController(Mock(), app.activity)
    remote.apply_state(app.controller.session_state())
    remote_comp = SlashCompleter(remote.registry)
    assert [t for t, _ in complete("/agents ", remote_comp)] == [
        "off",
        "auto",
        "prefer",
        "inherit",
        "model",
        "status",
    ]
    assert [t for t, _ in complete("/agents model ", remote_comp)][:3] == [
        "same",
        "inherit",
        "chain:fast",
    ]

    agent_policy.set_global("allowed_models", ["openai:gpt-5"])
    for comp in (completer, remote_comp):
        remote.apply_state(app.controller.session_state())
        assert [t for t, _ in complete("/agents model ", comp)] == [
            "same",
            "inherit",
            "openai:gpt-5",
        ]

    (config_dir() / "agents.json").write_text(
        json.dumps({"version": 1, "allowed_models": "bad"}) + "\n"
    )
    remote.apply_state(app.controller.session_state())
    for comp in (completer, remote_comp):
        assert [t for t, _ in complete("/agents model ", comp)] == ["same", "inherit"]


def test_app_state_exposure_and_real_hosted_session(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        agent_policy.set_session(saved.directory, "usage", "prefer")
        app, _ = _make_app(tmp_path, runtime=_runtime(session=None))
        app.controller._saved_session = saved
        app.controller.startup_pending = True
        pending = app.controller.session_state()
        assert pending["session_id"] == saved.info.id
        assert pending["session_directory"] == str(saved.directory)
        assert pending["agents"]["usage"] == "prefer"
        assert pending["agents"]["session_overrides"] == {"usage": "prefer"}

        app.controller.startup_pending = False
        app.controller.runtime.session = saved
        agent_policy.set_session(saved.directory, "usage", "off")
        agent_policy.set_session(saved.directory, "model", "openai:gpt-5")
        refreshed = app.controller.session_state()
        assert refreshed["agents"]["session_overrides"] == {"usage": "off", "model": "openai:gpt-5"}
        assert dict(app.controller.overview.rows())["Sub-agents"] == "off (session)"

        # Reset for real hosted SessionHost + RemoteController test.
        agent_policy.set_session(saved.directory, "usage", None)
        agent_policy.set_session(saved.directory, "model", None)

        async def run_hosted():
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
                host.controller.session_model.start_on("anthropic:claude-opus-4-6")
                host.controller.workspace = tmp_path
                host.controller.runtime = _runtime(session=saved)
                host.controller.startup_pending = False
                host.controller.open_queue()
                await host.serve()
                host.push_state()
                host.start()
                try:
                    remote, welcome = await RemoteController.connect(
                        socket_path(entry.id, host_dir), Mock(), host.activity
                    )
                    try:
                        await remote.start(welcome)
                        assert welcome["session"]["session_directory"] == str(saved.directory)
                        assert welcome["session"]["agents"]["usage"] == "auto"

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

        asyncio.run(run_hosted())
    finally:
        saved.close()


def test_agents_model_save_pairs_with_the_lead(tmp_path):
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, tmp_path / "sessions")
    try:
        app, stream = _make_app(tmp_path, runtime=_runtime(session=saved))
        controller = app.controller

        async def run(*commands):
            for command in commands:
                await controller.run_command(command)

        # A session override is cleared so the saved pairing takes effect.
        asyncio.run(run("/agents model openai:gpt-5", "/agents model openai:gpt-5.4 --save"))
        assert agent_policy.pairing_for("anthropic:claude-opus-4-6") == "openai:gpt-5.4"
        assert controller.session_state()["agents"]["session_overrides"] == {}
        assert controller.session_state()["agents"]["pairing"] == "openai:gpt-5.4"
        text = stream.getvalue()
        assert (
            "Saved pairing: when the lead is anthropic:claude-opus-4-6, workers use openai:gpt-5.4."
            " Cleared this session's worker model override." in text
        )

        # Without an override to clear, the reply doesn't claim one.
        stream.seek(0)
        stream.truncate()
        asyncio.run(run("/agents model openai:gpt-5.4 --save"))
        assert "Cleared this session's" not in stream.getvalue()

        stream.seek(0)
        stream.truncate()
        asyncio.run(run("/agents status", "/agents model"))
        text = stream.getvalue()
        assert "Pairing: anthropic:claude-opus-4-6 → openai:gpt-5.4 (global)" in text
        assert (
            "Effective worker model: openai:gpt-5.4 (Pairing for anthropic:claude-opus-4-6)" in text
        )
        assert "Pairing for this lead: openai:gpt-5.4" in text

        # A bare name takes the session's provider when the catalog lists it there.
        asyncio.run(run("/agents model claude-sonnet-4-6 --save"))
        assert agent_policy.pairing_for("anthropic:claude-opus-4-6") == (
            "anthropic:claude-sonnet-4-6"
        )

        stream.seek(0)
        stream.truncate()
        asyncio.run(run("/agents model same --save", "/agents model inherit --save"))
        assert agent_policy.pairing_for("anthropic:claude-opus-4-6") is None
        text = stream.getvalue()
        assert "Removed the worker pairing for anthropic:claude-opus-4-6" in text
        assert "same --save to unpair" in text

        # Team sessions refuse --save.
        controller.session_model.set_team(Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5"))
        asyncio.run(run("/agents model openai:gpt-5 --save"))
        assert "--save pairs a worker with one lead model" in stream.getvalue()
        assert agent_policy.pairing_for("anthropic:claude-opus-4-6") is None
    finally:
        saved.close()
