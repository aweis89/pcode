"""Tests for `auto`: the budgets it reads, what it picks, and where the pick shows."""

from __future__ import annotations

import asyncio
import functools
import json
import threading
import time
from io import StringIO
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from rich.console import Console

from pcode import auto_model
from pcode.app import PreviewApp
from pcode.auto_model import AutoPick, Budget, Candidate, budget_for, decide
from pcode.config import configure
from pcode.live import AgentRuntime
from pcode.model_ui import model_items
from pcode.preferences import (
    default_startup_model,
    load_preferences,
    save_preferences,
    update_preferences,
)

CLAUDE = "claude:claude-opus-5-6"
CODEX = "openai-codex:gpt-6.3-astra"
NOW = 1_800_000_000.0


def _entry(*windows, at=NOW, **extra):
    return {"at": at, "tried": at, "windows": list(windows), **extra}


def _window(used, key="5h", reset_at=NOW + 3 * 3600):
    return {"key": key, "used_percent": used, "reset_at": reset_at}


def on_loop(test):
    @functools.wraps(test)
    def run(*args, **kwargs):
        asyncio.run(test(*args, **kwargs))

    return run


# --- Budgets ---


def test_the_tightest_limit_counts():
    usage = {"claude": _entry(_window(10), _window(92, "weekly"))}
    budget = budget_for(CLAUDE, usage, NOW)
    assert (budget.left, budget.window, budget.has_room) == (8, "weekly", False)
    assert budget.text(NOW) == "8% left (weekly), resets in 3h"


def test_a_limit_that_reset_since_the_reading_is_full_again():
    usage = {"claude": _entry(_window(95, reset_at=NOW - 1), _window(40, "weekly"))}
    assert budget_for(CLAUDE, usage, NOW).left == 60


def test_paid_extra_usage_is_not_the_plan_running_out():
    usage = {"claude": _entry(_window(10), _window(100, "extra_usage"))}
    assert budget_for(CLAUDE, usage, NOW).left == 90


def test_antigravity_counts_the_models_own_family():
    groups = [
        {"name": "Gemini Models", "windows": [_window(99)]},
        {"name": "Claude and GPT models", "windows": [_window(5)]},
    ]
    usage = {"antigravity": _entry(_window(99), groups=groups)}
    assert budget_for("antigravity:gemini-4-neon", usage, NOW).left == 1
    assert budget_for("antigravity:claude-opus-5-5", usage, NOW).left == 95


def test_what_cannot_be_known_is_not_guessed():
    old = {"claude": _entry(_window(10), at=NOW - auto_model.KEEP_SECONDS - 1)}
    assert budget_for(CLAUDE, old, NOW).left is None
    assert budget_for(CLAUDE, {}, NOW).left is None
    # The reading is the default login's.
    usage = {"openai-codex": _entry(_window(10))}
    assert budget_for("openai-codex@work:gpt-6.3-astra", usage, NOW).left is None
    assert budget_for("openai:gpt-6.3-astra", usage, NOW).unlimited


# --- Deciding ---


def _candidate(model, left, available=True):
    return Candidate(model, Budget(model.partition(":")[0], left=left, window="5h"), available)


@pytest.mark.parametrize(
    ("claude", "codex", "chosen"),
    [
        (90, 95, CLAUDE),  # The order decides while both have room, not who has most.
        (20, 95, CLAUDE),
        (19, 95, CODEX),
        (12, 8, CLAUDE),
        (8, 12, CODEX),
        (5, None, CLAUDE),  # Unknown may not even be signed in.
        (0, None, CODEX),
        (0, 0, CLAUDE),
    ],
)
def test_order_first_then_most_left(claude, codex, chosen):
    pick = decide([_candidate(CLAUDE, claude), _candidate(CODEX, codex)], NOW)
    assert pick.model == chosen


def test_the_reason_names_what_was_passed_over():
    pick = decide([_candidate(CLAUDE, 8), _candidate(CODEX, 70)], NOW)
    assert pick.reason == "ChatGPT: 70% left (5h); passed over claude-opus-5-6 (8% left (5h))"


def test_the_reason_claims_no_more_than_was_read():
    unread = [_candidate(CLAUDE, None), _candidate(CODEX, None)]
    assert decide(unread, NOW).reason == "Claude: usage unknown"
    spent = [_candidate(CLAUDE, 0), _candidate(CODEX, None)]
    assert (
        decide(spent, NOW).reason == "ChatGPT: usage unknown; the plans it could read are used up"
    )
    low = [_candidate(CLAUDE, 8), _candidate(CODEX, 3)]
    assert decide(low, NOW).reason == "Claude: 8% left (5h); no plan has more left"


def test_a_plan_without_a_meter_keeps_its_place_until_it_refuses():
    usage = {"claude": _entry(_window(97))}

    def pick(order, now=NOW):
        return decide([Candidate(model, budget_for(model, usage, now)) for model in order], now)

    assert pick([CODEX, CLAUDE]).model == CODEX
    assert pick([CLAUDE, CODEX]).model == CODEX
    usage["claude"] = _entry(_window(10))
    assert pick([CLAUDE, CODEX]).model == CLAUDE
    usage["openai-codex"] = {"limited_at": NOW}
    assert pick([CODEX, CLAUDE]).model == CLAUDE
    assert budget_for(CODEX, usage, NOW).left == 0
    assert budget_for(CODEX, usage, NOW + auto_model.KEEP_SECONDS).has_room

    # Fresh live ChatGPT windows are honored by Auto, while limited_at still overrides them.
    usage["openai-codex"] = _entry(_window(95, key="weekly"))
    assert budget_for(CODEX, usage, NOW).left == 5
    assert not budget_for(CODEX, usage, NOW).has_room
    assert pick([CODEX, CLAUDE]).model == CLAUDE
    usage["openai-codex"] = _entry(_window(10, key="weekly"), limited_at=NOW)
    assert budget_for(CODEX, usage, NOW).left == 0


def test_a_refusal_survives_the_next_reading():
    auto_model.mark_limited("openai-codex")
    auto_model.record_usage("openai-codex", {"windows": []})
    assert auto_model.watch_budget(CODEX).left == 0
    assert auto_model.watch_budget(CODEX).text() == "limit reached recently"
    auto_model.clear_limited("openai-codex")
    assert auto_model.watch_budget(CODEX).has_room
    # A rate limit that isn't the plan's says nothing about it.
    auto_model.forget_usage(CODEX)
    assert auto_model.watch_budget(CODEX).has_room


def test_a_provider_that_is_not_set_up_is_never_picked():
    assert decide([_candidate(CLAUDE, 99, available=False)], NOW) is None
    pick = decide([_candidate(CLAUDE, 99, available=False), _candidate(CODEX, 3)], NOW)
    assert pick.model == CODEX


# --- Order and readings ---


@pytest.fixture
def plans(monkeypatch):
    """Two signed-in subscriptions; assign `left[provider]` for what each has."""
    left = {"claude": 90, "openai-codex": 90}
    calls = []

    def summary(provider):
        calls.append(provider)
        if left[provider] is None:
            raise auto_model.UsageUnavailable("not signed in")
        window = _window(100 - left[provider], reset_at=time.time() + 3600)
        return {"windows": [window], "email": "someone@example.com"}

    monkeypatch.setattr(auto_model, "usage_summary", summary)
    monkeypatch.setattr("pcode.models.active_providers", lambda current: set(left))
    return SimpleNamespace(left=left, calls=calls)


def test_the_saved_model_leads_the_default_order(plans):
    assert auto_model.model_order(plans.left) == [CLAUDE, CODEX]
    save_preferences(model="openai-codex:gpt-6.2-sol")
    assert auto_model.model_order(plans.left) == ["openai-codex:gpt-6.2-sol", CLAUDE]
    save_preferences(auto_model_order=f"{CODEX},claude:claude-sonnet-latest")
    assert auto_model.model_order(plans.left) == [CODEX, "claude:claude-sonnet-5-6"]


def test_the_order_takes_single_models_only():
    for bad in ("chain:x", "team:x", "auto", "gpt-6"):
        with pytest.raises(ValueError):
            configure(["set", "auto_model_order", bad])


def test_picking_reads_once_and_keeps_no_account(plans):
    assert auto_model.pick().model == CLAUDE
    auto_model.survey()
    before = len(plans.calls)
    assert auto_model.pick().model == CLAUDE
    assert len(plans.calls) == before
    text = auto_model._cache_path().read_text()
    assert "someone@example.com" not in text
    assert json.loads(text)["claude"]["windows"]


def test_a_plan_that_does_not_answer_is_not_waited_for(plans, monkeypatch):
    release = threading.Event()
    answer = auto_model.usage_summary

    def slow(provider):
        if provider == "claude":
            release.wait(10)
        return answer(provider)

    monkeypatch.setattr(auto_model, "usage_summary", slow)
    monkeypatch.setattr(auto_model, "WAIT_SECONDS", 0.3)
    started = time.monotonic()
    found = auto_model.survey(wait=0.3)
    release.set()
    assert time.monotonic() - started < 5
    assert decide(found).model == CODEX


def test_a_failed_reading_keeps_the_last_one(plans):
    auto_model.survey()
    path = auto_model._cache_path()
    data = json.loads(path.read_text())
    data["claude"]["at"] -= 600
    data["claude"]["tried"] -= 600
    path.write_text(json.dumps(data))
    plans.left["claude"] = None
    assert auto_model.survey()[0].budget.left == 90


def test_auto_is_offered_from_two_subscriptions(plans):
    assert auto_model.preview({"claude", "openai"}) is None
    auto_model.survey()
    assert auto_model.preview({"claude", "openai-codex"})["model"] == CLAUDE


# --- Preferences ---


def test_the_default_for_new_sessions(plans):
    save_preferences(model=CLAUDE, team="duo", auto_model="on")
    assert default_startup_model() == "auto"
    configure(["set", "model", CODEX])
    assert load_preferences()["auto_model"] == "off"


def test_a_projects_own_model_beats_a_saved_auto(tmp_path, monkeypatch):
    save_preferences(model=CLAUDE, auto_model="on")
    project = tmp_path / "project"
    (project / ".pcode").mkdir(parents=True)
    update_preferences({"model": CODEX}, path=project / ".pcode" / "preferences.json")
    monkeypatch.setattr("pcode.preferences.blocked_project_keys", lambda *a, **k: frozenset())
    assert default_startup_model(load_preferences(workspace=project)) == CODEX


# --- A session on Auto ---


@pytest.fixture
def session(tmp_path, monkeypatch, plans):
    built = []

    def make(model=CLAUDE, **options):
        buffer = StringIO()
        app = PreviewApp(
            model=model,
            workspace=tmp_path,
            session_dir=tmp_path / "sessions",
            runtime=AgentRuntime(Agent("test")),
            console=Console(file=buffer, width=400),
            **options,
        )

        async def build_agent(name, *, load_extensions):
            built.append(name)
            return Agent("test")

        monkeypatch.setattr(app.controller, "build_agent", build_agent)
        app.shown = buffer
        app.built = built
        return app

    return make


@on_loop
async def test_picking_auto_says_what_and_why(session, plans):
    save_preferences(model=CLAUDE)
    plans.left["claude"] = 8
    app = session()
    await app.controller.model_commands.select("auto")

    assert app.controller.model == CODEX
    state = app.controller.session_state()
    assert state["auto"]["model"] == CODEX
    assert "passed over claude-opus-5-6 (8% left (5h), resets in" in state["auto"]["reason"]
    assert f"Auto picked {CODEX}" in app.shown.getvalue()
    # This session only.
    assert load_preferences().get("auto_model", "off") == "off"


@on_loop
async def test_a_model_overrides_auto_here_and_leaves_the_default(session):
    save_preferences(model=CLAUDE)
    app = session()
    commands = app.controller.model_commands
    await commands.select("auto --save")
    assert load_preferences()["auto_model"] == "on"
    assert load_preferences()["model"] == CLAUDE

    # The same model it is on already: still the user's own choice now.
    await commands.select(CLAUDE)
    assert app.controller.auto is None
    await commands.select("openai-codex:gpt-6.2-sol")
    assert app.controller.auto is None
    assert "new sessions still start on Auto" in app.shown.getvalue()
    assert default_startup_model() == "auto"
    await commands.select("auto")
    assert "New sessions start on Auto too." in app.shown.getvalue()

    await commands.select("openai-codex:gpt-6.2-sol --save")
    assert default_startup_model() == "openai-codex:gpt-6.2-sol"


@on_loop
async def test_saving_the_choice_in_use_does_not_pick_again(session, plans):
    save_preferences(model=CLAUDE)
    app = session()
    await app.controller.model_commands.select("auto")
    plans.left["claude"] = 1
    auto_model.forget_usage(CLAUDE)
    await app.controller.model_commands.select("--save")
    assert app.controller.model == CLAUDE
    assert default_startup_model() == "auto"


@on_loop
async def test_a_new_conversation_picks_again(session, plans):
    save_preferences(model=CLAUDE)
    app = session()
    await app.controller.model_commands.select("auto")
    assert app.controller.model == CLAUDE
    plans.left["claude"] = 3
    auto_model.forget_usage(CLAUDE)
    await app.controller.start_new("")
    assert app.controller.model == CODEX

    await app.controller.model_commands.select(CLAUDE)
    assert app.controller.start_new("") is None
    assert app.controller.model == CLAUDE
    assert app.controller.auto is None


@on_loop
async def test_a_session_starts_on_auto(session):
    app = session("auto")
    await app.controller.session_model.expand_auto()
    assert app.controller.model == CLAUDE
    assert app.controller.auto.model == CLAUDE


@on_loop
async def test_starting_without_a_subscription_uses_the_saved_model(session, monkeypatch):
    monkeypatch.setattr("pcode.models.active_providers", lambda current: set())
    save_preferences(model="openai:gpt-5", auto_model="on")
    app = session("auto")
    await app.controller.session_model.expand_auto()
    assert app.controller.model == "openai:gpt-5"
    assert app.controller.auto is None


@on_loop
async def test_status_lists_the_order_and_the_next_pick(session, plans):
    plans.left["claude"] = 8
    app = session()
    await app.controller.model_commands.auto("")
    shown = app.shown.getvalue()
    assert f"This session: {CLAUDE}, picked by you" in shown
    assert f"1. {CLAUDE}: 8% left (5h)" in shown
    assert f"2. {CODEX}: 90% left (5h)  <- picked next" in shown


@on_loop
async def test_order_and_off(session):
    save_preferences(model=CLAUDE)
    app = session()
    commands = app.controller.model_commands
    await commands.auto(f"order {CODEX} {CLAUDE}")
    assert load_preferences()["auto_model_order"] == f"{CODEX},{CLAUDE}"
    await commands.auto("use")
    assert app.controller.model == CODEX
    await commands.auto("off")
    assert (app.controller.model, app.controller.auto) == (CODEX, None)
    await commands.auto("order default")
    assert auto_model.custom_order() == []


@on_loop
async def test_the_picker_leads_with_auto(session, plans):
    app = session()
    offered = []

    async def choose(values, providers, current):
        offered.extend(values)

    app.choose_model = choose
    await app.controller.model_commands.select("")
    assert offered[0] == "auto"
    # A choice that needs one model, such as the advisor's, does not list it.
    offered.clear()
    await app.controller.model_commands.pick(None)
    assert "auto" not in offered


def test_the_pickers_row_says_what_it_would_choose():
    auto = AutoPick(CLAUDE, "Claude: 62% left (5h)").as_dict()
    row = model_items(["auto", CLAUDE], "auto", auto)[0]
    assert row.label == "Auto · picks by remaining budget"
    assert row.detail == f"Now {CLAUDE}. Claude: 62% left (5h)"
    assert row.marker == "current"


async def _failed_over(app):
    """The running turn moved to a backup whose agent is not built yet."""
    model = app.controller.session_model
    model.failed_over(model.generation, model.model, "grok:grok-4.7")
    return model


@on_loop
async def test_auto_off_during_a_failover_still_adopts_the_backup(session):
    save_preferences(model=CLAUDE)
    app = session()
    await app.controller.model_commands.select("auto")
    model = app.controller.session_model
    generation = model.generation
    await _failed_over(app)
    await app.controller.model_commands.auto("off")
    await model.adopt_failover(generation)
    assert not model.adopting
    assert app.built[-1] == "grok:grok-4.7"


@on_loop
async def test_a_plan_that_hit_its_limit_is_read_again(session, plans):
    save_preferences(model=CLAUDE)
    app = session()
    await app.controller.model_commands.select("auto")
    plans.left["claude"] = 0
    await _failed_over(app)
    deadline = time.monotonic() + 5
    while auto_model._load_usage()["claude"]["tried"] and time.monotonic() < deadline:
        await asyncio.sleep(0.01)
    await app.controller.start_new("")
    assert app.controller.model == CODEX
    after = app.shown.getvalue().rpartition("New conversation")[2]
    assert "Continuing" not in after


@on_loop
async def test_conductor_refuses_auto(session):
    save_preferences(model=CLAUDE)
    app = session()
    app.controller.conductor_mode = True
    with pytest.raises(ValueError, match="single model"):
        await app.controller.model_commands.auto("use")


def test_setting_a_team_turns_auto_off():
    save_preferences(model=CLAUDE, auto_model="on")
    configure(["set", "team", "duo"])
    assert default_startup_model() == "team:duo"
