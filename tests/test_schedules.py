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
def store(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_NOTIFICATION_DIR", str(tmp_path / "notifications"))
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
    assert ending.expires_at == "2026-12-07T04:59:59Z"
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


def test_scheduled_turn_cannot_mutate_schedules_on_an_interactive_host(tmp_path, monkeypatch):
    from types import SimpleNamespace

    from pydantic_ai.exceptions import ToolFailed

    monkeypatch.delenv(schedules.RUN_ENV, raising=False)
    tools, _ = schedule_tools(tmp_path, monkeypatch, tmp_path)
    ctx = SimpleNamespace(conversation_id="sess1234", metadata={})
    created = asyncio.run(tools["schedule_create"](ctx, "check CI", "daily 9"))
    id = created["id"]
    asyncio.run(tools["schedule_update"](ctx, id, enabled=False))
    ctx.metadata["pcode_source"] = "schedule"
    with pytest.raises(ToolFailed, match="Scheduled turns"):
        asyncio.run(tools["schedule_create"](ctx, "keep checking", "every 1h"))
    with pytest.raises(ToolFailed, match="Scheduled turns"):
        asyncio.run(tools["schedule_update"](ctx, id, enabled=True))
    with pytest.raises(ToolFailed, match="Scheduled turns"):
        asyncio.run(tools["schedule_delete"](ctx, id))
    (saved,) = asyncio.run(tools["schedule_list"](ctx))["schedules"]
    assert saved["id"] == id and not saved["enabled"]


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


def test_rule_parser_spaces_after_commas_weekends_and_dst_fallback():
    assert parse_rule("weekly mon, wed, fri 09:00").text() == "weekly mon,wed,fri 09:00"
    assert parse_rule("every weekend at 9").text() == "weekly sat,sun 09:00"

    # 2026-11-01 01:20 EST (fold=1, UTC-5 = 06:20Z) in America/New_York
    ambiguous = utc(2026, 11, 1, 6, 20)
    rule = parse_rule("in 20m", now=ambiguous, tz=NEW_YORK)
    assert rule.text() == "once 2026-11-01T01:41"
    # next_run picks fold=1 (06:41Z), not the already-past fold=0 (05:41Z).
    due = next_run(rule, NEW_YORK, ambiguous)
    assert due == utc(2026, 11, 1, 6, 41)
    # Once it has run, advance() disables it rather than scheduling a second pass.
    ran = replace(
        schedules.Schedule(
            id="aaaaaaaa",
            title="t",
            rule="once 2026-11-01T01:40",
            timezone="America/New_York",
            next_run="2026-11-01T05:40:00Z",
            run_count=1,
        )
    )
    assert not advance(ran, utc(2026, 11, 1, 5, 40)).enabled


def test_revise_expiry_clamping_and_bare_date_end_of_day(store):
    # A weekly schedule whose next run is 2 days away accepts an end date 3 days out.
    schedule = store.create("Weekly", "do it", "every 7d", now=NOW, timezone_name="UTC")
    schedule = store.save(replace(schedule, next_run="2026-12-08T15:00:00Z"))
    updated = store.update(schedule.id, expires_at="2026-12-09", now=NOW)
    assert updated.expires_at == "2026-12-09T23:59:59Z"
    assert updated.next_run == "2026-12-08T15:00:00Z"

    # Bare end date includes a 23:59 run ticking at 23:59:01.
    late = store.create(
        "Late", "do it", "daily 23:59", now=NOW, timezone_name="UTC", expires_at="2026-12-06"
    )
    started, go = begin(late, utc(2026, 12, 6, 23, 59, 1))
    assert go and started.last_status == "running"

    # Whitespace clears expires_at; negative limits clamp to 0.
    cleared = store.update(late.id, expires_at="   ", max_runs=-5, max_minutes=-10, now=NOW)
    assert (cleared.expires_at, cleared.max_runs, cleared.max_minutes) == ("", 0, 0)


def test_known_projects_skips_empty_and_corrupt_markers(tmp_path):
    root = tmp_path / "schedules"
    (root / "a").mkdir(parents=True)
    (root / "a" / ".project").write_text("  \n", encoding="utf-8")
    (root / "b").mkdir()
    (root / "b" / ".project").write_bytes(b"\xff\xfe")
    (root / "c").mkdir()
    (root / "c" / ".project").write_text("/tmp/valid\n", encoding="utf-8")
    assert schedules.known_projects(root) == [Path("/tmp/valid")]


def test_claim_release_checks_owner_and_run_due_rechecks_completed(store, monkeypatch):
    schedule = add(store)
    assert store.claim(schedule.id)
    # Overwrite the claim file with a different PID: release_claim must not unlink it.
    claim_path = store._claim_path(schedule.id)
    claim_path.write_text(json.dumps({"pid": 999999999, "created": 0}), encoding="utf-8")
    store.release_claim(schedule.id)
    assert claim_path.exists()

    # Simulate a run completing between list() and claim(): run_due must not mark it failed.
    stale = replace(schedule, last_status="running")
    store.save(replace(schedule, last_status="completed"))
    monkeypatch.setattr(store, "list", lambda: [stale])
    schedules.run_due([store], NOW)
    assert store._read_exact(schedule.id).last_status == "completed"


def test_skip_due_does_not_unpause_and_disables_unreadable_rule(store):
    schedule = add(store)
    due = NOW + timedelta(hours=1)
    store.update(schedule.id, enabled=False)
    assert store.skip_due(schedule.id, due) is None
    assert not store.get(schedule.id).enabled

    bad = add(store)
    store.save(replace(bad, rule="nonsense"))
    store.skip_due(bad.id, due)
    saved = store.get(bad.id)
    assert not saved.enabled and saved.last_status == "failed"


def test_spawn_run_handles_deleted_project_directory(tmp_path, monkeypatch):
    gone = tmp_path / "deleted-project"
    gone.mkdir()
    store = ScheduleStore(gone, root=tmp_path / "schedules")
    schedule = add(store)
    gone.rmdir()
    seen = {}

    def fake_popen(argv, **kwargs):
        seen["cwd"] = kwargs["cwd"]
        return object()

    monkeypatch.setattr(schedules.subprocess, "Popen", fake_popen)
    schedules.spawn_run(store, schedule.id, due=True)
    assert seen["cwd"] == store.directory


def test_existing_session_prefix_trust_and_sandbox(store, monkeypatch, tmp_path):
    from types import SimpleNamespace

    # Prefix match on a live host.
    host = SimpleNamespace(id="h1", session_id="abcdef123456")
    monkeypatch.setattr("pcode.host_protocol.list_hosts", lambda: [host])
    sched = add(store, session_id="abcdef")
    assert asyncio.run(schedule_runner._existing_session(sched)) is host

    # Stopped session: checks trust and passes sandbox=True to _boot.
    monkeypatch.setattr("pcode.host_protocol.list_hosts", lambda: [])
    workspace = tmp_path / "proj"
    workspace.mkdir()
    info = SimpleNamespace(
        id="abcdef123456", workspace=str(workspace), model="test:m", forked_from=""
    )
    monkeypatch.setattr("pcode.sessions.resolve_session", lambda _sid, _dir: tmp_path / "s.jsonl")
    monkeypatch.setattr("pcode.sessions.read_info", lambda _p: info)
    monkeypatch.setattr("pcode.sessions.is_open", lambda _p: False)
    monkeypatch.setattr("pcode.project_trust.project_code", lambda _w: ["ext.py"])
    monkeypatch.setattr("pcode.project_trust.is_trusted", lambda _w: False)
    sched_sb = add(store, session_id="abcdef", sandbox=True)
    with pytest.raises(schedule_runner.RunFailed, match="not trusted"):
        asyncio.run(schedule_runner._existing_session(sched_sb))

    monkeypatch.setattr("pcode.project_trust.is_trusted", lambda _w: True)
    booted = {}

    async def fake_boot(**kwargs):
        booted.update(kwargs)
        return host

    monkeypatch.setattr(schedule_runner, "_boot", fake_boot)
    assert asyncio.run(schedule_runner._existing_session(sched_sb)) is host
    assert booted["sandbox"] is True and booted["resume"] == "abcdef123456"


def test_pre_session_failure_publishes_notification(store, tmp_path):
    # Deleted project directory fails before a session exists and emits a notification.
    schedule = add(store)
    status = asyncio.run(schedule_runner.run(store, schedule.id, due=False))
    assert status == "failed"
    events = list((tmp_path / "notifications").glob("*.json"))
    assert events
    payload = json.loads(events[0].read_text(encoding="utf-8"))
    assert payload["kind"] == "incomplete" and "Job" in payload["message"]


def test_agent_tool_guardrails_cross_project_cap_effort_and_user_edits(tmp_path, monkeypatch):
    from types import SimpleNamespace

    from pydantic_ai import ModelRetry

    proj_a = tmp_path / "proj_a"
    proj_b = tmp_path / "proj_b"
    proj_a.mkdir()
    proj_b.mkdir()
    tools, notes = schedule_tools(proj_a, monkeypatch, tmp_path)
    ctx = SimpleNamespace(conversation_id="sess1234")

    # Regular session cannot target another project.
    with pytest.raises(ModelRetry, match="Only the Conductor"):
        asyncio.run(tools["schedule_create"](ctx, "x", "every 1h", project=str(proj_b)))

    # "+effort" updates effort without clearing model.
    created = asyncio.run(tools["schedule_create"](ctx, "x", "every 1h", model="test:m+low"))
    updated = asyncio.run(tools["schedule_update"](ctx, created["id"], model="+high"))
    assert (updated["model"], updated["effort"]) == ("test:m", "high")

    # Cap cannot be bypassed by pausing and re-enabling.
    asyncio.run(tools["schedule_update"](ctx, created["id"], enabled=False))
    for _ in range(schedules.MAX_AGENT_SCHEDULES):
        asyncio.run(tools["schedule_create"](ctx, "y", "every 1h"))
    with pytest.raises(ModelRetry, match="agent-created"):
        asyncio.run(tools["schedule_update"](ctx, created["id"], enabled=True))

    # User-created schedule: cannot turn off sandbox, and edits notify the user.
    store_a = ScheduleStore(proj_a, root=tmp_path / "schedules")
    user_sched = store_a.create("User job", "check", "every 1h", sandbox=True, created_by="user")
    with pytest.raises(ModelRetry, match="shell sandbox"):
        asyncio.run(tools["schedule_update"](ctx, user_sched.id, sandbox=False))
    before_notes = len(notes)
    asyncio.run(tools["schedule_update"](ctx, user_sched.id, title="User job 2"))
    assert len(notes) == before_notes + 1 and "User job 2" in notes[-1]

    # Conductor can list and delete schedules for a deleted project directory.
    conductor_dir = tmp_path / "conductor"
    conductor_dir.mkdir()
    monkeypatch.setattr(
        "pcode.conductor_tools.conductor_state_dir", lambda create=False: conductor_dir
    )
    gone = tmp_path / "gone"
    gone.mkdir()
    gone_store = ScheduleStore(gone, root=tmp_path / "schedules")
    orphan = gone_store.create("Orphan", "hi", "every 1h")
    gone.rmdir()
    ctools, _ = schedule_tools(conductor_dir, monkeypatch, tmp_path)
    listed = asyncio.run(ctools["schedule_list"](ctx, project=str(gone)))["schedules"]
    assert [item["id"] for item in listed] == [orphan.id]
    deleted = asyncio.run(ctools["schedule_delete"](ctx, orphan.id, project=str(gone)))
    assert deleted["deleted"] == orphan.id
