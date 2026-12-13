"""Tests for model teams (`team:NAME`): storage, CLI, controller, hooks, and UI."""

from __future__ import annotations

import asyncio
import json
from io import StringIO
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import ModelRequest, ToolCallPart, ToolReturnPart, UserPromptPart
from rich.console import Console

from pcode.app import PreviewApp
from pcode.fallback_chains import save_chain
from pcode.live import AgentRuntime
from pcode.model_ui import custom_pattern, model_items
from pcode.pick_ui import visible
from pcode.sessions import SavedSession, read_info
from pcode.teams import (
    REMINDER_TAG,
    TEAM_PREFIX,
    Team,
    TeamCapability,
    get_team,
    is_team_spec,
    list_teams,
    load_teams,
    parse_team_name,
    refuse_team,
    remove_team,
    resolve_team,
    save_team,
    teams_path,
)


def _make_app(
    tmp_path,
    monkeypatch,
    *,
    model: str | None = "openai:gpt-5",
    runtime=None,
    saved_session=None,
    resume: bool = False,
    save: bool = False,
):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_STATE_DIR", str(tmp_path / "state"))
    buffer = StringIO()
    app = PreviewApp(
        model=model,
        workspace=tmp_path,
        session_dir=tmp_path / "sessions",
        runtime=runtime,
        saved_session=saved_session,
        resume=resume,
        save=save,
        console=Console(file=buffer, width=200),
    )
    return app, buffer


# --- Storage & validation ---


def test_team_storage_crud_and_specs(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))

    assert is_team_spec("team:duo")
    assert not is_team_spec("team:")
    assert not is_team_spec("openai:gpt-5")
    assert parse_team_name("team:duo") == "duo"
    assert parse_team_name("openai:gpt-5") is None

    assert teams_path() == tmp_path / "teams.json"
    assert load_teams() == {}
    assert list_teams() == {}

    saved = save_team("zeta", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    assert saved == Team("zeta", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    assert saved.spec == "team:zeta"
    save_team("alpha", "openai@work:gpt-5", "chain:fast")
    save_team("wild", "openai@*:gpt-5", "anthropic:claude-haiku-4-5")

    raw = json.loads(teams_path().read_text(encoding="utf-8"))
    assert raw["version"] == 1
    assert raw["teams"]["zeta"] == {
        "lead": "anthropic:claude-opus-4-6",
        "worker": "openai:gpt-5.4",
    }

    listed = list_teams()
    assert list(listed) == ["alpha", "wild", "zeta"]
    assert get_team("alpha") == Team("alpha", "openai@work:gpt-5", "chain:fast")
    assert resolve_team("team:zeta") == saved

    # Replacing overwrites cleanly.
    updated = save_team("zeta", "anthropic:claude-opus-4-6", "openai:gpt-5-mini")
    assert get_team("zeta") == updated

    assert remove_team("alpha") is True
    assert remove_team("alpha") is False
    assert get_team("alpha") is None


def test_team_storage_skips_malformed_entries(tmp_path):
    path = tmp_path / "teams.json"
    path.write_text(
        json.dumps(
            {
                "version": 1,
                "teams": {
                    "good": {"lead": "anthropic:claude-opus-4-6", "worker": "openai:gpt-5"},
                    "bad name!": {"lead": "openai:gpt-5", "worker": "openai:gpt-5"},
                    "missing_worker": {"lead": "openai:gpt-5"},
                    "nested": {"lead": "team:good", "worker": "openai:gpt-5"},
                    "bad_provider": {"lead": "bogus:model", "worker": "openai:gpt-5"},
                    "not_a_dict": ["openai:gpt-5"],
                },
            }
        ),
        encoding="utf-8",
    )
    loaded = load_teams(path)
    assert list(loaded) == ["good"]
    assert loaded["good"] == Team("good", "anthropic:claude-opus-4-6", "openai:gpt-5")


def test_team_validation_rejects_nesting_and_bad_names(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))

    with pytest.raises(ValueError, match="cannot be empty"):
        save_team("", "openai:gpt-5", "openai:gpt-5-mini")
    with pytest.raises(ValueError, match="Invalid team name"):
        save_team("-bad", "openai:gpt-5", "openai:gpt-5-mini")
    with pytest.raises(ValueError, match="lead-plus-worker team"):
        save_team("outer", "team:inner", "openai:gpt-5")
    with pytest.raises(ValueError, match="lead-plus-worker team"):
        save_team("outer", "openai:gpt-5", "team:inner")
    with pytest.raises(ValueError, match="PROVIDER:MODEL"):
        save_team("bad", "noprov", "openai:gpt-5")
    with pytest.raises(ValueError, match="Unknown model team"):
        resolve_team("team:missing")


# --- Side-model refusals ---


def test_side_models_and_chains_refuse_teams(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_STATE_DIR", str(tmp_path / "state"))
    from pcode.agent import side_model
    from pcode.aside import prompt_target
    from pcode.preferences import SETTINGS
    from pcode.profiles import set_profile_fallback_models

    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        refuse_team("team:duo")
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        side_model("team:duo")
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        save_chain("work", ["team:duo"])
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        set_profile_fallback_models("default", ["team:duo"])
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        SETTINGS["manager_worker_model"].validate("manager_worker_model", "team:duo")
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        SETTINGS["advisor_model"].validate("advisor_model", "team:duo")
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        SETTINGS["subagent_models"].validate("subagent_models", "openai:gpt-5,team:duo")

    # `$team:duo` is parsed as a target (not silently sent as prompt text) and then refused.
    target, text = prompt_target("$team:duo explain this")
    assert target is not None and target.model == "team:duo"
    assert text == "explain this"
    with pytest.raises(ValueError, match="pick it with /model team:duo"):
        side_model(target.model)


# --- Settings backend CLI (profile_settings_cli) ---


def test_profile_settings_cli_team_actions_and_catalog(tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_STATE_DIR", str(tmp_path / "state"))
    from pcode.profiles import run_profile_auth_cli

    assert (
        run_profile_auth_cli(["team-save", "zeta", "anthropic:claude-opus-4-6", "openai:gpt-5.4"])
        == 0
    )
    assert run_profile_auth_cli(["team-save", "alpha", "openai:gpt-5", "chain:fast"]) == 0

    capsys.readouterr()
    assert run_profile_auth_cli(["fallback-catalog"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["teams"] == [
        {"name": "alpha", "lead": "openai:gpt-5", "worker": "chain:fast"},
        {"name": "zeta", "lead": "anthropic:claude-opus-4-6", "worker": "openai:gpt-5.4"},
    ]

    # Invalid save fails via _fail with nonzero exit.
    capsys.readouterr()
    code = run_profile_auth_cli(["team-save", "bad", "team:alpha", "openai:gpt-5"])
    assert code == 1
    assert "lead-plus-worker team" in capsys.readouterr().err

    # Wrong arity for team-* fails with exit 2.
    capsys.readouterr()
    assert run_profile_auth_cli(["team-save", "only-two", "openai:gpt-5"]) == 2
    assert "Invalid arguments" in capsys.readouterr().err

    # Remove existing succeeds; removing missing fails.
    assert run_profile_auth_cli(["team-remove", "alpha"]) == 0
    assert get_team("alpha") is None
    capsys.readouterr()
    assert run_profile_auth_cli(["team-remove", "alpha"]) == 1
    assert "No model team named alpha" in capsys.readouterr().err


# --- Controller: picking, switching, /team, completions, status, state ---


def test_pick_team_activates_lead_persists_and_plain_model_clears(tmp_path, monkeypatch):
    runtime = AgentRuntime(Agent("test"))
    app, buffer = _make_app(tmp_path, monkeypatch, model="openai:gpt-5", runtime=runtime)
    monkeypatch.setattr("pcode.agent.create_agent", lambda *args, **kwargs: Agent("test"))
    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    async def run():
        await app.switch_model("team:duo")
        assert app.model == "anthropic:claude-opus-4-6"
        assert app.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
        assert runtime.team == app.team

        from pcode.preferences import load_preferences

        prefs = load_preferences()
        assert prefs["model"] == "anthropic:claude-opus-4-6"
        assert prefs["team"] == "duo"

        # Status overview and session_state expose the active team.
        overview = dict(app.controller.session_overview())
        assert overview["Model"] == "anthropic:claude-opus-4-6"
        assert overview["Team"] == "team:duo: anthropic:claude-opus-4-6 → openai:gpt-5.4"

        state = app.controller.session_state()
        assert state["model"] == "anthropic:claude-opus-4-6"
        assert state["team"] == {
            "name": "duo",
            "lead": "anthropic:claude-opus-4-6",
            "worker": "openai:gpt-5.4",
        }
        assert state["teams"] == [state["team"]]

        # Switching to the same lead as a plain model clears the team.
        await app.switch_model("anthropic:claude-opus-4-6")
        assert app.model == "anthropic:claude-opus-4-6"
        assert app.team is None
        assert runtime.team is None
        assert load_preferences().get("team") is None
        assert "Team" not in dict(app.controller.session_overview())
        assert app.controller.session_state()["team"] is None

    asyncio.run(run())


def test_team_slash_command_lifecycle_and_live_edit(tmp_path, monkeypatch):
    runtime = AgentRuntime(Agent("test"))
    app, buffer = _make_app(tmp_path, monkeypatch, model="openai:gpt-5", runtime=runtime)
    monkeypatch.setattr("pcode.agent.create_agent", lambda *args, **kwargs: Agent("test"))

    async def run():
        await app.controller.manage_teams("list")
        assert "No model teams configured" in buffer.getvalue()

        await app.controller.manage_teams("add duo anthropic:claude-opus-4-6 openai:gpt-5.4")
        await app.controller.manage_teams("use duo")
        assert app.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
        assert app.model == "anthropic:claude-opus-4-6"

        buffer.truncate(0)
        buffer.seek(0)
        await app.controller.manage_teams("")
        listed = buffer.getvalue()
        assert "team:duo: anthropic:claude-opus-4-6 -> openai:gpt-5.4" in listed
        assert "(active)" in listed

        # Editing the active team applies immediately to this session.
        await app.controller.manage_teams("add duo anthropic:claude-opus-4-6 openai:gpt-5-mini")
        assert app.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5-mini")
        assert runtime.team == app.team

        # Removing the active team leaves this session on it until switched.
        buffer.truncate(0)
        buffer.seek(0)
        await app.controller.manage_teams("remove duo")
        assert "keeps it until you pick another model" in buffer.getvalue()
        assert app.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5-mini")

        # `/team off` drops the team and keeps its lead.
        await app.controller.manage_teams("off")
        assert app.team is None
        assert app.model == "anthropic:claude-opus-4-6"
        assert runtime.team is None

    asyncio.run(run())


def test_completions_order_and_single_model_filtering(tmp_path, monkeypatch):
    app, _ = _make_app(tmp_path, monkeypatch, model="openai:gpt-5")
    monkeypatch.setattr("pcode.models.active_providers", lambda _: {"openai", "anthropic"})
    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    save_chain("work", ["openai:gpt-5", "anthropic:claude-opus-4-6"])

    # model_suggestions and /model completions put teams before chains.
    suggestions = app.controller.model_suggestions()
    assert suggestions.index("team:duo") < suggestions.index("chain:work")

    model_comps = [c.text for c in app.controller.model_command_completions("")]
    assert model_comps.index("team:duo") < model_comps.index("chain:work")

    # Single-model completers exclude teams.
    for comps in (
        list(app.controller.advisor_completions("")),
        list(app.controller.model_list_completions("")),
        list(app.controller.aside_completions("$")),
        list(app.controller.chain_completions("add c ")),
        list(app.controller.team_completions("add t ")),
    ):
        assert all(not c.text.startswith(TEAM_PREFIX) and "$team:" not in c.text for c in comps)

    # /team completions suggest team names for use/show/remove and models+chains for add.
    use_names = [c.text for c in app.controller.team_completions("use ")]
    assert use_names == ["duo"]
    add_models = [c.text for c in app.controller.team_completions("add newteam ")]
    assert "chain:work" in add_models


# --- Startup & resume ---


def test_startup_flag_saved_default_and_missing_saved_team(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_STATE_DIR", str(tmp_path / "state"))
    from pcode.preferences import default_startup_model, load_preferences, save_preferences

    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    # 1. `-m team:duo` expands to lead and sets team.
    app1, _ = _make_app(tmp_path, monkeypatch, model="team:duo")
    app1.controller._adopt_startup_team()
    assert app1.model == "anthropic:claude-opus-4-6"
    assert app1.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    # 2. Saved default (`model` + `team`) resolves via default_startup_model() and activates team.
    save_preferences(model="anthropic:claude-opus-4-6", team="duo")
    assert default_startup_model() == "team:duo"
    app2, _ = _make_app(tmp_path, monkeypatch, model=default_startup_model())
    app2.controller._adopt_startup_team()
    assert app2.model == "anthropic:claude-opus-4-6"
    assert app2.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    # 2b. Explicit plain `-m <lead>` does NOT re-enable the saved default team.
    app_plain, _ = _make_app(tmp_path, monkeypatch, model="anthropic:claude-opus-4-6")
    app_plain.controller._adopt_startup_team()
    assert app_plain.model == "anthropic:claude-opus-4-6"
    assert app_plain.team is None

    # 3. Saved team deleted: falls back to plain saved model, warns once, clears `team`.
    remove_team("duo")
    app3, buf3 = _make_app(tmp_path, monkeypatch, model=default_startup_model())
    app3.controller._adopt_startup_team()
    assert app3.model == "anthropic:claude-opus-4-6"
    assert app3.team is None
    assert "no longer exists" in buf3.getvalue()
    assert load_preferences().get("team") is None

    # 4. Standalone `team` preference (without `model`) resolves via default_startup_model().
    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    save_preferences(model=None, team="duo")
    assert default_startup_model() == "team:duo"


def test_resume_restores_saved_team_even_after_team_removed(tmp_path, monkeypatch):
    root = tmp_path / "sessions"
    saved = SavedSession.create("anthropic:claude-opus-4-6", tmp_path, root)
    runtime = AgentRuntime(Agent("test"), saved)
    app, _ = _make_app(
        tmp_path,
        monkeypatch,
        model="anthropic:claude-opus-4-6",
        runtime=runtime,
        saved_session=saved,
        save=True,
    )
    monkeypatch.setattr("pcode.agent.create_agent", lambda *args, **kwargs: Agent("test"))
    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    async def run():
        await app.switch_model("team:duo")
        info = read_info(saved.directory)
        assert info.team == {
            "name": "duo",
            "lead": "anthropic:claude-opus-4-6",
            "worker": "openai:gpt-5.4",
        }
        # Delete the team from teams.json and release the lock before resuming.
        remove_team("duo")
        runtime.close()

        # Startup resume restores the recorded snapshot.
        reopened = SavedSession.open(saved.info.id, root, tmp_path)
        app2, _ = _make_app(
            tmp_path,
            monkeypatch,
            model=reopened.info.model,
            saved_session=reopened,
            resume=True,
        )
        app2.controller._adopt_startup_team()
        assert app2.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
        reopened.close()

        # Interactive `/resume` restores it too.
        app3, _ = _make_app(
            tmp_path,
            monkeypatch,
            model="openai:gpt-5",
            runtime=AgentRuntime(Agent("test")),
        )
        await app3.controller.resume_session(saved.info.id)
        assert app3.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
        assert app3.controller.runtime.team == app3.team
        app3.controller.runtime.close()

    asyncio.run(run())


# --- Runtime hooks: worker injection, manager ordering, reminder ---


def _ctx(run_id: str = "run-1", *, side: bool = False, messages=None):
    from pcode.aside_guard import AsideGuard

    return SimpleNamespace(
        run_id=run_id,
        messages=messages or [],
        capabilities={"aside": AsideGuard()} if side else {},
    )


def _call(args: dict):
    return ToolCallPart(tool_name="delegate_task", args=args)


def test_live_global_routing(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", "AABB")
    monkeypatch.setattr("pcode.teams.time.time", lambda: 10000)
    path = tmp_path / "implementation-routing.json"
    team = Team("duo", "openai-codex:gpt-6.3-astra", "openai:gpt-5")
    cap = TeamCapability(team)
    first, second = "antigravity:gemini-4-carbon", "claude:claude-sonnet-5"

    def save(mode, **data):
        path.write_text(json.dumps(dict(mode=mode, models=[first, second], **data)))

    async def route(*, side=False, lead=team.lead, **args):
        ctx = _ctx(side=side)
        ctx.model = lead
        result = await cap.before_tool_execute(
            ctx, call=_call(args), tool_def=SimpleNamespace(name="delegate_task"), args=args
        )
        return result.get("model")

    async def run():
        assert await route() == team.worker
        save("manual")
        assert await route() == first
        assert await route(model="openai:o3") == "openai:o3"
        assert await route(side=True) is None
        assert await route(agent_name="specialist") is None
        request = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement")])])
        await cap.before_model_request(_ctx(messages=request.messages), request)
        assert len(request.messages[0].parts) == 2
        assert first in request.messages[0].parts[-1].content
        # A reset during the turn affects the next delegation, not running workers.
        save("manual", expires_at=10000)
        assert await route() == team.worker
        snapshot = {"routes": {"openai-codex": second}, "updated_at": 9999}
        save("auto", profiles={"aabb": snapshot})
        assert await route(lead=SimpleNamespace(system="openai-codex")) == second
        assert await route(lead=first) == team.worker
        grouped = {"routes": {"antigravity:claude": second}, "updated_at": 9999}
        save("auto", profiles={"aabb": grouped})
        assert await route(lead=first) == team.worker
        assert await route(lead="antigravity:gpt-5") == second
        assert await route(lead="antigravity:claude-sonnet-5") == second
        save("auto", profiles={"other": snapshot})
        assert await route() == team.worker
        save("auto", profiles={"aabb": {**snapshot, "updated_at": 9100}})
        assert await route() == team.worker
        save("off")
        assert await route() == team.worker
        for broken in ("{", "null", '{"mode":"manual","models":["team:bad"]}'):
            path.write_text(broken)
            assert await route() == team.worker

    asyncio.run(run())


def test_routing_changes_on_an_existing_plain_session(tmp_path, monkeypatch):
    from pydantic_ai.models.function import DeltaToolCall, FunctionModel

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    path = tmp_path / "implementation-routing.json"
    workers = []
    reminders = []

    def delegate_task(model: str = "") -> str:
        workers.append(model)
        return "done"

    async def respond(messages, info):
        parts = messages[-1].parts
        if any(isinstance(part, ToolReturnPart) for part in parts):
            yield "done"
        else:
            reminders.append(any(str(p.content).startswith(REMINDER_TAG) for p in parts))
            yield {0: DeltaToolCall(name="delegate_task", json_args="{}")}

    async def run():
        lead = FunctionModel(stream_function=respond)
        runtime = AgentRuntime(Agent(lead, tools=[delegate_task]))
        try:
            for mode in ("off", "manual", "off"):
                path.write_text(json.dumps({"mode": mode, "models": ["claude:claude-sonnet-5"]}))
                _ = [event async for event in runtime.stream("implement")]
                assert runtime.agent.model is lead and runtime.team is None
        finally:
            runtime.close()

    asyncio.run(run())
    assert reminders == [False, True, False]
    assert workers == ["", "claude:claude-sonnet-5", ""]


def test_team_capability_worker_injection_rules(monkeypatch):
    team = Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    cap = TeamCapability(team)
    delegate_def = SimpleNamespace(name="delegate_task")
    other_def = SimpleNamespace(name="read_file")

    async def run():
        # Main agent, default agent_name ("worker"), no model -> injects team.worker.
        args = {"task": "implement x"}
        out = await cap.before_tool_execute(
            _ctx(), call=_call(args), tool_def=delegate_def, args=args
        )
        assert out["model"] == "openai:gpt-5.4"

        # Explicit model from agent is preserved.
        explicit = {"task": "implement x", "model": "openai:o3"}
        out = await cap.before_tool_execute(
            _ctx(), call=_call(explicit), tool_def=delegate_def, args=explicit
        )
        assert out["model"] == "openai:o3"

        # Non-worker agent_name is untouched.
        other_agent = {"task": "explore", "agent_name": "researcher"}
        out = await cap.before_tool_execute(
            _ctx(), call=_call(other_agent), tool_def=delegate_def, args=other_agent
        )
        assert "model" not in out

        # Other tool is untouched.
        out = await cap.before_tool_execute(
            _ctx(), call=ToolCallPart(tool_name="read_file", args={}), tool_def=other_def, args={}
        )
        assert out == {}

        # Side question context is untouched.
        out = await cap.before_tool_execute(
            _ctx(side=True), call=_call(args), tool_def=delegate_def, args=args
        )
        assert "model" not in out

        # Inside a running worker is untouched.
        monkeypatch.setattr("pcode.worker_channel.current_worker", lambda: object())
        out = await cap.before_tool_execute(
            _ctx(), call=_call(args), tool_def=delegate_def, args=args
        )
        assert "model" not in out

    asyncio.run(run())


def test_team_worker_wins_over_manager_worker_model_in_either_order(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    from pcode.extensions import manager as manager_ext

    # Wire up a minimal fake extension host like tests/test_manager_mode.py.
    hooks_before_tool = []

    class FakeHooks:
        @property
        def on(self):
            return self

        def before_tool_execute(self, fn):
            hooks_before_tool.append(fn)
            return fn

        def before_model_request(self, fn):
            return fn

    commands = {}
    api = SimpleNamespace(
        id="manager",
        is_worker=False,
        workspace=tmp_path,
        hooks=FakeHooks(),
        ui=SimpleNamespace(notify=lambda *a, **k: None),
        register_command=lambda name, desc, fn, **k: commands.setdefault(name, fn),
        add_capability=lambda cap: None,
    )
    monkeypatch.setattr(
        "pcode.preferences.load_preferences",
        lambda *a, **k: {"manager_worker_model": "openai:gpt-5-mini", "worktree": "off"},
    )
    manager_ext.setup(api)
    commands["/manager"]("on")
    manager_guard = hooks_before_tool[-1]

    team_cap = TeamCapability(Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4"))
    tool_def = SimpleNamespace(name="delegate_task")
    raw_args = {"task": "build it"}
    call = _call(raw_args)

    async def run():
        # Order 1: manager runs first, team runs second -> team wins.
        a = await manager_guard(_ctx(), call=call, tool_def=tool_def, args=dict(raw_args))
        assert a["model"] == "openai:gpt-5-mini"
        b = await team_cap.before_tool_execute(_ctx(), call=call, tool_def=tool_def, args=a)
        assert b["model"] == "openai:gpt-5.4"

        # Order 2: team runs first, manager runs second -> team still wins.
        c = await team_cap.before_tool_execute(
            _ctx(), call=call, tool_def=tool_def, args=dict(raw_args)
        )
        assert c["model"] == "openai:gpt-5.4"
        d = await manager_guard(_ctx(), call=call, tool_def=tool_def, args=c)
        assert d["model"] == "openai:gpt-5.4"

        # Clean up global manager state in this workspace.
        commands["/manager"]("off")

    asyncio.run(run())


def test_team_capability_reminder_once_per_turn_and_absent_without_team():
    team = Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    cap = TeamCapability(team)

    def make_req(parts):
        return SimpleNamespace(messages=[ModelRequest(parts=parts)])

    async def run():
        # First request of run-1 gets one <model-team> part.
        req1 = make_req([UserPromptPart("fix the bug")])
        await cap.before_model_request(_ctx("run-1", messages=req1.messages), req1)
        reminders = [
            p
            for p in req1.messages[0].parts
            if str(getattr(p, "content", "")).startswith(REMINDER_TAG)
        ]
        assert len(reminders) == 1
        assert "team:duo" in str(reminders[0].content)
        assert "openai:gpt-5.4" in str(reminders[0].content)

        # Second request in the same run (e.g. after tool call) does NOT add another.
        req1_follow = make_req([UserPromptPart("fix the bug")])
        await cap.before_model_request(_ctx("run-1", messages=req1_follow.messages), req1_follow)
        assert len(req1_follow.messages[0].parts) == 1

        # A tool-return request on a new run_id does NOT get a reminder.
        req_tool = make_req(
            [UserPromptPart("x"), ToolReturnPart(tool_name="read", content="ok", tool_call_id="1")]
        )
        await cap.before_model_request(_ctx("run-2", messages=req_tool.messages), req_tool)
        assert len(req_tool.messages[0].parts) == 2

        # A new user turn (run-3) gets its own reminder.
        req3 = make_req([UserPromptPart("next task")])
        await cap.before_model_request(_ctx("run-3", messages=req3.messages), req3)
        assert len(req3.messages[0].parts) == 2

        # Side context never gets a reminder.
        req_side = make_req([UserPromptPart("aside question")])
        await cap.before_model_request(
            _ctx("run-4", side=True, messages=req_side.messages), req_side
        )
        assert len(req_side.messages[0].parts) == 1

    asyncio.run(run())

    # End-to-end through AgentRuntime.stream: reminder persists once per turn, absent without team.
    from pydantic_ai.models.function import FunctionModel

    seen_requests = []

    async def respond(messages, info):
        seen_requests.append(list(messages))
        yield "ok"

    async def stream_check():
        from pcode.teams import _current_team

        runtime = AgentRuntime(Agent(FunctionModel(stream_function=respond)))
        caps = runtime._team_capabilities()
        assert len(caps) == 1 and isinstance(caps[0], TeamCapability)
        assert _current_team(caps[0].team) is None
        _ = [event async for event in runtime.stream("plain turn")]
        assert not any(
            str(getattr(part, "content", "")).startswith(REMINDER_TAG)
            for msg in seen_requests[-1]
            for part in getattr(msg, "parts", ())
        )
        # Live getter picks up mid-turn activation and deactivation immediately.
        runtime.team = team
        assert _current_team(caps[0].team) == team
        assert caps[0].get_instructions() is None
        assert caps[0].get_toolset() is None
        _ = [event async for event in runtime.stream("team turn")]
        reminders = [
            part
            for msg in seen_requests[-1]
            for part in getattr(msg, "parts", ())
            if str(getattr(part, "content", "")).startswith(REMINDER_TAG)
        ]
        assert len(reminders) == 1
        assert "team:duo" in str(reminders[0].content)
        # Mid-turn deactivation stops worker injection on the existing capability instance.
        runtime.team = None
        assert _current_team(caps[0].team) is None
        tool_def = SimpleNamespace(name="delegate_task")
        call = SimpleNamespace(args_as_dict=lambda: {"task": "do it"})
        assert await caps[0].before_tool_execute(
            _ctx("run-after-off"), call=call, tool_def=tool_def, args={"task": "do it"}
        ) == {"task": "do it"}
        runtime.close()

    asyncio.run(stream_check())


# --- UI surfacing: model_ui, footer, RemoteController ---


def test_model_ui_team_row_and_custom_pattern(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")

    items = model_items(["team:duo", "chain:work", "openai:gpt-5"], current="team:duo")
    team_row = items[0]
    assert team_row.id == "team:duo"
    assert team_row.label == "Team · duo"
    assert team_row.detail == "anthropic:claude-opus-4-6 → openai:gpt-5.4"
    assert team_row.marker == "current"

    # Typed `team:custom` matches custom_pattern().
    found = [i.id for i in visible(items, "team:custom", custom=custom_pattern())]
    assert found == ["team:custom"]
    # Filtering by worker model finds the team row.
    by_worker = [i.id for i in visible(items, "gpt-5.4", custom=custom_pattern())]
    assert by_worker == ["team:duo"]


def test_tui_footer_and_remote_controller_surface_team(tmp_path, monkeypatch):
    from pcode.remote import COMPLETERS, RemoteController

    app, _ = _make_app(tmp_path, monkeypatch, model="anthropic:claude-opus-4-6")
    app.controller.team = Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    monkeypatch.setattr(
        "pcode.app.get_app",
        lambda: SimpleNamespace(
            output=SimpleNamespace(get_size=lambda: SimpleNamespace(columns=200))
        ),
    )

    status_text = "".join(text for _, text in app.toolbar())
    assert "anthropic:claude-opus-4-6 → gpt-5.4" in status_text

    # RemoteController forwards team_completions and restores team from session_state.
    assert "team_completions" in COMPLETERS
    remote = RemoteController(Mock(), app.activity)
    remote.apply_state(app.controller.session_state())
    assert remote.team == Team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")


def test_review_fixes_layer_precedence_conductor_validation_and_empty_use(tmp_path, monkeypatch):
    import json

    from pcode.preferences import (
        SETTINGS,
        default_startup_model,
        load_preferences,
        save_preferences,
        set_project_root,
    )

    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setattr("pcode.trust.is_folder_trusted", lambda _root: True)

    # 1. Trusted project `model` override drops inherited user `team`.
    save_preferences(model="anthropic:claude-opus-4-6", team="duo")
    project = tmp_path / "repo"
    (project / ".pcode").mkdir(parents=True)
    (project / ".pcode" / "preferences.json").write_text(
        json.dumps({"model": "openai:gpt-5.4"}), encoding="utf-8"
    )
    set_project_root(project)
    try:
        merged = load_preferences(workspace=project)
        assert merged.get("model") == "openai:gpt-5.4"
        assert "team" not in merged
        assert default_startup_model(merged) == "openai:gpt-5.4"
    finally:
        set_project_root(None)

    # 2. Preference validation: `conductor_model` refuses `team:`, and `team` validates names.
    with pytest.raises(ValueError, match="team"):
        SETTINGS["conductor_model"].validate("conductor_model", "team:duo")
    with pytest.raises(ValueError, match="without the 'team:' prefix"):
        SETTINGS["team"].validate("team", "team:duo")
    with pytest.raises(ValueError):
        SETTINGS["team"].validate("team", "bad/name")
    SETTINGS["team"].validate("team", "duo")

    # 3. Conductor refuses `team:` in activation, startup, and /model completions.
    save_team("duo", "anthropic:claude-opus-4-6", "openai:gpt-5.4")
    app, _ = _make_app(tmp_path, monkeypatch, model="openai:gpt-5")
    app.controller.conductor_mode = True
    assert all(
        not c.text.startswith(TEAM_PREFIX) for c in app.controller.model_command_completions("")
    )
    with pytest.raises(ValueError, match="Conductor uses a single model"):
        asyncio.run(app.controller.activate_model("team:duo"))
    app.controller.model = "team:duo"
    with pytest.raises(ValueError, match="Conductor uses a single model"):
        app.controller._adopt_startup_team()

    # 4. `/team use team:` rejects empty team name before reaching create_agent.
    app_normal, _ = _make_app(tmp_path, monkeypatch, model="openai:gpt-5")
    with pytest.raises(ValueError):
        asyncio.run(app_normal.controller.manage_teams("use team:"))
