"""Lead -> worker pairings (`workers` in global agents.json) and the resolution order."""

from __future__ import annotations

import asyncio
import json
import logging
import os
from types import SimpleNamespace

import pytest
from pydantic_ai.messages import ModelRequest, ToolCallPart, UserPromptPart

from pcode import agent_policy
from pcode.agent_policy import (
    effective_worker_model,
    format_policy_status,
    global_policy_path,
    load_policy,
    pairing_for,
    set_global,
    set_pairing,
    set_session,
)
from pcode.implementation_routing import clear_caches as clear_routing_caches
from pcode.implementation_routing import routing_path
from pcode.teams import Team, TeamCapability, save_team, teams_path

FABLE = "claude:claude-fable-5-2"
OPUS = "claude:claude-opus-5-5"
SONNET = "claude:claude-sonnet-5"
SPILL = "antigravity:gemini-4-carbon"


@pytest.fixture(autouse=True)
def isolated_env(tmp_path, monkeypatch):
    agent_policy.clear_caches()
    clear_routing_caches()
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("PCODE_PROFILE_ID", "aabb")
    monkeypatch.setattr("pcode.implementation_routing.time.time", lambda: 10000.0)
    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda name, session=None: SimpleNamespace(name=name, model=name, settings=None),
    )
    yield
    agent_policy.clear_caches()
    clear_routing_caches()


def _write_global(payload: dict) -> None:
    path = global_policy_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


def _spill(worker: str = SPILL) -> None:
    snapshot = {"routes": {"claude": worker}, "updated_at": 9999}
    path = routing_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps({"mode": "auto", "models": [worker], "profiles": {"aabb": snapshot}}),
        encoding="utf-8",
    )


async def _delegate(cap: TeamCapability, lead: str, args: dict | None = None) -> dict:
    args = {"task": "x"} if args is None else args
    ctx = SimpleNamespace(run_id="r", model=lead, messages=[], capabilities={})
    return await cap.before_tool_execute(
        ctx,
        call=ToolCallPart(tool_name="delegate_task", args=args, tool_call_id="c1"),
        tool_def=SimpleNamespace(name="delegate_task"),
        args=dict(args),
    )


# --- Parsing ---


def test_malformed_pairings_are_dropped_and_warn_once(caplog):
    _write_global(
        {
            "workers": {
                FABLE: OPUS,
                "bare-lead": OPUS,
                SONNET: 42,
                "team:duo": OPUS,
            }
        }
    )
    with caplog.at_level(logging.WARNING, logger="pcode.agent_policy"):
        pol = load_policy()
        load_policy()
    assert dict(pol.workers) == {FABLE: OPUS}
    assert pol.sources["workers"] == "global"
    assert pol.invalid_model is None and not pol.invalid_allowed_models
    assert len([r for r in caplog.records if "worker pairing" in r.message]) == 1

    _write_global({"workers": ["not", "a", "dict"]})
    pol = load_policy()
    assert dict(pol.workers) == {} and pol.sources["workers"] == "global"
    # A pairing alone is not an explicit policy setting.
    assert not pol.has_explicit_settings


def test_session_workers_key_is_ignored(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    (session_dir / "agents.json").write_text(json.dumps({"workers": {FABLE: OPUS}}))
    pol = load_policy(session_dir)
    assert dict(pol.workers) == {} and pol.sources["workers"] == "default"
    assert effective_worker_model(FABLE, policy=pol).source == "session"


# --- Resolution order ---


def test_resolution_order(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    team = Team("duo", FABLE, "openai:gpt-5")

    def eff(**kwargs):
        return effective_worker_model(FABLE, directory=session_dir, **kwargs)

    # d. Nothing configured: session model; manager, team, then spill take over in turn.
    assert (eff().model, eff().source) == (FABLE, "session")
    assert eff(manager_worker_model="openai:gpt-5-mini").source == "manager"
    assert eff(team=team, manager_worker_model="openai:gpt-5-mini").source == "team"
    _spill()
    assert (eff(team=team).model, eff(team=team).source) == (SPILL, "routing_auto")
    assert eff(team=team).reason == "Quota spill"

    # Global `auto` is no choice: spill still applies.
    set_global("model", "auto")
    assert eff(team=team).source == "routing_auto"
    # An explicit global `same` is a choice: the lead, never spill, team, or manager.
    set_global("model", "same")
    got = eff(team=team, manager_worker_model="openai:gpt-5-mini")
    assert (got.model, got.source) == (FABLE, "policy_same")
    # Clearing it falls through again.
    set_global("model", None)
    assert eff(team=team).source == "routing_auto"

    # c. A global worker spec beats spill, team, and manager.
    set_global("model", SONNET)
    got = eff(team=team, manager_worker_model="openai:gpt-5-mini")
    assert (got.model, got.source, got.reason) == (SONNET, "policy", "Sub-agent policy (global)")

    # b. The pairing beats the global spec.
    set_pairing(FABLE, OPUS)
    got = eff(team=team)
    assert (got.model, got.source, got.reason) == (OPUS, "pairing", f"Pairing for {FABLE}")

    # Session `auto` is no choice at that layer: the pairing still wins.
    set_session(session_dir, "model", "auto")
    assert eff().source == "pairing"

    # a. A session spec or `same` beats the pairing.
    set_session(session_dir, "model", "openai:gpt-5-mini")
    got = eff()
    assert (got.model, got.source) == ("openai:gpt-5-mini", "policy")
    set_session(session_dir, "model", "same")
    got = eff(team=team)
    assert (got.model, got.source) == (FABLE, "policy_same")

    # Explicit allowed_models still blocks a pairing outside the list.
    set_session(session_dir, "model", None)
    set_global("allowed_models", [SONNET])
    got = eff()
    assert got.source == "pairing" and not got.allowed


def test_session_auto_with_global_spec_shows_global(tmp_path):
    session_dir = tmp_path / "sess"
    session_dir.mkdir()
    set_global("model", SONNET)
    pol = set_session(session_dir, "model", "auto")
    assert (pol.model, pol.sources["model"]) == (SONNET, "global")
    assert effective_worker_model(FABLE, policy=pol).source == "policy"


def test_lead_matching_exact_then_model_name():
    _write_global({"workers": {FABLE: OPUS, "anthropic:claude-fable-5-2": SONNET}})
    assert pairing_for("anthropic:claude-fable-5-2") == SONNET
    assert pairing_for(FABLE) == OPUS
    # Same model name under another provider (or profile) matches when nothing is exact.
    assert pairing_for("claude@work:claude-fable-5-2") in (OPUS, SONNET)
    assert pairing_for("claude:claude-haiku-5") is None
    # Model objects resolve to their spec.
    lead = SimpleNamespace(system="claude", model_name="claude-fable-5-2")
    assert pairing_for(lead) == OPUS
    # Chains match exactly only.
    _write_global({"workers": {"chain:work": OPUS}})
    assert pairing_for("chain:work") == OPUS
    assert pairing_for("claude:work") is None


# --- Writing ---


def test_set_pairing_preserves_other_keys_and_unknown_keys():
    _write_global({"$schema": "https://example.invalid/agents.json", "custom": {"a": 1}})
    set_global("token_budget", 1000)
    pol = set_pairing(FABLE, OPUS)
    assert pairing_for(FABLE, policy=pol) == OPUS
    # Other writers keep pairings and keys pcode doesn't know.
    set_global("usage", "prefer")
    raw = json.loads(global_policy_path().read_text())
    assert raw["workers"] == {FABLE: OPUS} and raw["token_budget"] == 1000
    assert raw["$schema"] == "https://example.invalid/agents.json"
    assert raw["custom"] == {"a": 1}
    set_pairing(FABLE, None)
    set_global("usage", None)
    set_global("token_budget", None)
    raw = json.loads(global_policy_path().read_text())
    assert raw == {
        "version": 1,
        "$schema": "https://example.invalid/agents.json",
        "custom": {"a": 1},
    }

    with pytest.raises(ValueError):
        set_pairing("team:duo", OPUS)
    with pytest.raises(ValueError):
        set_pairing(FABLE, "bare")


def test_unpair_drops_exact_key_and_pins_lead_when_another_provider_matches():
    anth = "anthropic:claude-fable-5-2"
    _write_global({"workers": {FABLE: OPUS}})
    # Unpairing a lead that only matches by model name keeps the other provider's
    # pairing and pins this lead to itself.
    set_pairing(anth, None)
    raw = json.loads(global_policy_path().read_text())
    assert raw["workers"] == {FABLE: OPUS, anth: anth}
    assert pairing_for(FABLE) == OPUS
    got = effective_worker_model(anth)
    assert (got.model, got.source) == (anth, "pairing_same")

    # Pairing a lead with itself is the same as unpairing it.
    _write_global({"workers": {FABLE: OPUS, anth: SONNET}})
    set_pairing(anth, anth)
    assert json.loads(global_policy_path().read_text())["workers"] == {FABLE: OPUS, anth: anth}

    # No other match: the key just goes away.
    _write_global({"usage": "prefer", "workers": {FABLE: OPUS}})
    set_pairing(FABLE, None)
    assert "workers" not in json.loads(global_policy_path().read_text())


def test_self_pairing_runs_workers_on_the_live_session_model():
    _spill()
    _write_global({"model": SONNET, "workers": {FABLE: FABLE}})
    got = effective_worker_model(FABLE)
    assert (got.model, got.source) == (FABLE, "pairing_same")
    cap = TeamCapability(None)
    # Like `same`: no `model` argument, so the worker inherits the session's model object.
    assert "model" not in asyncio.run(_delegate(cap, FABLE, {"task": "x", "model": ""}))
    assert "model" not in asyncio.run(_delegate(cap, FABLE))


def test_set_pairing_refuses_to_clobber_unreadable_file():
    global_policy_path().parent.mkdir(parents=True, exist_ok=True)
    global_policy_path().write_text("{not json")
    with pytest.raises(ValueError, match="malformed"):
        set_pairing(FABLE, OPUS)
    assert global_policy_path().read_text() == "{not json"


# --- Team migration ---


def test_teams_migrate_to_pairings_once():
    save_team("duo", FABLE, OPUS)
    save_team("kept", SONNET, "openai:gpt-5")
    _write_global({"version": 1, "workers": {SONNET: "claude:claude-haiku-5"}, "usage": "prefer"})

    pol = load_policy()
    assert dict(pol.workers) == {FABLE: OPUS, SONNET: "claude:claude-haiku-5"}
    assert pol.usage == "prefer"
    raw = json.loads(global_policy_path().read_text())
    assert raw["teams_migrated"] is True

    # Idempotent: an unpaired lead stays unpaired even though its team remains.
    set_pairing(FABLE, None)
    agent_policy.clear_caches()
    save_team("duo", FABLE, "openai:gpt-5")
    assert pairing_for(FABLE) is None
    assert teams_path().exists()


def test_no_teams_writes_nothing_and_unwritable_config_never_raises(monkeypatch):
    assert dict(load_policy().workers) == {}
    assert not global_policy_path().exists()

    save_team("duo", FABLE, OPUS)
    global_policy_path().parent.mkdir(parents=True, exist_ok=True)
    global_policy_path().write_text("{broken")
    assert dict(load_policy().workers) == {}
    assert global_policy_path().read_text() == "{broken"

    agent_policy.clear_caches()
    global_policy_path().unlink()

    def deny(*args, **kwargs):
        raise PermissionError("read-only")

    monkeypatch.setattr(agent_policy, "_write_policy_json", deny)
    assert dict(load_policy().workers) == {}


def test_migration_preserves_unknown_keys_and_skips_with_a_global_spec():
    save_team("duo", FABLE, OPUS)
    _write_global({"$schema": "x", "model": SONNET})
    pol = load_policy()
    assert dict(pol.workers) == {}
    raw = json.loads(global_policy_path().read_text())
    assert raw == {"version": 1, "$schema": "x", "model": SONNET, "teams_migrated": True}


def test_migration_first_team_in_teams_json_wins_for_a_shared_lead():
    teams_path().parent.mkdir(parents=True, exist_ok=True)
    teams_path().write_text(
        json.dumps(
            {
                "teams": {
                    "zeta": {"lead": FABLE, "worker": OPUS},
                    "alpha": {"lead": FABLE, "worker": SONNET},
                }
            }
        ),
        encoding="utf-8",
    )
    _write_global({"$schema": "x"})
    assert dict(load_policy().workers) == {FABLE: OPUS}
    assert json.loads(global_policy_path().read_text())["$schema"] == "x"


def test_migration_marks_done_when_teams_json_has_no_teams():
    teams_path().parent.mkdir(parents=True, exist_ok=True)
    teams_path().write_text(json.dumps({"teams": {}}), encoding="utf-8")
    load_policy()
    raw = json.loads(global_policy_path().read_text())
    assert raw == {"version": 1, "teams_migrated": True}


@pytest.mark.skipif(os.geteuid() == 0, reason="root ignores directory permissions")
def test_read_only_config_dir_is_skipped():
    save_team("duo", FABLE, OPUS)
    cfg = teams_path().parent
    cfg.chmod(0o500)
    try:
        assert dict(load_policy().workers) == {}
    finally:
        cfg.chmod(0o700)


# --- Runtime matches status ---


def test_runtime_uses_pairing_and_reminder_names_it():
    set_pairing(FABLE, OPUS)
    cap = TeamCapability(None)
    out = asyncio.run(_delegate(cap, FABLE))
    assert out["model"] == OPUS
    assert cap.sources["c1"][1] == f"Pairing for {FABLE}"
    # Another lead is untouched.
    assert "model" not in asyncio.run(_delegate(cap, SONNET))
    # An explicit model on the call still wins.
    assert asyncio.run(_delegate(cap, FABLE, {"task": "x", "model": SONNET}))["model"] == SONNET

    req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement")])])
    ctx = SimpleNamespace(run_id="r1", model=FABLE, messages=req.messages, capabilities={})
    asyncio.run(cap.before_model_request(ctx, req))
    note = str(req.messages[0].parts[-1].content)
    assert note.startswith(agent_policy.REMINDER_TAG)
    assert OPUS in note and "pairing" in note

    status = format_policy_status(FABLE)
    assert f"Pairing: {FABLE} → {OPUS}" in status
    assert f"Effective worker model: {OPUS} (Pairing for {FABLE})" in status


def test_pairing_beats_spill_at_runtime():
    _spill()
    cap = TeamCapability(None)
    assert asyncio.run(_delegate(cap, FABLE))["model"] == SPILL
    set_pairing(FABLE, OPUS)
    assert asyncio.run(_delegate(cap, FABLE))["model"] == OPUS


# --- Worker effort ---


def test_worker_effort_parses_and_applies_only_to_the_paired_worker(caplog):
    _write_global(
        {
            "workers": {FABLE: OPUS},
            "worker_efforts": {
                FABLE: "low",
                SONNET: "xhigh",
                "antigravity:claude-sonnet-5": "default",
                OPUS: "max",
                "bad": "low",
            },
        }
    )
    with caplog.at_level(logging.WARNING, logger="pcode.agent_policy"):
        policy = load_policy(None)
    # Unknown levels and malformed leads are dropped, the rest kept.
    assert dict(policy.worker_efforts) == {
        FABLE: "low",
        SONNET: "xhigh",
        "antigravity:claude-sonnet-5": "default",
    }
    assert "Ignoring malformed worker effort" in caplog.text
    # Fable's workers run on Opus at low; not on anything else Fable might delegate to.
    assert agent_policy.worker_effort(FABLE, OPUS, policy=policy) == "low"
    assert agent_policy.worker_effort(FABLE, None, policy=policy) is None
    assert agent_policy.worker_effort(FABLE, SONNET, policy=policy) is None
    # Sonnet has no pairing, so its workers run on Sonnet itself, at xhigh.
    assert agent_policy.worker_effort(SONNET, None, policy=policy) == "xhigh"
    assert agent_policy.worker_effort(SONNET, SONNET, policy=policy) == "xhigh"
    assert agent_policy.worker_effort(OPUS, None, policy=policy) is None
    # A provider can pin "default" so another provider's entry for the model doesn't apply.
    assert agent_policy.worker_effort("antigravity:claude-sonnet-5", None, policy=policy) is None
    assert agent_policy.worker_effort("claude:claude-opus-5-5", None, policy=policy) is None
    # The same model under another provider matches, as a pairing does.
    assert agent_policy.worker_effort("google:claude-fable-5-2", OPUS, policy=policy) == "low"
    status = format_policy_status(FABLE, policy=policy)
    assert "Worker effort: low" in status


def test_worker_effort_follows_the_pairing_and_skips_chains(tmp_path):
    _write_global({"worker_efforts": {FABLE: "high"}})
    set_pairing(FABLE, OPUS)
    data = json.loads(global_policy_path().read_text())
    assert data["worker_efforts"] == {FABLE: "high"}
    assert data["workers"] == {FABLE: OPUS}
    # The effort is the lead's: re-pairing carries it to the new worker.
    set_pairing(FABLE, SONNET)
    assert agent_policy.worker_effort(FABLE, SONNET) == "high"
    assert agent_policy.worker_effort(FABLE, OPUS) is None
    # A chain has no effort of its own to set.
    set_pairing(FABLE, "chain:fast")
    assert agent_policy.worker_effort(FABLE, "chain:fast") is None
    assert "Worker effort" not in format_policy_status(FABLE)
    # Status follows the worker that runs: a session override of `same` beats the pairing.
    set_pairing(FABLE, OPUS)
    assert "Worker effort: high" in format_policy_status(FABLE)
    set_session(tmp_path, "model", "same")
    assert "Worker effort" not in format_policy_status(FABLE, directory=tmp_path)


def test_worker_runs_with_the_leads_worker_effort(monkeypatch):
    from pydantic_ai_harness.sub_agents import SubAgentToolset

    from pcode.isolated_delegation import WorkspaceSubAgentToolset

    _write_global({"workers": {FABLE: OPUS}, "worker_efforts": {FABLE: "low"}})
    monkeypatch.setattr(
        SubAgentToolset, "_run_model", lambda self, ctx, sub_agent, *, key, is_self: (key, {"a": 1})
    )
    monkeypatch.setattr(
        "pcode.agent.with_effort",
        lambda spec, model, settings, effort: {**settings, "spec": spec, "effort": effort},
    )
    toolset = object.__new__(WorkspaceSubAgentToolset)
    ctx = SimpleNamespace(model=FABLE)

    def run(name: str, key: str | None, *, is_self: bool = False):
        sub_agent = SimpleNamespace(name=name, agent=SimpleNamespace(name=name))
        return toolset._run_model(ctx, sub_agent, key=key, is_self=is_self)

    assert run("worker", OPUS) == (OPUS, {"a": 1, "spec": OPUS, "effort": "low"})
    # Another model, a specialized agent, or the running agent keep their own settings.
    assert run("worker", SONNET) == (SONNET, {"a": 1})
    assert run("reviewer", OPUS) == (OPUS, {"a": 1})
    assert run("worker", OPUS, is_self=True) == (OPUS, {"a": 1})
