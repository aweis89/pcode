"""Focused tests for sub-agent runtime policy (`pcode.agent_policy`)."""

from __future__ import annotations

import asyncio
import json
import logging
import os
import subprocess
import sys
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent, ModelRetry
from pydantic_ai.messages import ModelRequest, ToolCallPart, ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode import agent_policy
from pcode.agent_policy import (
    DEFAULT_MAX_CONCURRENT,
    DEFAULT_MODEL,
    DEFAULT_TOKEN_BUDGET,
    DEFAULT_USAGE,
    REMINDER_TAG,
    DynamicWorkerSlots,
    check_model_allowed,
    effective_worker_model,
    format_policy_status,
    global_policy_path,
    load_policy,
    resolve_model_spec,
    session_policy_path,
    set_global,
    set_session,
)
from pcode.fallback_chains import FailoverCandidate, FailoverModel
from pcode.implementation_routing import clear_caches as clear_routing_caches
from pcode.implementation_routing import routing_path
from pcode.live import AgentRuntime
from pcode.preferences import save_preferences
from pcode.sessions import SavedSession
from pcode.teams import REMINDER_TAG as TEAM_REMINDER_TAG
from pcode.teams import NestedPolicyGuard, Team, TeamCapability
from pcode.worker_channel import WorkerHub

FIRST = "antigravity:gemini-4-carbon"
SECOND = "claude:claude-sonnet-5"
TEAM = Team("duo", "openai-codex:gpt-6.3-astra", "openai:gpt-5")


@pytest.fixture(autouse=True)
def isolated_policy_env(tmp_path, monkeypatch):
    agent_policy.clear_caches()
    clear_routing_caches()
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setenv("PCODE_PROFILE_ID", "aabb")
    monkeypatch.setattr("pcode.implementation_routing.time.time", lambda: 10000.0)
    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda name, session=None: SimpleNamespace(name=name, model=name, settings=None),
    )
    yield
    agent_policy.clear_caches()
    clear_routing_caches()


def _ctx(
    run_id: str = "run-1",
    *,
    model=TEAM.lead,
    side: bool = False,
    messages=None,
    capabilities=None,
):
    from pcode.aside_guard import AsideGuard

    caps = dict(capabilities or {})
    if side:
        caps["aside"] = AsideGuard()
    return SimpleNamespace(
        run_id=run_id,
        model=model,
        messages=messages or [],
        capabilities=caps,
    )


def _call(args: dict, tool_name: str = "delegate_task", call_id: str = "c1"):
    return ToolCallPart(tool_name=tool_name, args=args, tool_call_id=call_id)


def _write_routing(payload: dict) -> None:
    path = routing_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


# --- Storage, inheritance, validation, malformed files ---


def test_defaults_and_global_session_inheritance(tmp_path):
    session_dir = tmp_path / "session-1"
    session_dir.mkdir()

    # Unset defaults.
    pol = load_policy(session_dir)
    assert pol.usage == DEFAULT_USAGE == "auto"
    assert pol.model == DEFAULT_MODEL == "auto"
    assert pol.max_concurrent == DEFAULT_MAX_CONCURRENT == 3
    assert pol.token_budget == DEFAULT_TOKEN_BUDGET == 0
    assert pol.allowed_models == ()
    assert not pol.has_explicit_settings
    assert not pol.is_restricted

    # Global overrides apply when session has no file.
    set_global("usage", "prefer")
    set_global("model", "openai:gpt-5-mini")
    set_global("max_concurrent", 5)
    set_global("token_budget", "250k")
    set_global("allowed_models", ["openai:gpt-5-mini", "anthropic:claude-haiku-4-5"])
    assert global_policy_path().exists()

    pol = load_policy(session_dir)
    assert pol.usage == "prefer"
    assert pol.model == "openai:gpt-5-mini"
    assert pol.max_concurrent == 5
    assert pol.token_budget == 250_000
    assert pol.allowed_models == ("openai:gpt-5-mini", "anthropic:claude-haiku-4-5")
    assert pol.sources == {
        "usage": "global",
        "model": "global",
        "max_concurrent": "global",
        "token_budget": "global",
        "allowed_models": "global",
    }
    assert pol.has_explicit_settings

    # Session overrides only specified keys; omitted keys inherit global.
    pol = set_session(session_dir, "usage", "off")
    assert session_policy_path(session_dir).exists()
    assert pol.usage == "off"
    assert pol.sources["usage"] == "session"
    assert pol.model == "openai:gpt-5-mini"
    assert pol.sources["model"] == "global"

    pol = set_session(session_dir, "model", "same")
    assert pol.model == "same"
    assert pol.sources["model"] == "session"

    # Clearing with None reverts to global; clearing last key removes the session file.
    pol = set_session(session_dir, "usage", None)
    assert pol.usage == "prefer"
    assert pol.sources["usage"] == "global"
    assert session_policy_path(session_dir).exists()

    pol = set_session(session_dir, "model", None)
    assert pol.model == "openai:gpt-5-mini"
    assert pol.sources["model"] == "global"
    assert not session_policy_path(session_dir).exists()


def test_legacy_worker_concurrency_preserved_when_unset(tmp_path):
    save_preferences(worker_concurrency="1")
    pol = load_policy()
    assert pol.max_concurrent == 1
    assert pol.sources["max_concurrent"] == "legacy"
    assert not pol.has_explicit_settings

    save_preferences(worker_concurrency="0")
    pol = load_policy()
    assert pol.max_concurrent == 0
    assert pol.sources["max_concurrent"] == "legacy"

    # Explicit agents.json overrides legacy preference.
    set_global("max_concurrent", 4)
    pol = load_policy()
    assert pol.max_concurrent == 4
    assert pol.sources["max_concurrent"] == "global"


def test_validation_rejects_bad_values(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()

    with pytest.raises(ValueError, match="Unknown sub-agent policy key"):
        set_session(session_dir, "unknown_key", "x")
    with pytest.raises(ValueError, match="Invalid usage"):
        set_session(session_dir, "usage", "always")
    with pytest.raises(ValueError, match="lead-plus-worker team"):
        set_session(session_dir, "model", "team:duo")
    with pytest.raises(ValueError, match="PROVIDER:MODEL"):
        set_session(session_dir, "model", "gpt-5-mini")
    with pytest.raises(ValueError, match="0 or greater"):
        set_session(session_dir, "max_concurrent", -1)
    with pytest.raises(ValueError, match="non-negative"):
        set_session(session_dir, "max_concurrent", True)
    with pytest.raises(ValueError, match="non-negative"):
        set_session(session_dir, "token_budget", "abc")
    with pytest.raises(ValueError, match="lead-plus-worker team"):
        set_session(session_dir, "allowed_models", ["team:duo"])

    # Valid spec variants succeed.
    set_session(session_dir, "model", "chain:fast")
    set_session(session_dir, "model", "openai@work:gpt-5-mini")
    set_session(session_dir, "allowed_models", "openai:gpt-5-mini, anthropic:claude-haiku-4-5")
    pol = load_policy(session_dir)
    assert pol.model == "openai@work:gpt-5-mini"
    assert pol.allowed_models == ("openai:gpt-5-mini", "anthropic:claude-haiku-4-5")


def test_malformed_json_and_unsupported_version_warn_once_per_mtime(caplog):
    path = global_policy_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"version": 99, "usage": "off"}), encoding="utf-8")

    with caplog.at_level(logging.WARNING, logger="pcode.agent_policy"):
        pol1 = load_policy()
        pol2 = load_policy()
        assert pol1.usage == "auto" and pol2.usage == "auto"
        assert len([r for r in caplog.records if r.levelno == logging.WARNING]) == 1

        stat = path.stat()
        os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns + 1_000_000))
        load_policy()
        assert len([r for r in caplog.records if r.levelno == logging.WARNING]) == 2

    path.write_text("{broken", encoding="utf-8")
    assert load_policy().usage == "auto"


def test_malformed_model_and_allowed_models_fail_closed(tmp_path):
    path = global_policy_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps({"version": 1, "model": "not-a-valid-spec"}),
        encoding="utf-8",
    )
    pol = load_policy()
    assert pol.invalid_model == "not-a-valid-spec"

    cap = TeamCapability(TEAM)
    tool_def = SimpleNamespace(name="delegate_task")
    with pytest.raises(ModelRetry, match="invalid"):
        asyncio.run(
            cap.before_tool_execute(
                _ctx(), call=_call({"task": "work"}), tool_def=tool_def, args={"task": "work"}
            )
        )

    # Malformed allowed_models (non-list or invalid entry) fails closed on every delegation.
    for bad_allowed in ("openai:gpt-5-mini", ["bad-bare-model"], [123]):
        path.write_text(
            json.dumps({"version": 1, "allowed_models": bad_allowed}),
            encoding="utf-8",
        )
        pol = load_policy()
        assert pol.invalid_allowed_models is True
        assert pol.is_restricted is True
        with pytest.raises(ModelRetry, match="malformed"):
            asyncio.run(
                cap.before_tool_execute(
                    _ctx(),
                    call=_call({"task": "work", "model": "openai:gpt-5-mini"}),
                    tool_def=tool_def,
                    args={"task": "work", "model": "openai:gpt-5-mini"},
                )
            )


# --- Model enforcement, overrides, restrictions, fail-closed ---


def test_policy_model_precedence_over_routing_team_and_manager(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    _write_routing({"version": 1, "mode": "manual", "models": [FIRST, SECOND]})
    tool_def = SimpleNamespace(name="delegate_task")
    cap = TeamCapability(TEAM, session_dir=session_dir)

    async def call_delegate(args: dict, raw_args: dict | None = None):
        return await cap.before_tool_execute(
            _ctx(),
            call=_call(args if raw_args is None else raw_args),
            tool_def=tool_def,
            args=dict(args),
        )

    # Default model=auto: routing wins over team.
    out = asyncio.run(call_delegate({"task": "a"}))
    assert out["model"] == FIRST

    # Explicit policy model beats routing, team, and hook-injected manager_worker_model.
    set_session(session_dir, "model", "anthropic:claude-haiku-4-5")
    out = asyncio.run(
        call_delegate({"task": "a", "model": "openai:gpt-5-mini"}, raw_args={"task": "a"})
    )
    assert out["model"] == "anthropic:claude-haiku-4-5"
    assert cap.sources["c1"][1] == "Sub-agent policy (session)"

    # Explicit policy model=same clears hook-injected manager_worker_model and skips routing/team.
    set_session(session_dir, "model", "same")
    out = asyncio.run(
        call_delegate({"task": "a", "model": "openai:gpt-5-mini"}, raw_args={"task": "a"})
    )
    assert "model" not in out
    assert cap.sources["c1"][1] == "Session model (policy: same)"

    # Explicit model=auto with routing off falls back to `same` (NOT team or manager).
    _write_routing({"version": 1, "mode": "off", "models": [FIRST]})
    set_session(session_dir, "model", "auto")
    out = asyncio.run(
        call_delegate({"task": "a", "model": "openai:gpt-5-mini"}, raw_args={"task": "a"})
    )
    assert "model" not in out
    assert cap.sources["c1"][1] == "Session model (policy: auto)"

    # Clearing `model` (unset) restores legacy fallback: team, then hook-injected manager model.
    set_session(session_dir, "model", None)
    out = asyncio.run(call_delegate({"task": "a"}))
    assert out["model"] == TEAM.worker
    assert cap.sources["c1"][1] == f"Model team: {TEAM.name}"

    plain_cap = TeamCapability(None, session_dir=session_dir)
    out = asyncio.run(
        plain_cap.before_tool_execute(
            _ctx(model="anthropic:claude-opus-4-6"),
            call=_call({"task": "a"}),
            tool_def=tool_def,
            args={"task": "a", "model": "openai:gpt-5-mini"},
        )
    )
    assert out["model"] == "openai:gpt-5-mini"

    # Without team/manager and without routing, unset auto uses the session's own model.
    out = asyncio.run(
        plain_cap.before_tool_execute(
            _ctx(model="anthropic:claude-opus-4-6"),
            call=_call({"task": "a"}),
            tool_def=tool_def,
            args={"task": "a"},
        )
    )
    assert "model" not in out


def test_allowed_models_covers_defaults_explicit_overrides_and_fails_closed_on_unresolved():
    set_global("allowed_models", ["openai:gpt-5.6-luna", "anthropic:claude-haiku-4-5"])
    tool_def = SimpleNamespace(name="delegate_task")
    cap = TeamCapability(None)

    async def run_delegate(args: dict, *, model="openai:gpt-6-astra", caps=None):
        return await cap.before_tool_execute(
            _ctx(model=model, capabilities=caps),
            call=_call(args),
            tool_def=tool_def,
            args=dict(args),
        )

    # Explicit allowed override passes.
    out = asyncio.run(run_delegate({"task": "x", "model": "openai:gpt-5.6-luna"}))
    assert out["model"] == "openai:gpt-5.6-luna"

    # Explicit disallowed override is refused.
    with pytest.raises(ModelRetry, match="not in allowed_models"):
        asyncio.run(run_delegate({"task": "x", "model": "openai:gpt-6-astra"}))

    # Exact spec check: profile-qualified variant does not match plain spec.
    with pytest.raises(ModelRetry, match="not in allowed_models"):
        asyncio.run(run_delegate({"task": "x", "model": "openai@work:gpt-5.6-luna"}))

    # Bare name qualifies against session provider and rewrites to exact spec when allowed.
    out = asyncio.run(
        run_delegate({"task": "x", "model": "gpt-5.6-luna"}, model="openai:gpt-6-astra")
    )
    assert out["model"] == "openai:gpt-5.6-luna"

    # Bare name that does not resolve under the session provider fails closed.
    with pytest.raises(ModelRetry, match="Could not resolve"):
        asyncio.run(
            run_delegate({"task": "x", "model": "gpt-5.6-luna"}, model="anthropic:claude-opus-4-6")
        )

    # Implicit session model (same) is checked: allowed session passes, disallowed refuses.
    out = asyncio.run(run_delegate({"task": "x"}, model="openai:gpt-5.6-luna"))
    assert "model" not in out
    with pytest.raises(ModelRetry, match="not in allowed_models"):
        asyncio.run(run_delegate({"task": "x"}, model="openai:gpt-6-astra"))

    # Unresolved session models (None, FunctionModel, bare object) fail closed!
    for unresolved in (None, FunctionModel(lambda m, i: None), SimpleNamespace(model_name="gpt-5")):
        with pytest.raises(ModelRetry, match="Could not resolve"):
            asyncio.run(run_delegate({"task": "x"}, model=unresolved))

    # FailoverModel fails closed unless its chain spec or EVERY candidate is in allowed_models.
    dummy_m1 = FunctionModel(lambda m, i: None)
    dummy_m2 = FunctionModel(lambda m, i: None)
    mixed_failover = FailoverModel(
        "chain:mixed",
        [FailoverCandidate("openai:gpt-5.6-luna"), FailoverCandidate("openai:gpt-6-astra")],
        [dummy_m1, dummy_m2],
    )
    with pytest.raises(ModelRetry, match="not permitted by allowed_models"):
        asyncio.run(run_delegate({"task": "x"}, model=mixed_failover))

    all_allowed_failover = FailoverModel(
        "chain:safe",
        [
            FailoverCandidate("openai:gpt-5.6-luna"),
            FailoverCandidate("anthropic:claude-haiku-4-5"),
        ],
        [dummy_m1, dummy_m2],
    )
    out = asyncio.run(run_delegate({"task": "x"}, model=all_allowed_failover))
    assert "model" not in out

    # Specialized sub-agent explicit override and configured default model are both restricted.
    fake_subagents = SimpleNamespace(
        _by_name={
            "researcher": SimpleNamespace(
                models=(),
                agent=SimpleNamespace(name="researcher", model="openai:gpt-6-astra"),
            ),
            "safe_researcher": SimpleNamespace(
                models=("anthropic:claude-haiku-4-5",),
                agent=SimpleNamespace(name="safe_researcher", model=None),
            ),
        }
    )
    with pytest.raises(ModelRetry, match="not in allowed_models"):
        asyncio.run(
            run_delegate(
                {"task": "explore", "agent_name": "researcher"},
                model="openai:gpt-5.6-luna",
                caps={"sub": fake_subagents},
            )
        )
    with pytest.raises(ModelRetry, match="not in allowed_models"):
        asyncio.run(
            run_delegate(
                {"task": "explore", "agent_name": "safe_researcher", "model": "openai:gpt-6-astra"},
                model="openai:gpt-5.6-luna",
                caps={"sub": fake_subagents},
            )
        )
    out = asyncio.run(
        run_delegate(
            {"task": "explore", "agent_name": "safe_researcher"},
            model="openai:gpt-6-astra",
            caps={"sub": fake_subagents},
        )
    )
    assert out["agent_name"] == "safe_researcher"

    # Routing skips workers outside allowed_models instead of injecting a disallowed model.
    _write_routing({"version": 1, "mode": "manual", "models": [FIRST, SECOND]})
    out = asyncio.run(run_delegate({"task": "x"}, model="openai:gpt-5.6-luna"))
    assert "model" not in out


def test_resolve_model_spec_and_check_model_allowed_unit():
    assert resolve_model_spec("openai:gpt-5.6-luna") == "openai:gpt-5.6-luna"
    assert resolve_model_spec("gpt-5.6-luna", session="openai:gpt-6-astra") == "openai:gpt-5.6-luna"
    assert resolve_model_spec("gpt-5.6-luna", session=None) is None
    assert resolve_model_spec("team:duo") is None
    assert resolve_model_spec(SimpleNamespace(system="openai", model_name="gpt-5.6-luna")) == (
        "openai:gpt-5.6-luna"
    )
    assert resolve_model_spec(SimpleNamespace(system="unknown", model_name="x")) is None

    set_global("allowed_models", ["openai:gpt-5.6-luna"])
    pol = load_policy()
    ok, spec, err = check_model_allowed(pol, "openai:gpt-5.6-luna")
    assert ok and spec == "openai:gpt-5.6-luna" and err == ""
    ok, spec, err = check_model_allowed(pol, None)
    assert not ok and spec is None and "Could not resolve" in err


# --- usage=off, adaptive lead instructions, prompt-cache stability ---


def test_usage_off_prevents_delegation_and_reminds_lead(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    set_session(session_dir, "usage", "off")
    _write_routing({"version": 1, "mode": "manual", "models": [FIRST]})

    cap = TeamCapability(TEAM, session_dir=session_dir)
    delegate_def = SimpleNamespace(name="delegate_task")
    read_def = SimpleNamespace(name="read_file")

    # Refuses built-in worker, explicit model, specialized agent, and continue_worker.
    for args in (
        {"task": "a"},
        {"task": "a", "model": "openai:gpt-5-mini"},
        {"task": "a", "agent_name": "researcher"},
        {"task": "a", "continue_worker": "w1"},
    ):
        with pytest.raises(ModelRetry, match="disabled.*usage=off"):
            asyncio.run(
                cap.before_tool_execute(_ctx(), call=_call(args), tool_def=delegate_def, args=args)
            )

    # Non-delegation tools are untouched.
    assert asyncio.run(
        cap.before_tool_execute(
            _ctx(),
            call=_call({"path": "a.py"}, tool_name="read_file"),
            tool_def=read_def,
            args={"path": "a.py"},
        )
    ) == {"path": "a.py"}

    # Lead reminder tells the model delegation is off (and suppresses <model-team>).
    req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("fix bug")])])
    asyncio.run(cap.before_model_request(_ctx("run-off", messages=req.messages), req))
    assert len(req.messages[0].parts) == 2
    note = str(req.messages[0].parts[-1].content)
    assert note.startswith(REMINDER_TAG)
    assert "do not call `delegate_task` or `run_workflow`" in note.lower()
    assert TEAM_REMINDER_TAG not in note


def test_default_no_settings_auto_guides_delegation_without_fixed_model():
    cap = TeamCapability(None)
    assert cap.get_instructions() is None
    assert cap.get_toolset() is None

    req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("fix parser")])])
    asyncio.run(cap.before_model_request(_ctx("run-default", messages=req.messages), req))
    assert len(req.messages[0].parts) == 2
    note = str(req.messages[0].parts[-1].content)
    assert note.startswith(REMINDER_TAG)
    assert "sub-agent policy: auto." in note.lower()
    assert "proportional" in note.lower()
    assert "run_in_background=True" in note
    assert "include_reports" in note
    assert "verify" in note.lower()
    assert "Default worker model" not in note
    assert "Implementation routing" not in note
    assert TEAM.lead not in note

    # Cache stability: retry and tool-return requests do not duplicate the reminder; side skips it.
    asyncio.run(cap.before_model_request(_ctx("run-retry", messages=req.messages), req))
    assert len(req.messages[0].parts) == 2
    req_side = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("aside")])])
    asyncio.run(
        cap.before_model_request(_ctx("run-side", side=True, messages=req_side.messages), req_side)
    )
    assert len(req_side.messages[0].parts) == 1


def test_explicit_auto_and_team_same_align_prompt_call_and_status(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    tool_def = SimpleNamespace(name="delegate_task")

    # 1. team + same: status, actual call, and prompt all point to session model (not team.worker).
    set_session(session_dir, "model", "same")
    eff = effective_worker_model(
        TEAM.lead, directory=session_dir, team=TEAM, manager_worker_model="openai:gpt-5-mini"
    )
    assert eff.model == TEAM.lead and eff.source == "policy_same"
    cap = TeamCapability(TEAM, session_dir=session_dir)
    out = asyncio.run(
        cap.before_tool_execute(
            _ctx(model=TEAM.lead),
            call=_call({"task": "x"}),
            tool_def=tool_def,
            args={"task": "x", "model": "openai:gpt-5-mini"},
        )
    )
    assert "model" not in out
    req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement")])])
    asyncio.run(
        cap.before_model_request(_ctx("r-same", model=TEAM.lead, messages=req.messages), req)
    )
    note = str(req.messages[0].parts[-1].content)
    assert note.startswith(TEAM_REMINDER_TAG)
    assert TEAM.lead in note and "`same`" in note and TEAM.worker not in note

    # 2. team + explicit auto without usable route: falls back to same (not team or manager).
    set_session(session_dir, "model", "auto")
    eff_auto = effective_worker_model(
        TEAM.lead, directory=session_dir, team=TEAM, manager_worker_model="openai:gpt-5-mini"
    )
    assert eff_auto.model == TEAM.lead and eff_auto.source == "policy_auto_same"
    out_auto = asyncio.run(
        cap.before_tool_execute(
            _ctx(model=TEAM.lead),
            call=_call({"task": "x"}),
            tool_def=tool_def,
            args={"task": "x", "model": "openai:gpt-5-mini"},
        )
    )
    assert "model" not in out_auto
    req2 = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement")])])
    asyncio.run(
        cap.before_model_request(_ctx("r-auto", model=TEAM.lead, messages=req2.messages), req2)
    )
    note2 = str(req2.messages[0].parts[-1].content)
    assert note2.startswith(TEAM_REMINDER_TAG)
    assert TEAM.lead in note2 and "no active route" in note2 and TEAM.worker not in note2

    # 3. Unset model preserves legacy team/manager fallback in status, call, and prompt.
    set_session(session_dir, "model", None)
    eff_legacy_team = effective_worker_model(
        TEAM.lead, directory=session_dir, team=TEAM, manager_worker_model="openai:gpt-5-mini"
    )
    assert eff_legacy_team.model == TEAM.worker and eff_legacy_team.source == "team"
    eff_legacy_mgr = effective_worker_model(
        TEAM.lead, directory=session_dir, team=None, manager_worker_model="openai:gpt-5-mini"
    )
    assert eff_legacy_mgr.model == "openai:gpt-5-mini" and eff_legacy_mgr.source == "manager"
    req3 = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement")])])
    asyncio.run(
        cap.before_model_request(_ctx("r-legacy", model=TEAM.lead, messages=req3.messages), req3)
    )
    note3 = str(req3.messages[0].parts[-1].content)
    assert note3.startswith(TEAM_REMINDER_TAG) and TEAM.worker in note3


def test_run_workflow_blocked_when_off_budget_spent_or_allowlist_unverified(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    cap = TeamCapability(None, session_dir=session_dir)
    wf_def = SimpleNamespace(name="run_workflow")
    wf_args = {"code": "await worker(task='hi')"}
    wf_call = _call(wf_args, tool_name="run_workflow")

    # usage=off blocks run_workflow.
    set_session(session_dir, "usage", "off")
    with pytest.raises(ModelRetry, match="usage=off.*run_workflow"):
        asyncio.run(cap.before_tool_execute(_ctx(), call=wf_call, tool_def=wf_def, args=wf_args))

    # token_budget spent blocks run_workflow.
    set_session(session_dir, "usage", "auto")
    set_session(session_dir, "token_budget", 1000)
    hub = WorkerHub()
    hub.claim("w1", {"agent_name": "worker", "task": "earlier"}).tokens = 1000
    with pytest.raises(ModelRetry, match="token budget"):
        asyncio.run(
            cap.before_tool_execute(
                _ctx(capabilities={"sub": SimpleNamespace(hub=hub)}),
                call=wf_call,
                tool_def=wf_def,
                args=wf_args,
            )
        )
    set_session(session_dir, "token_budget", 0)

    # allowed_models fails closed when workflow capability is absent or model is unverified.
    set_session(session_dir, "allowed_models", ["openai:gpt-5.6-luna"])
    with pytest.raises(ModelRetry, match="run_workflow is blocked"):
        asyncio.run(
            cap.before_tool_execute(
                _ctx(model="openai:gpt-5.6-luna"), call=wf_call, tool_def=wf_def, args=wf_args
            )
        )

    inherit_wf = SimpleNamespace(tool_name="run_workflow", inherit_model=True)
    with pytest.raises(ModelRetry, match="run_workflow is blocked"):
        asyncio.run(
            cap.before_tool_execute(
                _ctx(model="openai:gpt-6-astra", capabilities={"wf": inherit_wf}),
                call=wf_call,
                tool_def=wf_def,
                args=wf_args,
            )
        )
    with pytest.raises(ModelRetry, match="run_workflow is blocked"):
        asyncio.run(
            cap.before_tool_execute(
                _ctx(model=FunctionModel(lambda m, i: None), capabilities={"wf": inherit_wf}),
                call=wf_call,
                tool_def=wf_def,
                args=wf_args,
            )
        )
    # Allowed session model with verified inherit_model=True workflow passes.
    assert (
        asyncio.run(
            cap.before_tool_execute(
                _ctx(model="openai:gpt-5.6-luna", capabilities={"wf": inherit_wf}),
                call=wf_call,
                tool_def=wf_def,
                args=wf_args,
            )
        )
        == wf_args
    )

    # Non-inheriting workflow checks every registered agent model.
    fixed_bad = SimpleNamespace(
        tool_name="run_workflow",
        inherit_model=False,
        _catalog=[SimpleNamespace(agent=SimpleNamespace(model="openai:gpt-6-astra"))],
    )
    with pytest.raises(ModelRetry, match="run_workflow is blocked"):
        asyncio.run(
            cap.before_tool_execute(
                _ctx(model="openai:gpt-5.6-luna", capabilities={"wf": fixed_bad}),
                call=wf_call,
                tool_def=wf_def,
                args=wf_args,
            )
        )
    fixed_ok = SimpleNamespace(
        tool_name="run_workflow",
        inherit_model=False,
        _catalog=[SimpleNamespace(agent=SimpleNamespace(model="openai:gpt-5.6-luna"))],
    )
    assert (
        asyncio.run(
            cap.before_tool_execute(
                _ctx(model="openai:gpt-6-astra", capabilities={"wf": fixed_ok}),
                call=wf_call,
                tool_def=wf_def,
                args=wf_args,
            )
        )
        == wf_args
    )


def test_adaptive_lead_instructions_auto_and_prefer(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()

    # Auto (explicitly configured) -> proportional delegation guidance + parallel/handoff + verify.
    set_session(session_dir, "usage", "auto")
    set_session(session_dir, "model", "openai:gpt-5-mini")
    cap_auto = TeamCapability(None, session_dir=session_dir)
    assert cap_auto.get_instructions() is None
    assert cap_auto.get_toolset() is None

    req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("refactor module")])])
    asyncio.run(cap_auto.before_model_request(_ctx("run-auto", messages=req.messages), req))
    note = str(req.messages[0].parts[-1].content)
    assert note.startswith(REMINDER_TAG)
    assert "proportional" in note.lower()
    assert "run_in_background=True" in note
    assert "include_reports" in note
    assert "verify" in note.lower()
    assert "openai:gpt-5-mini" in note

    # Retry already carrying <sub-agents> does not duplicate.
    asyncio.run(cap_auto.before_model_request(_ctx("run-auto-retry", messages=req.messages), req))
    assert len(req.messages[0].parts) == 2

    # Prefer -> coordinate substantial work, parallel tasks, dependency handoffs, verify results.
    set_session(session_dir, "usage", "prefer")
    set_session(session_dir, "token_budget", 100_000)
    set_session(session_dir, "allowed_models", ["openai:gpt-5-mini"])
    cap_prefer = TeamCapability(None, session_dir=session_dir, token_spent=lambda: 25_000)
    req2 = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("build feature")])])
    asyncio.run(cap_prefer.before_model_request(_ctx("run-prefer", messages=req2.messages), req2))
    note2 = str(req2.messages[0].parts[-1].content)
    assert note2.startswith(REMINDER_TAG)
    assert "coordinate substantial work" in note2.lower()
    assert "run_in_background=True" in note2
    assert "include_reports" in note2
    assert "verify" in note2.lower()
    assert "25,000 / 100,000" in note2
    assert "openai:gpt-5-mini" in note2

    # Prefer with active team keeps <model-team> tag while carrying prefer coordination rules.
    cap_team_prefer = TeamCapability(TEAM, session_dir=session_dir)
    req3 = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("build feature")])])
    asyncio.run(
        cap_team_prefer.before_model_request(_ctx("run-team-prefer", messages=req3.messages), req3)
    )
    note3 = str(req3.messages[0].parts[-1].content)
    assert note3.startswith(TEAM_REMINDER_TAG)
    assert TEAM.spec in note3
    assert "coordinate substantial work" in note3.lower()
    assert "include_reports" in note3


# --- Concurrency enforcement ---


def test_dynamic_worker_slots_caps_unlimited_and_cancellation():
    limit = [2]
    slots = DynamicWorkerSlots(lambda: limit[0])

    async def run():
        active = peak = 0
        barrier = asyncio.Event()

        async def work():
            nonlocal active, peak
            async with slots:
                active += 1
                peak = max(peak, active)
                if active >= limit[0]:
                    barrier.set()
                await asyncio.wait_for(barrier.wait(), 5)
                await asyncio.sleep(0.02)
                active -= 1

        await asyncio.gather(*(work() for _ in range(5)))
        assert peak == 2 and active == 0 and slots.active == 0

        # Unlimited (0) runs all 5 concurrently.
        limit[0] = 0
        peak = 0
        barrier = asyncio.Event()

        async def work_unlimited():
            nonlocal active, peak
            async with slots:
                active += 1
                peak = max(peak, active)
                if active == 5:
                    barrier.set()
                await asyncio.wait_for(barrier.wait(), 5)
                active -= 1

        await asyncio.gather(*(work_unlimited() for _ in range(5)))
        assert peak == 5 and slots.active == 0

        # Cancellation while queued does not leak active count.
        limit[0] = 1
        entered = asyncio.Event()
        release = asyncio.Event()

        async def holder():
            async with slots:
                entered.set()
                await release.wait()

        t_hold = asyncio.create_task(holder())
        await entered.wait()
        assert slots.locked()

        t_wait = asyncio.create_task(slots.__aenter__())
        await asyncio.sleep(0.01)
        t_wait.cancel()
        with pytest.raises(asyncio.CancelledError):
            await t_wait
        release.set()
        await t_hold
        assert slots.active == 0 and not slots.locked()

    asyncio.run(run())


def test_runtime_enforces_max_concurrent_across_parallel_delegations(tmp_path):
    set_global("max_concurrent", 2)
    active = peak = completed = 0
    two_running = asyncio.Event()

    async def delegate_task(task: str = "") -> str:
        nonlocal active, peak, completed
        active += 1
        peak = max(peak, active)
        if active == 2:
            two_running.set()
        try:
            await asyncio.wait_for(two_running.wait(), 5)
            await asyncio.sleep(0.02)
            completed += 1
            return f"done:{task}"
        finally:
            active -= 1

    async def parent(messages, info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield "all done"
            return
        yield {
            i: DeltaToolCall(
                name="delegate_task",
                json_args=json.dumps({"task": f"t{i}"}),
                tool_call_id=f"d{i}",
            )
            for i in range(4)
        }

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=parent), tools=[delegate_task]))
    try:
        asyncio.run(_drain(runtime.stream("run 4 tasks")))
    finally:
        runtime.close()

    assert completed == 4
    assert peak == 2
    assert active == 0


def test_runtime_enforces_max_concurrent_with_real_workspace_subagents(tmp_path):
    from pcode.agent import create_coder

    set_global("max_concurrent", 2)
    active = peak = completed = 0
    two_running = asyncio.Event()

    async def scripted(messages, info):
        nonlocal active, peak, completed
        tool_names = {t.name for t in info.function_tools}
        if "task_worktree" in tool_names:
            if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
                yield "all workers done"
                return
            yield {
                i: DeltaToolCall(
                    name="delegate_task",
                    json_args=json.dumps({"agent_name": "worker", "task": f"job {i}"}),
                    tool_call_id=f"w{i}",
                )
                for i in range(4)
            }
        else:
            active += 1
            peak = max(peak, active)
            if active == 2:
                two_running.set()
            try:
                await asyncio.wait_for(two_running.wait(), 5)
                await asyncio.sleep(0.02)
                completed += 1
                yield "worker done"
            finally:
                active -= 1

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=scripted), capabilities=[create_coder(tmp_path)])
    )
    try:
        asyncio.run(_drain(runtime.stream("run 4 real workers")))
    finally:
        runtime.close()

    assert completed == 4
    assert peak == 2
    assert active == 0
    assert runtime._worker_slots.active == 0


def test_real_isolated_and_nested_delegations_enforce_limits_without_deadlock(tmp_path):
    from pcode.agent import create_coder

    repo = tmp_path / "repo"
    repo.mkdir()
    subprocess.run(["git", "init", "-b", "main"], cwd=repo, check=True, capture_output=True)
    subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, check=True)
    subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
    (repo / "README.md").write_text("hello\n", encoding="utf-8")
    subprocess.run(["git", "add", "README.md"], cwd=repo, check=True)
    subprocess.run(["git", "commit", "-m", "init"], cwd=repo, check=True, capture_output=True)

    save_preferences(worktree="on", worker_isolation="on")
    set_global("max_concurrent", 1)

    state = {"iso_seen": False, "active_l2": 0, "peak_l2": 0, "l2_done": 0, "l3_ran": 0}

    async def scripted(messages, info):
        tools = {t.name for t in info.function_tools}
        is_parent = "task_worktree" in tools
        can_delegate = "delegate_task" in tools
        has_return = any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts)
        if is_parent:
            if has_return:
                yield "parent done"
            else:
                yield {
                    0: DeltaToolCall(
                        name="delegate_task",
                        json_args=json.dumps(
                            {
                                "agent_name": "worker",
                                "task": "ISO-L1",
                                "workspace_mode": "isolated",
                            }
                        ),
                        tool_call_id="p0",
                    )
                }
        elif can_delegate:
            prompt_text = str(messages[0].parts[0].content)
            if "ISO-L1" in prompt_text:
                state["iso_seen"] = "isolated task worktree" in prompt_text
                if has_return:
                    yield "L1 done"
                else:
                    yield {
                        i: DeltaToolCall(
                            name="delegate_task",
                            json_args=json.dumps({"agent_name": "worker", "task": f"L2-{i}"}),
                            tool_call_id=f"c{i}",
                        )
                        for i in range(3)
                    }
            else:
                if has_return:
                    state["l2_done"] += 1
                    yield "L2 done"
                else:
                    state["active_l2"] += 1
                    state["peak_l2"] = max(state["peak_l2"], state["active_l2"])
                    await asyncio.sleep(0.03)
                    state["active_l2"] -= 1
                    # Flip usage=off before L2 attempts L3 to prove NestedPolicyGuard propagated.
                    set_global("usage", "off")
                    yield {
                        0: DeltaToolCall(
                            name="delegate_task",
                            json_args=json.dumps({"agent_name": "worker", "task": "L3"}),
                            tool_call_id="g0",
                        )
                    }
        else:
            state["l3_ran"] += 1
            yield "L3 ran"

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=scripted), capabilities=[create_coder(repo)])
    )
    try:

        async def run():
            async with asyncio.timeout(20):
                return await _drain(runtime.stream("run isolated nested"))

        asyncio.run(run())
    finally:
        runtime.close()

    assert state["iso_seen"] is True
    assert state["peak_l2"] == 1
    assert state["l3_ran"] == 0
    assert runtime._worker_slots.active == 0


def test_single_concurrency_gate_and_refused_call_does_not_deadlock():
    set_global("max_concurrent", 1)
    set_global("allowed_models", ["openai:gpt-5.6-luna"])

    slots = DynamicWorkerSlots(lambda: load_policy().max_concurrent)
    cap = TeamCapability(None, worker_slots=slots)
    sub = SimpleNamespace(worker_slots=slots)
    tool_def = SimpleNamespace(name="delegate_task")

    async def run():
        # Built-in worker owned by WorkspaceSubAgents does not acquire slots twice.
        async def fake_delegate(args):
            async with slots:
                assert slots.active == 1
                return "ok"

        res = await cap.wrap_tool_execute(
            _ctx(model="openai:gpt-5.6-luna", capabilities={"sub": sub}),
            call=_call({"agent_name": "worker", "task": "work"}),
            tool_def=tool_def,
            args={"agent_name": "worker", "task": "work"},
            handler=fake_delegate,
        )
        assert res == "ok" and slots.active == 0

        # While the lone slot is held, a disallowed specialized call fails immediately.
        async with slots:
            assert slots.locked()

            async def refused_handler(args):
                await cap.before_tool_execute(
                    _ctx(model="openai:gpt-5.6-luna", capabilities={"sub": sub}),
                    call=_call(args),
                    tool_def=tool_def,
                    args=args,
                )
                return "unreachable"

            async with asyncio.timeout(2):
                with pytest.raises(ModelRetry, match="not in allowed_models"):
                    await cap.wrap_tool_execute(
                        _ctx(model="openai:gpt-5.6-luna", capabilities={"sub": sub}),
                        call=_call(
                            {
                                "agent_name": "researcher",
                                "task": "x",
                                "model": "openai:gpt-6-astra",
                            }
                        ),
                        tool_def=tool_def,
                        args={
                            "agent_name": "researcher",
                            "task": "x",
                            "model": "openai:gpt-6-astra",
                        },
                        handler=refused_handler,
                    )

    asyncio.run(run())


# --- Token budget & nested worker guard ---


def test_token_budget_refuses_delegation_and_notifies(tmp_path):
    set_global("token_budget", 50_000)
    hub = WorkerHub()
    handle = hub.claim("prev", {"agent_name": "worker", "task": "earlier"})
    handle.tokens = 49_999

    warnings: list[str] = []
    cap = TeamCapability(None, warning_notice=warnings.append)
    tool_def = SimpleNamespace(name="delegate_task")
    ctx = _ctx(capabilities={"sub": SimpleNamespace(hub=hub)})

    # Below budget -> allowed.
    out = asyncio.run(
        cap.before_tool_execute(
            ctx, call=_call({"task": "still ok"}), tool_def=tool_def, args={"task": "still ok"}
        )
    )
    assert out == {"task": "still ok"}
    assert warnings == []

    # At or above budget -> refused and warning emitted.
    handle.tokens = 50_000
    with pytest.raises(ModelRetry, match="token budget.*50,000.*spent"):
        asyncio.run(
            cap.before_tool_execute(
                ctx, call=_call({"task": "over"}), tool_def=tool_def, args={"task": "over"}
            )
        )
    assert len(warnings) == 1 and "token budget" in warnings[0].lower()


def test_nested_policy_guard_blocks_off_budget_and_disallowed_models(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    hub = WorkerHub()
    handle = hub.claim("w1", {"agent_name": "worker", "task": "parent worker"})
    handle.tokens = 10_000
    guard = NestedPolicyGuard(session_dir=session_dir, top_hub=hub)
    tool_def = SimpleNamespace(name="delegate_task")

    # usage=off blocks nested delegation.
    set_session(session_dir, "usage", "off")
    with pytest.raises(ModelRetry, match="usage=off"):
        asyncio.run(
            guard.before_tool_execute(
                _ctx(), call=_call({"task": "nested"}), tool_def=tool_def, args={"task": "nested"}
            )
        )

    # token_budget blocks nested delegation using top-level session spend.
    set_session(session_dir, "usage", "auto")
    set_session(session_dir, "token_budget", 10_000)
    with pytest.raises(ModelRetry, match="token budget"):
        asyncio.run(
            guard.before_tool_execute(
                _ctx(), call=_call({"task": "nested"}), tool_def=tool_def, args={"task": "nested"}
            )
        )

    # allowed_models blocks nested escalation and unresolved models, permits allowed specs.
    set_session(session_dir, "token_budget", 0)
    set_session(session_dir, "allowed_models", ["openai:gpt-5.6-luna"])
    with pytest.raises(ModelRetry, match="not in allowed_models"):
        asyncio.run(
            guard.before_tool_execute(
                _ctx(model="openai:gpt-5.6-luna"),
                call=_call({"task": "nested", "model": "openai:gpt-6-astra"}),
                tool_def=tool_def,
                args={"task": "nested", "model": "openai:gpt-6-astra"},
            )
        )
    with pytest.raises(ModelRetry, match="Could not resolve"):
        asyncio.run(
            guard.before_tool_execute(
                _ctx(model=None),
                call=_call({"task": "nested"}),
                tool_def=tool_def,
                args={"task": "nested"},
            )
        )
    out = asyncio.run(
        guard.before_tool_execute(
            _ctx(model="openai:gpt-5.6-luna"),
            call=_call({"task": "nested", "model": "gpt-5.6-luna"}),
            tool_def=tool_def,
            args={"task": "nested", "model": "gpt-5.6-luna"},
        )
    )
    assert out["model"] == "openai:gpt-5.6-luna"


# --- Runtime session integration ---


def test_runtime_reads_session_agents_json_and_attaches_nested_guard(tmp_path):
    from pcode.agent import create_coder

    saved = SavedSession.create("openai:gpt-5", tmp_path, tmp_path / "sessions")
    set_session(saved.directory, "usage", "off")

    seen_prompts: list[str] = []
    tool_returns: list[str] = []

    async def parent(messages, info):
        for msg in messages:
            for part in msg.parts:
                if isinstance(part, UserPromptPart):
                    seen_prompts.append(str(part.content))
                elif isinstance(part, ToolReturnPart):
                    tool_returns.append(str(part.content))
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield {
                0: DeltaToolCall(
                    name="delegate_task",
                    json_args=json.dumps({"agent_name": "worker", "task": "try delegating"}),
                    tool_call_id="d1",
                )
            }
        else:
            yield "handled directly"

    coder = create_coder(tmp_path)
    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=parent), capabilities=[coder]), saved
    )
    try:
        events = asyncio.run(_drain(runtime.stream("do the thing")))
        assert any(getattr(e, "text", "") == "handled directly" for e in events)
        assert any(text.startswith(REMINDER_TAG) and "off" in text for text in seen_prompts)
        # Verify WorkspaceSubAgents received DynamicWorkerSlots and NestedPolicyGuard.
        from pcode.isolated_delegation import WorkspaceSubAgents

        sub = next(
            c
            for c in runtime.agent.root_capability.capabilities
            if isinstance(c, WorkspaceSubAgents)
        )
        assert sub.worker_slots is runtime._worker_slots
        assert any(isinstance(c, NestedPolicyGuard) for c in sub.shared_capabilities)
    finally:
        runtime.close()


# --- Effective model status helper for CLI ---


def test_effective_worker_model_and_format_status(tmp_path, monkeypatch):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()

    # Must never call worker_model (stays fast and credential-free).
    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda *a, **k: (_ for _ in ()).throw(AssertionError("worker_model called in status")),
    )

    # 1. Default auto, no routing/team -> session model.
    eff = effective_worker_model("openai:gpt-5", directory=session_dir)
    assert eff.model == "openai:gpt-5"
    assert eff.source == "session"
    assert eff.allowed is True

    # 2. Legacy manager_worker_model when no routing/team.
    eff = effective_worker_model(
        "openai:gpt-5", directory=session_dir, manager_worker_model="openai:gpt-5-mini"
    )
    assert eff.model == "openai:gpt-5-mini"
    assert eff.source == "manager"

    # 3. Team beats manager_worker_model.
    eff = effective_worker_model(
        TEAM.lead, directory=session_dir, team=TEAM, manager_worker_model="openai:gpt-5-mini"
    )
    assert eff.model == TEAM.worker
    assert eff.source == "team"

    # 4. Implementation routing beats team when model=auto.
    _write_routing({"version": 1, "mode": "manual", "models": [FIRST, SECOND]})
    eff = effective_worker_model(TEAM.lead, directory=session_dir, team=TEAM)
    assert eff.model == FIRST
    assert eff.source == "routing_manual"

    # 5. Explicit policy model beats routing and team.
    set_session(session_dir, "model", "anthropic:claude-haiku-4-5")
    eff = effective_worker_model(TEAM.lead, directory=session_dir, team=TEAM)
    assert eff.model == "anthropic:claude-haiku-4-5"
    assert eff.source == "policy"
    assert "session" in eff.reason

    # 6. Policy model=same overrides routing and team.
    set_session(session_dir, "model", "same")
    eff = effective_worker_model(TEAM.lead, directory=session_dir, team=TEAM)
    assert eff.model == TEAM.lead
    assert eff.source == "policy_same"

    # 7. Allowed models marks blocked when effective model is disallowed.
    set_global("allowed_models", ["openai:gpt-5-mini"])
    eff = effective_worker_model(TEAM.lead, directory=session_dir, team=TEAM)
    assert eff.allowed is False
    assert "not in allowed_models" in eff.blocked_reason

    status = format_policy_status(
        TEAM.lead,
        directory=session_dir,
        team=TEAM,
        spent_tokens=12_345,
        active_workers=1,
    )
    assert "Sub-agents usage: auto (default)" in status
    assert "Configured model: same (session)" in status
    assert "blocked:" in status
    assert "Max concurrent: 3 (default), 1 active" in status
    assert "12,345 used" in status
    assert "Allowed models (global): openai:gpt-5-mini" in status

    # 8. usage=off reports none/off.
    set_session(session_dir, "usage", "off")
    eff = effective_worker_model(TEAM.lead, directory=session_dir, team=TEAM)
    assert eff.model is None and eff.source == "off" and eff.allowed is False
    assert "none (delegation off)" in format_policy_status(TEAM.lead, directory=session_dir)


# --- Startup hygiene ---


def test_agent_policy_import_does_not_load_pydantic_ai():
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            "import sys, pcode.agent_policy; assert 'pydantic_ai' not in sys.modules",
        ],
        check=False,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr


async def _drain(stream):
    return [event async for event in stream]
