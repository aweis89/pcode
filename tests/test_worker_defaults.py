"""The session's worker model and effort, the defaults new sessions copy, and old pairings."""

from __future__ import annotations

import asyncio
import json
from types import SimpleNamespace

import pytest
from pydantic_ai.messages import ModelRequest, ToolCallPart, UserPromptPart

from pcode import agent_policy
from pcode.agent_policy import (
    effective_worker_model,
    global_policy_path,
    load_policy,
    pin,
    set_global,
    update_session,
    worker_effort,
)
from pcode.implementation_routing import clear_caches as clear_routing_caches
from pcode.implementation_routing import routing_path
from pcode.preferences import save_preferences
from pcode.teams import NestedPolicyGuard, TeamCapability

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


# --- What a session records ---


def test_a_new_session_keeps_the_workers_it_started_with(tmp_path):
    set_global("model", OPUS)
    set_global("worker_effort", "low")
    pin(tmp_path)
    set_global("model", SONNET)
    set_global("worker_effort", None)
    policy = load_policy(tmp_path)
    assert (policy.model, policy.worker_effort) == (OPUS, "low")
    assert load_policy(None).model == SONNET
    # `same` is recorded too, so a later default does not move those workers either.
    other = tmp_path / "other"
    other.mkdir()
    set_global("model", None)
    pin(other)
    set_global("model", SONNET)
    assert load_policy(other).model == "same"
    assert effective_worker_model(FABLE, directory=other).model == FABLE


def test_pinning_leaves_a_sessions_own_choice_and_keeps_a_lone_effort(tmp_path):
    set_global("model", OPUS)
    update_session(tmp_path, {"worker_effort": "high"})
    pin(tmp_path)
    set_global("model", SONNET)
    pin(tmp_path)
    policy = load_policy(tmp_path)
    assert (policy.model, policy.worker_effort) == (OPUS, "high")


def test_a_sessions_model_does_not_take_the_default_workers_effort(tmp_path):
    set_global("model", OPUS)
    set_global("worker_effort", "low")
    # Files from before `worker_effort` hold only a model.
    assert update_session(tmp_path, {"model": SONNET}).worker_effort == "default"


def test_recorded_defaults_alone_tell_the_lead_nothing(tmp_path):
    pin(tmp_path)
    assert not load_policy(tmp_path).has_explicit_settings
    assert update_session(tmp_path, {"model": OPUS}).has_explicit_settings


# --- Worker effort ---


def test_worker_effort_applies_only_on_the_configured_model(tmp_path):
    policy = update_session(tmp_path, {"model": OPUS, "worker_effort": "low"})
    assert worker_effort(FABLE, OPUS, policy=policy) == "low"
    assert worker_effort(FABLE, SONNET, policy=policy) is None
    assert worker_effort(FABLE, None, policy=policy) is None
    policy = update_session(tmp_path, {"model": "same"})
    assert worker_effort(FABLE, None, policy=policy) == "low"
    assert worker_effort(FABLE, SPILL, policy=policy) is None
    policy = update_session(tmp_path, {"model": "chain:fast"})
    assert worker_effort(FABLE, "chain:fast", policy=policy) is None
    with pytest.raises(ValueError, match="worker effort"):
        update_session(tmp_path, {"worker_effort": "huge"})


def test_a_worker_runs_at_its_sessions_effort(monkeypatch, tmp_path):
    from pydantic_ai_harness.sub_agents import SubAgentToolset

    from pcode.isolated_delegation import WorkspaceSubAgentToolset
    from pcode.worker_channel import WorkerHub

    set_global("model", OPUS)
    set_global("worker_effort", "high")
    update_session(tmp_path, {"model": OPUS, "worker_effort": "low"})
    monkeypatch.setattr(
        SubAgentToolset, "_run_model", lambda self, ctx, sub_agent, *, key, is_self: (key, {"a": 1})
    )
    monkeypatch.setattr(
        "pcode.agent.with_effort",
        lambda spec, model, settings, effort: {**settings, "spec": spec, "effort": effort},
    )
    toolset = object.__new__(WorkspaceSubAgentToolset)
    toolset.hub = WorkerHub()
    toolset.hub.attach(tmp_path)
    toolset._shared_capabilities = ()
    ctx = SimpleNamespace(model=FABLE)

    def run(name: str, key: str | None, *, is_self: bool = False):
        sub_agent = SimpleNamespace(name=name, agent=SimpleNamespace(name=name))
        return toolset._run_model(ctx, sub_agent, key=key, is_self=is_self)

    assert run("worker", OPUS) == (OPUS, {"a": 1, "spec": OPUS, "effort": "low"})
    # Another model, a specialized agent, or the running agent keep their own settings.
    assert run("worker", SONNET) == (SONNET, {"a": 1})
    assert run("reviewer", OPUS) == (OPUS, {"a": 1})
    assert run("worker", OPUS, is_self=True) == (OPUS, {"a": 1})
    # A worker's own workers: their hub has no session, so the guard names it.
    toolset.hub = WorkerHub(prefix="w1.")
    toolset._shared_capabilities = (NestedPolicyGuard(session_dir=tmp_path),)
    assert run("worker", OPUS)[1]["effort"] == "low"


# --- Choosing the worker ---


def test_a_picked_worker_beats_spill_and_the_lead_is_told_it_is_the_users(tmp_path):
    _spill()
    cap = TeamCapability(None, session_dir=tmp_path)
    assert asyncio.run(_delegate(cap, FABLE))["model"] == SPILL
    update_session(tmp_path, {"model": OPUS})
    assert asyncio.run(_delegate(cap, FABLE))["model"] == OPUS
    # A model the user asked the lead for still goes through.
    assert asyncio.run(_delegate(cap, FABLE, {"task": "x", "model": SONNET}))["model"] == SONNET
    assert cap.sources["c1"] == (FABLE, "Chosen by the lead")

    request = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("build")])])
    ctx = SimpleNamespace(run_id="t", model=FABLE, messages=request.messages, capabilities={})
    asyncio.run(cap.before_model_request(ctx, request))
    note = str(request.messages[0].parts[-1].content)
    assert f"{OPUS}, the user's choice" in note
    assert "only when the user asks" in note


# --- Pairings from older files ---


def _raw() -> dict:
    return json.loads(global_policy_path().read_text())


@pytest.fixture
def default_lead(monkeypatch):
    """Save the default lead for everyone, then go back to the active profile."""

    def save(model: str) -> None:
        with monkeypatch.context() as patch:
            patch.delenv("PCODE_PROFILE_ID")
            save_preferences(model=model)

    return save


def test_the_default_leads_pairing_becomes_the_default_worker_once(default_lead):
    default_lead(FABLE)
    # A profile's own lead doesn't decide what is written for every profile.
    save_preferences(model=OPUS)
    old = {"workers": {FABLE: OPUS, OPUS: SONNET}, "worker_efforts": {FABLE: "low"}, "x": 1}
    _write_global({"model": "same", **old})
    policy = load_policy(None)
    assert (policy.model, policy.worker_effort) == (OPUS, "low")
    # The old keys stay for the user to read, and are not applied a second time.
    assert old.items() <= _raw().items()
    set_global("model", "same")
    assert load_policy(None).model == "same"


@pytest.mark.parametrize(
    ("lead", "model", "expected"),
    [
        ("anthropic:claude-fable-5-2", None, OPUS),  # The same model elsewhere.
        (SONNET, None, "same"),  # Paired leads are not the default one.
        (FABLE, SPILL, SPILL),  # A default worker is already set.
    ],
)
def test_which_pairing_is_kept(default_lead, lead, model, expected):
    default_lead(lead)
    _write_global({"model": model, "workers": {FABLE: OPUS}})
    assert load_policy(None).model == expected


@pytest.mark.parametrize("workers", [["bad"], {FABLE: 3}, {FABLE: "not a model"}])
def test_malformed_pairings_never_break_the_policy(workers):
    save_preferences(model=FABLE)
    _write_global({"usage": "prefer", "workers": workers})
    policy = load_policy(None)
    assert (policy.usage, policy.model, policy.invalid_model) == ("prefer", "same", None)
