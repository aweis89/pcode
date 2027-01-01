"""Tests for global implementation routing (`implementation-routing.json`)."""

from __future__ import annotations

import asyncio
import json
import logging
import os
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import ModelRequest, ToolCallPart, ToolReturnPart, UserPromptPart

from pcode.implementation_routing import REMINDER_TAG as ROUTING_REMINDER_TAG
from pcode.implementation_routing import (
    SNAPSHOT_FRESHNESS_SECONDS,
    USABILITY_CACHE_TTL_SECONDS,
    clear_caches,
    routing_path,
    select_route_for_model,
)
from pcode.live import AgentRuntime
from pcode.teams import REMINDER_TAG as TEAM_REMINDER_TAG
from pcode.teams import Team, TeamCapability

FIRST = "antigravity:gemini-4-carbon"
SECOND = "claude:claude-sonnet-5"
TEAM = Team("duo", "openai-codex:gpt-6.3-astra", "openai:gpt-5")


@pytest.fixture(autouse=True)
def routing_env(tmp_path, monkeypatch):
    clear_caches()
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    monkeypatch.setenv("PCODE_PROFILE_ID", "AABB")
    monkeypatch.setattr("pcode.implementation_routing.time.time", lambda: 10000.0)
    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda name, session=None: SimpleNamespace(name=name, model=name, settings=None),
    )
    yield
    clear_caches()


def _ctx(run_id: str = "run-1", *, side: bool = False, model=TEAM.lead, messages=None):
    from pcode.aside_guard import AsideGuard

    return SimpleNamespace(
        run_id=run_id,
        model=model,
        messages=messages or [],
        capabilities={"aside": AsideGuard()} if side else {},
    )


def _write_policy(payload: dict | str) -> None:
    text = payload if isinstance(payload, str) else json.dumps(payload)
    routing_path().write_text(text, encoding="utf-8")


def _save(mode: str, *, models: list[str] | None = None, **extra) -> None:
    payload = {"mode": mode, "models": [FIRST, SECOND] if models is None else models, **extra}
    _write_policy(payload)


def _spill(worker: str = FIRST, *, models: list[str] | None = None, **extra) -> None:
    """Quota spill (`mode: auto`) sending openai-codex and claude leads to `worker`."""
    snapshot = {"routes": {"openai-codex": worker, "claude": worker}, "updated_at": 9999}
    _save("auto", models=models, profiles={"aabb": snapshot}, **extra)


async def _route(
    cap: TeamCapability,
    *,
    side: bool = False,
    lead=TEAM.lead,
    tool_name: str = "delegate_task",
    **args,
):
    call = ToolCallPart(tool_name=tool_name, args=args)
    result = await cap.before_tool_execute(
        _ctx(side=side, model=lead),
        call=call,
        tool_def=SimpleNamespace(name=tool_name),
        args=args,
    )
    return result.get("model")


# --- Spill, retired manual mode & versioning ---


def test_spill_selects_route_and_logs_info(caplog):
    cap = TeamCapability(TEAM)
    assert asyncio.run(_route(cap)) == TEAM.worker

    _spill()
    with caplog.at_level(logging.INFO, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == FIRST
    assert any(
        record.levelno == logging.INFO and FIRST in record.message and "mode=auto" in record.message
        for record in caplog.records
    )


def test_spill_never_moves_to_another_chatgpt_account():
    from pcode.fallback_chains import save_chain

    cap, other = TeamCapability(TEAM), "openai-codex@work:gpt-6.2-sol"
    _spill(other, models=[other])
    assert asyncio.run(_route(cap)) == TEAM.worker
    assert asyncio.run(_route(cap, lead="openai-codex@work:gpt-6.3-astra")) == other
    save_chain("spare", [other])
    _spill("chain:spare", models=["chain:spare"])
    assert asyncio.run(_route(cap)) == TEAM.worker
    _spill(other, models=[other])
    # A lead that doesn't say which account it is on may be on any.
    assert asyncio.run(_route(cap, lead=SimpleNamespace(system="openai-codex"))) == TEAM.worker


def test_spill_to_latest_runs_the_newest_model_of_the_family(monkeypatch):
    monkeypatch.setattr(
        "pcode.models.model_catalog",
        lambda providers: ["claude:claude-opus-5-9", "claude:claude-opus-5-10"],
    )
    latest = "claude:claude-opus-latest"
    _spill(latest, models=[latest])
    assert asyncio.run(_route(TeamCapability(TEAM))) == "claude:claude-opus-5-10"
    # An allowlist may name the alias too; one pinned to an older version still wins.
    lead = TEAM.lead
    assert select_route_for_model(lead, allowed_models=[latest]).worker.endswith("5-10")
    assert select_route_for_model(lead, allowed_models=["claude:claude-opus-5-9"]) is None


@pytest.mark.parametrize("expires_at", [None, 10001, 9999, "soon"])
def test_retired_manual_mode_reads_as_off(expires_at, caplog):
    extra = {"expires_at": expires_at} if expires_at is not None else {}
    _save("manual", **extra)
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.WARNING, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == TEAM.worker
    assert not [r for r in caplog.records if r.levelno == logging.WARNING]


@pytest.mark.parametrize("expires_at", [9999, 10000, "soon", True])
def test_spill_ignores_leftover_expires_at(expires_at):
    _spill(expires_at=expires_at)
    assert asyncio.run(_route(TeamCapability(TEAM))) == FIRST


@pytest.mark.parametrize(
    ("extra", "expected"),
    [
        ({}, FIRST),
        ({"version": 1}, FIRST),
        ({"version": 2}, FIRST),
        ({"version": 3}, TEAM.worker),
        ({"version": 0}, TEAM.worker),
        ({"version": "1"}, TEAM.worker),
        ({"version": True}, TEAM.worker),
        ({"version": None}, TEAM.worker),
        ({"version": 1.0}, TEAM.worker),
    ],
)
def test_version_handling(extra, expected, caplog):
    _spill(**extra)
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.WARNING, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == expected
        # Calling again with the same file mtime must not duplicate the warning.
        assert asyncio.run(_route(cap)) == expected

    warnings = [r for r in caplog.records if r.levelno == logging.WARNING]
    if expected == FIRST:
        assert warnings == []
    else:
        assert len(warnings) == 1
        assert "unsupported version" in warnings[0].message


@pytest.mark.parametrize(
    ("policy", "args", "reason"),
    [
        ({"mode": "manual"}, {}, "Model team: duo"),
        (
            {
                "mode": "auto",
                "profiles": {"aabb": {"routes": {"openai-codex": SECOND}, "updated_at": 9999}},
            },
            {},
            "Quota spill",
        ),
        ({"mode": "off"}, {}, "Model team: duo"),
        (
            {
                "mode": "auto",
                "profiles": {"aabb": {"routes": {"openai-codex": SECOND}, "updated_at": 9999}},
            },
            {"model": "openai:o3"},
            "Chosen by the lead",
        ),
    ],
)
def test_sources_record_why_a_worker_was_chosen(policy, args, reason):
    _save(**policy)
    cap = TeamCapability(TEAM)
    call = ToolCallPart(tool_name="delegate_task", args=args, tool_call_id="c1")
    asyncio.run(
        cap.before_tool_execute(
            _ctx(), call=call, tool_def=SimpleNamespace(name="delegate_task"), args=args
        )
    )
    assert cap.sources["c1"][1] == reason


# --- Guards: explicit model, side/worker/specialist ---


def test_explicit_model_wins_over_routing(monkeypatch):
    _spill()
    calls = []
    monkeypatch.setattr("pcode.agent.worker_model", lambda *a, **k: calls.append(a))
    cap = TeamCapability(TEAM)
    assert asyncio.run(_route(cap, model="openai:o3")) == "openai:o3"
    assert calls == []


@pytest.mark.parametrize(
    ("kwargs", "in_worker"),
    [
        ({"side": True}, False),
        ({"agent_name": "specialist"}, False),
        ({"tool_name": "read_file"}, False),
        ({}, True),
    ],
)
def test_side_worker_specialist_and_other_tools_untouched(kwargs, in_worker, monkeypatch):
    _spill()
    calls = []
    monkeypatch.setattr("pcode.agent.worker_model", lambda *a, **k: calls.append(a))
    if in_worker:
        monkeypatch.setattr("pcode.worker_channel.current_worker", lambda: object())
    cap = TeamCapability(TEAM)
    assert asyncio.run(_route(cap, **kwargs)) is None
    assert calls == []


# --- Auto mode ---


@pytest.mark.parametrize(
    ("lead", "expected", "expected_key"),
    [
        (SimpleNamespace(system="openai-codex"), SECOND, "openai-codex"),
        ("openai-codex:gpt-6.3-astra", SECOND, "openai-codex"),
        (FIRST, TEAM.worker, None),
        (None, TEAM.worker, None),
    ],
)
def test_auto_routing_by_provider(lead, expected, expected_key, caplog):
    snapshot = {"routes": {"openai-codex": SECOND}, "updated_at": 9999}
    _save("auto", version=1, profiles={"aabb": snapshot})
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.DEBUG, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap, lead=lead)) == expected
    if expected_key is not None:
        assert any(
            r.levelno == logging.INFO
            and SECOND in r.message
            and "mode=auto" in r.message
            and f"key={expected_key}" in r.message
            for r in caplog.records
        )
    else:
        assert any(r.levelno == logging.DEBUG for r in caplog.records)


@pytest.mark.parametrize(
    ("routes", "lead", "expected"),
    [
        ({"antigravity:claude": SECOND}, "antigravity:claude-sonnet-5", SECOND),
        ({"antigravity:claude": SECOND}, "antigravity:gpt-5", SECOND),
        (
            {"antigravity:claude": SECOND},
            SimpleNamespace(system="antigravity", model_name="claude-sonnet-5"),
            SECOND,
        ),
        ({"antigravity:claude": SECOND}, FIRST, TEAM.worker),
        ({"antigravity:gemini": SECOND}, FIRST, SECOND),
        ({"antigravity:gemini": SECOND}, "antigravity:claude-sonnet-5", TEAM.worker),
        ({"antigravity": SECOND}, FIRST, SECOND),
    ],
)
def test_auto_routing_antigravity_family_keys(routes, lead, expected):
    _save("auto", version=1, profiles={"aabb": {"routes": routes, "updated_at": 9999}})
    cap = TeamCapability(TEAM)
    assert asyncio.run(_route(cap, lead=lead)) == expected


def test_auto_routing_other_profile_ignored(caplog):
    snapshot = {"routes": {"openai-codex": SECOND}, "updated_at": 9999}
    _save("auto", version=1, profiles={"other": snapshot})
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.DEBUG, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == TEAM.worker
    assert any(r.levelno == logging.DEBUG and "no snapshot" in r.message for r in caplog.records)


@pytest.mark.parametrize(
    ("updated_at", "expected"),
    [
        (10000 - SNAPSHOT_FRESHNESS_SECONDS + 1, SECOND),
        (10000 - SNAPSHOT_FRESHNESS_SECONDS, TEAM.worker),
        (10001, TEAM.worker),
    ],
)
def test_auto_routing_snapshot_freshness(updated_at, expected, caplog):
    snapshot = {"routes": {"openai-codex": SECOND}, "updated_at": updated_at}
    _save("auto", version=1, profiles={"aabb": snapshot})
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.DEBUG, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == expected
    if expected == TEAM.worker:
        assert any(r.levelno == logging.DEBUG and "stale" in r.message for r in caplog.records)


def test_mode_off_falls_back_and_logs_debug(caplog):
    _save("off", version=1)
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.DEBUG, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == TEAM.worker
    assert any(r.levelno == logging.DEBUG and "off" in r.message for r in caplog.records)


# --- Broken files & warning mtime deduplication ---


@pytest.mark.parametrize(
    "broken",
    [
        "{",
        "null",
        "[]",
        json.dumps({"mode": "manual"}),
        json.dumps({"mode": "manual", "models": "not-a-list"}),
        json.dumps(
            {
                "mode": "auto",
                "models": ["team:bad"],
                "profiles": {"aabb": {"routes": {"openai-codex": "team:bad"}, "updated_at": 9999}},
            }
        ),
        json.dumps({"mode": "bogus", "models": [FIRST]}),
        json.dumps({"mode": "auto", "models": [FIRST], "profiles": []}),
        json.dumps(
            {
                "mode": "auto",
                "models": [FIRST],
                "profiles": {"aabb": {"routes": {"openai-codex": SECOND}, "updated_at": 9999}},
            }
        ),
    ],
)
def test_broken_files_fall_back_and_warn_once_per_mtime(broken, caplog):
    _write_policy(broken)
    cap = TeamCapability(TEAM)
    with caplog.at_level(logging.WARNING, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) == TEAM.worker
        assert asyncio.run(_route(cap)) == TEAM.worker
        warnings = [r for r in caplog.records if r.levelno == logging.WARNING]
        assert len(warnings) == 1

        # Bumping the file's mtime allows a new warning.
        path = routing_path()
        stat = path.stat()
        os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns + 1_000_000))
        assert asyncio.run(_route(cap)) == TEAM.worker
        warnings = [r for r in caplog.records if r.levelno == logging.WARNING]
        assert len(warnings) == 2


# --- Unusable routed model fallback & caching ---


def test_unusable_routed_model_falls_back_and_caches(monkeypatch, caplog):
    _spill(version=1)
    now = [100.0]
    monkeypatch.setattr("pcode.implementation_routing.time.monotonic", lambda: now[0])

    attempts = []

    def failing_worker_model(name, session=None):
        attempts.append((name, session))
        raise ValueError(f"Cannot use {name}: not logged in")

    monkeypatch.setattr("pcode.agent.worker_model", failing_worker_model)

    with caplog.at_level(logging.WARNING, logger="pcode.implementation_routing"):
        # With team: falls back to team.worker (and does not check team.worker).
        team_cap = TeamCapability(TEAM)
        assert asyncio.run(_route(team_cap)) == TEAM.worker
        # Second call within TTL hits the negative cache.
        assert asyncio.run(_route(team_cap)) == TEAM.worker
        # Without team: falls back to no injected model.
        plain_cap = TeamCapability(None)
        assert asyncio.run(_route(plain_cap)) is None

    assert len(attempts) == 1
    assert attempts[0] == (FIRST, TEAM.lead)
    warnings = [r for r in caplog.records if r.levelno == logging.WARNING]
    assert len(warnings) == 1
    assert FIRST in warnings[0].message and "not logged in" in warnings[0].message

    # The reminder stops naming a worker delegations already refused, and names the team's.
    req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement")])])
    asyncio.run(TeamCapability(TEAM).before_model_request(_ctx(messages=req.messages), req))
    note = str(req.messages[0].parts[-1].content)
    assert FIRST not in note and TEAM.worker in note

    # Different session provider has its own cache slot.
    assert asyncio.run(_route(plain_cap, lead="claude:claude-opus-5-5")) is None
    assert len(attempts) == 2

    # After TTL expires, the check runs again and recovers when credentials work.
    now[0] += USABILITY_CACHE_TTL_SECONDS + 1
    recovered = []
    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda name, session=None: (
            recovered.append(name) or SimpleNamespace(name=name, model=name, settings=None)
        ),
    )
    assert asyncio.run(_route(plain_cap)) == FIRST
    assert asyncio.run(_route(plain_cap)) == FIRST
    assert recovered == [FIRST]


def test_distinct_problems_in_one_file_version_each_warn_once(caplog):
    from pcode.implementation_routing import _warn_once

    path = routing_path()
    with caplog.at_level(logging.WARNING, logger="pcode.implementation_routing"):
        for _ in range(2):
            _warn_once(path, 7, "problem A %s", path)
            _warn_once(path, 7, "problem B %s", path)
        _warn_once(path, 8, "problem A %s", path)  # A rewrite warns again.
    messages = [r.message.split()[1] for r in caplog.records if r.levelno == logging.WARNING]
    assert messages == ["A", "B", "A"]


def test_unusable_routed_model_unexpected_exception_falls_back(monkeypatch, caplog):
    _spill(version=1)

    def broken_worker_model(name, session=None):
        raise RuntimeError("corrupt auth file")

    monkeypatch.setattr("pcode.agent.worker_model", broken_worker_model)
    cap = TeamCapability(None)
    with caplog.at_level(logging.WARNING, logger="pcode.implementation_routing"):
        assert asyncio.run(_route(cap)) is None
    assert any(
        r.levelno == logging.WARNING and "RuntimeError: corrupt auth file" in r.message
        for r in caplog.records
    )


# --- Reminders ---


def test_reminder_without_team_uses_implementation_routing_tag(monkeypatch):
    _spill(version=1)
    # Reminder path must never call worker_model (stays cheap even when logged out).
    monkeypatch.setattr(
        "pcode.agent.worker_model",
        lambda *a, **k: (_ for _ in ()).throw(AssertionError("worker_model called in reminder")),
    )
    cap = TeamCapability(None)

    async def run():
        req = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement x")])])
        await cap.before_model_request(_ctx("run-1", messages=req.messages), req)
        assert len(req.messages[0].parts) == 2
        note = str(req.messages[0].parts[-1].content)
        assert note.startswith(ROUTING_REMINDER_TAG)
        assert FIRST in note
        assert TEAM_REMINDER_TAG not in note
        assert "Hand implementation" not in note

        # Retry that already carries <implementation-routing> gets no duplicate.
        await cap.before_model_request(_ctx("run-retry", messages=req.messages), req)
        assert len(req.messages[0].parts) == 2

        # Retry that already carries <model-team> also gets no duplicate.
        req_team_tagged = SimpleNamespace(
            messages=[
                ModelRequest(
                    parts=[UserPromptPart("implement x"), UserPromptPart(f"{TEAM_REMINDER_TAG}\n")]
                )
            ]
        )
        await cap.before_model_request(
            _ctx("run-retry-2", messages=req_team_tagged.messages), req_team_tagged
        )
        assert len(req_team_tagged.messages[0].parts) == 2

    asyncio.run(run())


def test_reminder_with_team_overrides_worker_name():
    cap = TeamCapability(TEAM)

    async def run():
        # Routing active: team reminder names the routed worker in place of team.worker.
        _spill(version=1)
        req1 = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement x")])])
        await cap.before_model_request(_ctx("run-1", messages=req1.messages), req1)
        assert len(req1.messages[0].parts) == 2
        note1 = str(req1.messages[0].parts[-1].content)
        assert note1.startswith(TEAM_REMINDER_TAG)
        assert TEAM.spec in note1
        assert FIRST in note1
        assert TEAM.worker not in note1
        assert "Hand implementation" in note1

        # Routing off: team reminder names team.worker as usual.
        _save("off", version=1)
        req2 = SimpleNamespace(messages=[ModelRequest(parts=[UserPromptPart("implement y")])])
        await cap.before_model_request(_ctx("run-2", messages=req2.messages), req2)
        assert len(req2.messages[0].parts) == 2
        note2 = str(req2.messages[0].parts[-1].content)
        assert note2.startswith(TEAM_REMINDER_TAG)
        assert TEAM.worker in note2
        assert FIRST not in note2

        # Retry already carrying <implementation-routing> does not add <model-team>.
        req3 = SimpleNamespace(
            messages=[
                ModelRequest(
                    parts=[
                        UserPromptPart("implement z"),
                        UserPromptPart(f"{ROUTING_REMINDER_TAG}\n"),
                    ]
                )
            ]
        )
        await cap.before_model_request(_ctx("run-3", messages=req3.messages), req3)
        assert len(req3.messages[0].parts) == 2

    asyncio.run(run())


def test_routing_changes_on_an_existing_plain_session(monkeypatch):
    from pydantic_ai.models.function import DeltaToolCall, FunctionModel

    # A FunctionModel lead names no provider; route it as an openai-codex one.
    monkeypatch.setattr(
        "pcode.implementation_routing._provider_route_key", lambda model, routes: "openai-codex"
    )

    workers = []
    routing_reminders = []
    team_reminders = []

    def delegate_task(model: str = "") -> str:
        workers.append(model)
        return "done"

    async def respond(messages, info):
        parts = messages[-1].parts
        if any(isinstance(part, ToolReturnPart) for part in parts):
            yield "done"
        else:
            routing_reminders.append(
                any(str(p.content).startswith(ROUTING_REMINDER_TAG) for p in parts)
            )
            team_reminders.append(any(str(p.content).startswith(TEAM_REMINDER_TAG) for p in parts))
            yield {0: DeltaToolCall(name="delegate_task", json_args="{}")}

    async def run():
        lead = FunctionModel(stream_function=respond)
        runtime = AgentRuntime(Agent(lead, tools=[delegate_task]))
        try:
            for spill in (False, True, False):
                if spill:
                    _spill(SECOND, version=1, models=[SECOND])
                else:
                    _save("off", version=1, models=[SECOND])
                _ = [event async for event in runtime.stream("implement")]
                assert runtime.agent.model is lead and runtime.team is None
        finally:
            runtime.close()

    asyncio.run(run())
    assert routing_reminders == [False, True, False]
    assert team_reminders == [False, False, False]
    assert workers == ["", SECOND, ""]
