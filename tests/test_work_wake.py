"""Durable one-shot waits, through the same runner the app's ticker starts."""

import asyncio
from datetime import timedelta

import pytest
from test_session_host import Script, start_host, stop_host, until
from test_session_host import host_dir as host_dir

from pcode import gateway, schedule_runner, schedules, work_wake
from pcode.host_protocol import HostEntry
from pcode.schedules import ScheduleError, ScheduleStore, parse_stamp
from pcode.work_items import WorkStore
from pcode.work_wake import signal, wait

SESSION = "abcd1234"


@pytest.fixture
def project(tmp_path, monkeypatch, host_dir):
    for name in ("TASK", "SCHEDULE", "SESSION", "NOTIFICATION"):
        monkeypatch.setenv(f"PCODE_{name}_DIR", str(tmp_path / name))
    monkeypatch.delenv(schedules.RUN_ENV, raising=False)
    monkeypatch.setattr(schedule_runner, "POLL_SECONDS", 0.01)
    path = tmp_path / "project"
    path.mkdir()
    return path


@pytest.fixture
def item(project):
    return WorkStore(project).create(SESSION, "investigation", "Review data")


def test_signal_and_timer_share_one_claim_on_a_real_busy_host(project, monkeypatch):
    followers = []
    monkeypatch.setattr(schedules, "spawn_run", lambda store, id, due: followers.append((id, due)))
    work = WorkStore(project)
    timers = ScheduleStore(project)

    async def run():
        script = Script()
        host = await start_host("aaaa1111", project, script)
        try:
            await gateway.send_nowait(host.entry, "hang while checking")
            await until(lambda: host.entry.session_id and script.requests)
            sid = host.entry.session_id
            item = work.create(sid, "investigation", "Review data")
            key = "$(not-a-command)"
            token = wait(project, sid, item.id, "an external result", "2h", key).wake_token
            timer = timers.get(token)
            assert timer.parsed_rule().kind == "once" and timer.max_runs == 1
            assert not schedules.run_due([timers])
            assert not signal(project, "other")
            assert signal(project, key) == 1
            assert not signal(project, key)
            assert followers == [(token, True)]
            assert schedules.run_due([timers])[0]["id"] == token
            assert followers == [(token, True)] * 2
            original = gateway.send_nowait
            sent = []

            async def send(entry, text, **kwargs):
                sent.append((entry.session_id, text, kwargs))
                assert work.get(sid, item.id).status == "active"
                return await original(entry, text, **kwargs)

            monkeypatch.setattr(gateway, "send_nowait", send)
            first = asyncio.create_task(schedule_runner.run(timers, token, due=True))
            await until(lambda: timers.claim_holder(token))
            assert not sent
            assert work.get(sid, item.id).status == "waiting"
            assert await schedule_runner.run(timers, token, due=True) == ""
            script.release("hang while checking")
            assert await asyncio.wait_for(first, timeout=10) == "completed"
            assert not signal(project, key)
            assert not await schedule_runner.run(timers, token, due=True)
            ((target, prompt, options),) = sent
            assert target == sid and item.id in prompt and key not in prompt
            assert options["mode"] == "queue" and options["source"] == "schedule"
            assert timers.get(token).run_count == 1
        finally:
            script.release("hang while checking")
            await stop_host(host)

    asyncio.run(run())


@pytest.mark.parametrize("change", ["replace", "complete", "update"])
def test_stale_follower_cannot_wake_an_invalidated_item(project, item, monkeypatch, change):
    timers = ScheduleStore(project)
    work = WorkStore(project)
    old = wait(project, SESSION, item.id, "answer", "15m", "old")
    stale = timers.get(old.wake_token)
    if change == "replace":
        new = wait(project, SESSION, item.id, "revised answer", "1d", "new")
    elif change == "complete":
        new = work.complete(SESSION, item.id, "Finished")
    else:
        new = work.update(SESSION, item.id, "Working", "Changed plan")
    assert not timers.path(stale.id).exists()
    assert not signal(project, "old")
    timers.save(stale)  # Even if best-effort cancellation lost a race.
    monkeypatch.setattr(schedule_runner, "_find_running_session", lambda *_: pytest.fail("booted"))
    due = parse_stamp(stale.next_run)
    assert asyncio.run(schedule_runner.run(timers, stale.id, due=True, now=due)) == "skipped"
    assert work.get(SESSION, item.id) == new


def test_invalidated_while_waiting_for_idle(project, item, monkeypatch):
    timers = ScheduleStore(project)
    work = WorkStore(project)
    token = wait(project, SESSION, item.id, "data", "1h").wake_token
    entry = HostEntry("host", 1, "test", str(project), session_id=SESSION, state="working")
    monkeypatch.setattr("pcode.host_protocol.list_hosts", lambda: [entry])
    monkeypatch.setattr(schedule_runner, "_find", lambda _: entry)
    monkeypatch.setattr(gateway, "send_nowait", lambda *_a, **_kw: pytest.fail("sent"))

    async def finish(*_args):
        work.complete(SESSION, item.id, "Got it")
        entry.state = "idle"

    monkeypatch.setattr(schedule_runner, "_wait_idle", finish)
    due = parse_stamp(timers.get(token).next_run)
    assert asyncio.run(schedule_runner.run(timers, token, due=True, now=due)) == "skipped"
    assert work.get(SESSION, item.id).status == "done"


def test_manual_dispatch_or_retarget_is_not_allowed(project, item):
    timers = ScheduleStore(project)
    token = wait(project, SESSION, item.id, "data", "15m").wake_token
    with pytest.raises(ScheduleError, match="timer or event"):
        asyncio.run(schedule_runner.run(timers, token, due=False))
    with pytest.raises(ScheduleError, match="Replace"):
        timers.update(token, session_id="other")
    assert timers.get(token).enabled
    timers.delete(token)
    assert WorkStore(project).get(SESSION, item.id).status == "active"


@pytest.mark.parametrize("problem", ["gone", "prefix", "project", "untrusted", "late", "crash"])
def test_failure_does_not_leave_a_phantom_wait_or_dispatch(project, item, monkeypatch, problem):
    timers = ScheduleStore(project)
    token = wait(project, SESSION, item.id, "data", "15m").wake_token
    due = parse_stamp(timers.get(token).next_run)
    entry = HostEntry("host", 1, "test", str(project), session_id=SESSION, state="idle")
    monkeypatch.setattr(gateway, "send_nowait", lambda *_a, **_kw: pytest.fail("sent"))
    monkeypatch.setattr(schedule_runner, "_boot", lambda **_kw: pytest.fail("started host"))
    monkeypatch.setattr(
        "pcode.host_protocol.list_hosts", lambda: [] if problem == "gone" else [entry]
    )
    monkeypatch.setattr(schedule_runner, "_find", lambda _: entry)
    if problem == "prefix":
        entry.session_id += "ffff"
    elif problem == "project":
        entry.workspace = str(project.parent)
    elif problem == "untrusted":
        monkeypatch.setattr("pcode.project_trust.project_code", lambda _: ["extension"])
        monkeypatch.setattr("pcode.project_trust.is_trusted", lambda _: False)
    elif problem == "late":
        due += timedelta(days=1)
    if problem == "crash":
        timers.record(token, enabled=False, next_run="", last_status="running")
        assert not schedules.run_due([timers])
        assert timers.get(token).last_status == "failed"
    else:
        result = asyncio.run(schedule_runner.run(timers, token, due=True, now=due))
        assert result == ("missed" if problem == "late" else "failed")
    assert not timers.get(token).enabled
    assert WorkStore(project).get(SESSION, item.id).status == "active"


def test_stopped_session_preserves_sandbox_and_releases_wait_if_boot_fails(project, monkeypatch):
    from pcode.sessions import SavedSession

    saved = SavedSession.create("test:script", project)
    sid = saved.info.id
    saved.close()
    work = WorkStore(project)
    item = work.create(sid, "investigation", "Await response")
    monkeypatch.setattr(work_wake.sandbox, "is_enabled", lambda: True)
    token = wait(project, sid, item.id, "response", "2h").wake_token
    timers = ScheduleStore(project)
    due = parse_stamp(timers.get(token).next_run)
    launches = []

    async def fail_boot(**kwargs):
        launches.append(kwargs)
        raise schedule_runner.RunFailed("Startup failed")

    monkeypatch.setattr(schedule_runner, "_boot", fail_boot)
    assert asyncio.run(schedule_runner.run(timers, token, due=True, now=due)) == "failed"
    (launch,) = launches
    assert launch["resume"] == sid and launch["sandbox"] is True
    assert timers.get(token).last_error == "Startup failed"
    assert work.get(sid, item.id).status == "active"
    assert not asyncio.run(schedule_runner.run(timers, token, due=True, now=due))


def test_invalid_or_unattended_wait_does_not_create_timers(project, item, monkeypatch):
    for duration in ("0m", "31d", "every 1h", "now"):
        with pytest.raises(ValueError):
            wait(project, SESSION, item.id, "condition", duration)
    with pytest.raises(ValueError):
        wait(project, SESSION, item.id, "", "1h")
    with pytest.raises(ValueError):
        wait(project, "other", item.id, "data", "1h")
    monkeypatch.setenv(schedules.RUN_ENV, "1")
    with pytest.raises(ScheduleError):
        wait(project, SESSION, item.id, "data", "1h")
    monkeypatch.delenv(schedules.RUN_ENV)
    monkeypatch.setattr(work_wake.remote_profile, "active", lambda: object())
    with pytest.raises(ScheduleError):
        wait(project, SESSION, item.id, "data", "1h")
    with pytest.raises(ScheduleError):
        signal(project, "data")
    assert not ScheduleStore(project).list()
    assert WorkStore(project).get(SESSION, item.id) == item
