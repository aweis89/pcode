"""`pcode.schedules`: rules, the timetable, the store, and one run end to end."""

import asyncio
import json
import os
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

import pytest
from test_session_host import Script, start_host, stop_host, until
from test_session_host import host_dir as host_dir

from pcode import schedule_runner, schedules
from pcode.schedules import (
    ScheduleError,
    ScheduleStore,
    advance,
    begin,
    format_schedule,
    next_run,
    parse_rule,
    parse_schedule,
    parse_stamp,
)

FIXTURE = json.loads((Path(__file__).parent / "data" / "schedule_cases.json").read_text("utf-8"))
NEW_YORK = ZoneInfo("America/New_York")


def utc(*parts) -> datetime:
    return datetime(*parts, tzinfo=timezone.utc)


NOW = utc(2026, 12, 6, 15, 0)  # Sunday 10:00 in New York


@pytest.fixture
def store(tmp_path):
    return ScheduleStore(tmp_path / "project", root=tmp_path / "schedules")


def add(store, rule="every 1h", **fields):
    fields.setdefault("timezone_name", "America/New_York")
    return store.create("Job", "do the thing", rule, now=NOW, **fields)


# The file format, shared with Pcode.app


@pytest.mark.parametrize("case", FIXTURE["parse_cases"], ids=lambda case: case["name"])
def test_parse_and_format_match_the_shared_fixture(case):
    schedule = parse_schedule(case["markdown"], fallback_id=case["fallback_id"])
    data = schedule.to_dict()
    assert {key: data[key] for key in case["expected"]} == case["expected"]
    assert format_schedule(schedule) == case["canonical"]
    assert parse_schedule(case["canonical"]) == schedule


@pytest.mark.parametrize("case", FIXTURE["invalid_cases"], ids=lambda case: case["name"])
def test_invalid_files_are_rejected(case):
    with pytest.raises(ScheduleError.__mro__[1]):
        parse_schedule(case["markdown"])


# Rules


@pytest.mark.parametrize(
    ("text", "canonical"),
    [
        ("every 30m", "every 30m"),
        ("Every 2 hours", "every 2h"),
        ("every 120 minutes", "every 2h"),
        ("every 1 day", "every 1d"),
        ("daily at 9:00", "daily 09:00"),
        ("every day at 5pm", "daily 17:00"),
        ("daily 12am", "daily 00:00"),
        ("weekly on fri,mon at 09:30", "weekly mon,fri 09:30"),
        ("weekly mon-fri 8", "weekly mon,tue,wed,thu,fri 08:00"),
        ("every weekday at 07:15", "weekly mon,tue,wed,thu,fri 07:15"),
        ("weekly sat-mon 10:00", "weekly mon,sat,sun 10:00"),
        ("once at 2026-12-07T09:00", "once 2026-12-07T09:00"),
        ("once 2026-12-07 09:00", "once 2026-12-07T09:00"),
        ("2026-12-07T09:00:30", "once 2026-12-07T09:00"),
        ("2026-12-07T14:00:00Z", "once 2026-12-07T09:00"),
        ("in 20m", "once 2026-12-06T10:21"),
    ],
)
def test_rules_are_read_leniently_and_stored_canonically(text, canonical):
    rule = parse_rule(text, now=NOW, tz=NEW_YORK)
    assert rule.text() == canonical
    assert parse_rule(canonical) == rule


@pytest.mark.parametrize(
    "text", ["", "every 2m", "every", "every 0h", "daily 25:00", "weekly funday 9:00", "soon"]
)
def test_bad_rules_say_why(text):
    with pytest.raises(ScheduleError):
        parse_rule(text)


def test_every_stays_on_its_grid_and_many_missed_slots_are_one_run():
    rule = parse_rule("every 1h")
    assert next_run(rule, NEW_YORK, NOW) == NOW + timedelta(hours=1)
    anchor = utc(2026, 12, 4, 9, 20)  # A weekend asleep.
    assert next_run(rule, NEW_YORK, NOW, anchor) == utc(2026, 12, 6, 15, 20)
    assert next_run(rule, NEW_YORK, anchor, anchor) == utc(2026, 12, 4, 10, 20)


def test_daily_and_weekly_use_local_time():
    daily = parse_rule("daily 09:00")
    assert next_run(daily, NEW_YORK, NOW) == utc(2026, 12, 7, 14, 0)
    assert next_run(daily, NEW_YORK, utc(2026, 12, 6, 13, 59)) == utc(2026, 12, 6, 14, 0)
    weekly = parse_rule("weekly wed 09:00")
    assert next_run(weekly, NEW_YORK, NOW) == utc(2026, 12, 9, 14, 0)
    assert next_run(weekly, NEW_YORK, utc(2026, 12, 9, 14, 0)) == utc(2026, 12, 16, 14, 0)


def test_daylight_saving_never_runs_twice_or_not_at_all():
    rule = parse_rule("daily 02:30")
    # Spring forward (2026-03-08): 02:30 does not exist, so it runs just after the gap.
    spring = next_run(rule, NEW_YORK, utc(2026, 3, 8, 5, 0))
    assert spring == utc(2026, 3, 8, 7, 30)
    assert next_run(rule, NEW_YORK, spring) == utc(2026, 3, 9, 6, 30)
    # Fall back (2026-11-01): 01:30 happens twice and runs at the first only.
    rule = parse_rule("daily 01:30")
    autumn = next_run(rule, NEW_YORK, utc(2026, 11, 1, 4, 0))
    assert autumn == utc(2026, 11, 1, 5, 30)
    assert next_run(rule, NEW_YORK, autumn) == utc(2026, 11, 2, 6, 30)


# The timetable


def test_a_due_run_moves_the_timetable_on_before_it_runs(store):
    schedule = add(store)
    assert schedule.next_run == "2026-12-06T16:00:00Z"
    late = NOW + timedelta(hours=50)
    started, go = begin(schedule, late)
    assert go and started.last_status == "running" and started.run_count == 1
    assert parse_stamp(started.next_run) == utc(2026, 12, 8, 18, 0)


def test_a_one_shot_runs_once_and_a_very_late_one_is_missed(store):
    schedule = add(store, "once 2026-12-06T11:00")
    assert schedule.next_run == "2026-12-06T16:00:00Z"
    started, go = begin(schedule, NOW + timedelta(hours=2))
    assert go and not started.enabled and started.next_run == ""
    missed, go = begin(schedule, NOW + timedelta(hours=8))
    assert not go and missed.last_status == "missed" and not missed.enabled


def test_max_runs_and_an_end_date_stop_a_schedule(store):
    schedule = add(store, max_runs=2)
    first, _ = begin(schedule, NOW + timedelta(hours=1))
    assert first.enabled
    second, go = begin(first, NOW + timedelta(hours=2))
    assert go and not second.enabled

    ending = add(store, expires_at="2026-12-06")
    assert ending.expires_at == "2026-12-07T04:59:00Z"
    assert advance(ending, utc(2026, 12, 7, 4, 30)).enabled is False
    expired, go = begin(ending, utc(2026, 12, 8))
    assert not go and expired.last_status == "expired"


def test_a_manual_run_leaves_the_timetable_alone(store):
    schedule = add(store)
    started, go = begin(schedule, NOW, manual=True)
    assert go and started.next_run == schedule.next_run and started.run_count == 0


# The store


def test_create_update_pause_resume_delete(store):
    schedule = add(store, "daily 09:00", model="test")
    assert store.list() == [schedule]
    assert store.get(schedule.id[:4]) == schedule
    assert (store.directory / ".project").read_text().strip() == store.project_str

    later = NOW + timedelta(days=3)
    paused = store.update(schedule.id, enabled=False, now=later)
    assert not paused.enabled and paused.next_run == ""
    resumed = store.update(schedule.id, enabled=True, now=later)
    assert resumed.next_run == "2026-12-10T14:00:00Z"
    changed = store.update(schedule.id, rule="every 6h", title="Renamed", now=later)
    assert (changed.rule, changed.title) == ("every 6h", "Renamed")
    assert parse_stamp(changed.next_run) == later + timedelta(hours=6)
    assert changed.model == "test"

    store.delete(schedule.id)
    assert store.list() == []
    with pytest.raises(schedules.ScheduleNotFoundError):
        store.get(schedule.id)


def test_create_rejects_a_past_time_and_an_empty_prompt(store):
    with pytest.raises(ScheduleError, match="already past"):
        add(store, "once 2026-12-01T09:00")
    with pytest.raises(ScheduleError, match="prompt"):
        store.create("x", "  ", "every 1h")
    with pytest.raises(ScheduleError, match="end date"):
        add(store, "daily 09:00", expires_at="2026-12-05")


def test_a_claim_is_exclusive_until_its_holder_is_gone(store):
    schedule = add(store)
    assert store.claim(schedule.id)
    assert store.claim_holder(schedule.id) == os.getpid()
    assert not store.claim(schedule.id)
    # A dead holder's claim is stale.
    store._claim_path(schedule.id).write_text(json.dumps({"pid": 2**22 + 12345}))
    assert store.claim_holder(schedule.id) == 0
    assert store.claim(schedule.id)
    store.release_claim(schedule.id)
    assert store.claim(schedule.id)


def test_record_keeps_recent_runs_newest_first(store):
    schedule = add(store)
    for index in range(schedules.RUNS_KEPT + 3):
        store.record(schedule.id, ran_session=f"s{index}")
    store.record(schedule.id, ran_session="s5")
    saved = store.get(schedule.id)
    assert saved.last_session_id == "s5" and saved.runs[:2] == ("s5", f"s{schedules.RUNS_KEPT + 2}")
    assert len(saved.runs) == schedules.RUNS_KEPT
    store.delete(schedule.id)
    assert store.record(schedule.id, last_status="completed") is None


# The CLI


def test_cli_round_trip(store, monkeypatch, capsys):
    monkeypatch.setenv("PCODE_SCHEDULE_DIR", str(store.root))
    monkeypatch.setenv("TZ", "America/New_York")
    project = ["-C", str(store.project)]
    store.project.mkdir()

    def run(*argv) -> str:
        assert schedules.main([*argv, *project]) == 0
        return capsys.readouterr().out

    added = json.loads(run("add", "Nightly", "--rule", "daily at 9", "-p", "check CI", "--json"))
    assert (added["rule"], added["title"], added["timezone"]) == (
        "daily 09:00",
        "Nightly",
        "America/New_York",
    )
    assert added["project"] == store.project_str and added["next_run_local"]
    run("update", added["id"], "--no-worktree", "--max-runs", "3", "--model", "test")
    shown = json.loads(run("show", added["id"], "--json"))
    assert (shown["worktree"], shown["max_runs"], shown["model"]) == (False, 3, "test")
    assert "paused" in run("pause", added["id"])
    assert json.loads(run("list", "--json"))[0]["enabled"] is False
    assert json.loads(run("list", "--all", "--json"))[0]["id"] == added["id"]
    run("resume", added["id"])
    assert "Deleted" in run("delete", added["id"])
    assert run("list") == "No schedules.\n"

    assert schedules.main(["add", "--rule", "every 1m", "-p", "x", *project]) == 1
    assert "shortest interval" in capsys.readouterr().err


def test_run_due_starts_only_what_is_due_and_settles_a_dead_run(store, monkeypatch):
    spawned = []
    monkeypatch.setattr(schedules, "spawn_run", lambda store, id, due: spawned.append((id, due)))
    due, later, paused = add(store), add(store, "every 3h"), add(store)
    store.update(paused.id, enabled=False)
    store.record(later.id, last_status="running")
    started = schedules.run_due([store], NOW + timedelta(hours=2))
    assert spawned == [(due.id, True)] and [item["id"] for item in started] == [due.id]
    assert store.get(later.id).last_status == "failed"


# One run, against a real host


def run_with(store, schedule, host, monkeypatch, **options) -> str:
    async def session(*_args):
        return host.entry

    monkeypatch.setattr(schedule_runner, "_new_session", session)
    monkeypatch.setattr(schedule_runner, "_existing_session", session)
    monkeypatch.setattr(schedule_runner, "POLL_SECONDS", 0.02)
    return schedule_runner.run(store, schedule.id, **options)


def test_a_due_run_sends_the_prompt_and_records_how_it_ended(store, host_dir, monkeypatch):
    schedule = add(store)

    async def run():
        host = await start_host("aaaa1111", store.project.parent, Script())
        try:
            due = NOW + timedelta(hours=1)
            assert await run_with(store, schedule, host, monkeypatch, due=True, now=NOW) == ""
            status = await run_with(store, schedule, host, monkeypatch, due=True, now=due)
            assert status == "completed"
            assert host.entry.title == "do the thing"
            # Nobody was attached, so the result is left unread for Pcode.app.
            assert host.entry.unseen
        finally:
            await stop_host(host)

    asyncio.run(run())
    saved = store.get(schedule.id)
    assert (saved.last_status, saved.run_count, saved.last_error) == ("completed", 1, "")
    assert saved.next_run == "2026-12-06T17:00:00Z"
    assert not store.claim_holder(schedule.id)


def test_a_failed_turn_and_a_timeout_are_reported(store, host_dir, monkeypatch):
    failing = store.create("Fails", "fail at once", "every 1h", now=NOW)
    hanging = store.create("Hangs", "hang forever", "every 1h", now=NOW, max_minutes=1)
    monkeypatch.setattr(schedule_runner, "MINUTE", 0.3)

    async def run():
        host = await start_host("aaaa1111", store.project.parent, Script())
        try:
            assert await run_with(store, failing, host, monkeypatch, due=False) == "failed"
            assert await run_with(store, hanging, host, monkeypatch, due=False) == "timeout"
            await until(lambda: host.entry.state == "idle")
        finally:
            await stop_host(host)

    asyncio.run(run())
    assert store.get(hanging.id).last_error == "Stopped after 1 minutes."
    assert store.get(failing.id).run_count == 0  # "Run now" does not count as a slot.


def test_an_overlapping_run_is_skipped_and_the_timetable_still_moves(store, monkeypatch):
    schedule = add(store)
    assert store.claim(schedule.id)  # The last run is still going (this process).
    due = NOW + timedelta(hours=1)
    assert asyncio.run(schedule_runner.run(store, schedule.id, due=True, now=due)) == "skipped"
    assert store.get(schedule.id).next_run == "2026-12-06T17:00:00Z"
    with pytest.raises(ScheduleError, match="already running"):
        asyncio.run(schedule_runner.run(store, schedule.id, due=False, now=due))


def test_a_run_that_cannot_start_fails_and_a_dead_target_disables(store, monkeypatch):
    schedule = add(store)

    async def gone(*_args):
        raise schedule_runner.RunFailed("Session x no longer exists.", disable=True)

    monkeypatch.setattr(schedule_runner, "_new_session", gone)
    due = NOW + timedelta(hours=1)
    assert asyncio.run(schedule_runner.run(store, schedule.id, due=True, now=due)) == "failed"
    saved = store.get(schedule.id)
    assert (saved.enabled, saved.next_run, saved.last_error) == (
        False,
        "",
        "Session x no longer exists.",
    )
    assert not store.claim_holder(schedule.id)


def test_an_untrusted_project_is_never_run(store, monkeypatch):
    store.project.mkdir()
    (store.project / ".pcode").mkdir()
    (store.project / ".pcode" / "worktree-setup").write_text("#!/bin/sh\n")
    monkeypatch.setattr("pcode.project_trust.is_trusted", lambda workspace: False)
    monkeypatch.setattr("pcode.profiles.apply_profile_env", lambda workspace: None)
    schedule = replace(add(store), model="test")
    with pytest.raises(schedule_runner.RunFailed, match="not trusted"):
        asyncio.run(schedule_runner._new_session(store, schedule))


# The agent tools


def schedule_tools(workspace, monkeypatch, tmp_path, **options):
    from types import SimpleNamespace

    from pcode.ext import ExtensionAPI
    from pcode.extensions import schedules as extension

    monkeypatch.setenv("PCODE_SCHEDULE_DIR", str(tmp_path / "schedules"))
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(tmp_path / "events"))
    notes = []
    ui = SimpleNamespace(notify=lambda text, level: notes.append(text))
    api = ExtensionAPI("schedules", workspace, ui, session_dir=tmp_path / "sessions", **options)
    extension.setup(api)
    tools = {
        tool.name: tool.function
        for capability in api.capabilities()
        for tool in getattr(capability, "wrapped", capability).tools
    }
    return tools, notes


def test_agent_tools_create_list_update_delete(tmp_path, monkeypatch):
    from types import SimpleNamespace

    project = tmp_path / "project"
    project.mkdir()
    tools, notes = schedule_tools(project, monkeypatch, tmp_path)
    ctx = SimpleNamespace(conversation_id="sess1234")

    created = asyncio.run(
        tools["schedule_create"](
            ctx, "check CI", "daily at 9", session="self", model="test:model+low", max_runs=3
        )
    )
    assert created["rule"] == "daily 09:00" and created["next_run_local"]
    assert (created["created_by"], created["session_id"]) == ("sess1234", "sess1234")
    assert (created["model"], created["effort"], created["max_runs"]) == ("test:model", "low", 3)
    assert notes and "check CI" in notes[0]

    listed = asyncio.run(tools["schedule_list"](ctx))["schedules"]
    assert [item["id"] for item in listed] == [created["id"]]
    paused = asyncio.run(tools["schedule_update"](ctx, created["id"], enabled=False, model=""))
    assert paused["enabled"] is False and "model" not in paused
    assert asyncio.run(tools["schedule_delete"](ctx, created["id"]))["deleted"] == created["id"]

    from pydantic_ai import ModelRetry

    with pytest.raises(ModelRetry, match="shortest interval"):
        asyncio.run(tools["schedule_create"](ctx, "x", "every 1m"))
    for _ in range(schedules.MAX_AGENT_SCHEDULES):
        asyncio.run(tools["schedule_create"](ctx, "x", "every 1h"))
    with pytest.raises(ModelRetry, match="agent-created"):
        asyncio.run(tools["schedule_create"](ctx, "x", "every 1h"))


def test_agent_tools_are_withheld_where_a_schedule_must_not_be_left_behind(tmp_path, monkeypatch):
    project = tmp_path / "project"
    project.mkdir()
    assert schedule_tools(project, monkeypatch, tmp_path)[0]
    assert not schedule_tools(project, monkeypatch, tmp_path, is_worker=True)[0]
    monkeypatch.setenv(schedules.RUN_ENV, "abc")  # A session a schedule started.
    assert not schedule_tools(project, monkeypatch, tmp_path)[0]


def test_an_unreadable_rule_is_listed_and_stops_ticking(store):
    schedule = add(store)
    store.save(replace(schedule, rule="whenever", timezone="Mars/Olympus"))
    assert store.get(schedule.id).to_dict()["rule_description"] == "whenever"
    due = NOW + timedelta(hours=1)
    assert asyncio.run(schedule_runner.run(store, schedule.id, due=True, now=due)) == "failed"
    saved = store.get(schedule.id)
    assert not saved.enabled and "whenever" in saved.last_error


def test_the_host_a_run_starts_is_marked_and_this_process_is_not(monkeypatch):
    seen = []

    def spawn_host(**_spawn):
        seen.append(os.environ.get(schedules.RUN_ENV))
        raise OSError("no host in this test")

    monkeypatch.delenv(schedules.RUN_ENV, raising=False)
    monkeypatch.setattr("pcode.remote.spawn_host", spawn_host)
    with pytest.raises(OSError):
        asyncio.run(schedule_runner._boot(model="test"))
    assert seen == ["1"] and schedules.RUN_ENV not in os.environ
