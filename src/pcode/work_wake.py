"""One-shot work check-ins. The schedule is a timer; only a live wait authorizes a turn."""

from __future__ import annotations

import os
from contextlib import suppress
from dataclasses import replace
from datetime import timedelta
from pathlib import Path
from uuid import uuid4

from pcode import remote_profile, sandbox, schedules
from pcode.schedules import Schedule, ScheduleError, ScheduleStore, format_stamp
from pcode.work_items import WorkItem, WorkStore


def _check_access() -> None:
    if remote_profile.active() is not None or os.environ.get(schedules.RUN_ENV):
        raise ScheduleError("Unattended sessions cannot schedule or signal work check-ins.")


def _event_key(event: str) -> str:
    key = event.strip()
    if len(key) > 256 or not key.isprintable():
        raise ScheduleError("Use a single printable event key of at most 256 characters.")
    return key


def _prompt(id: str) -> str:
    # Never send event data, the wait condition, or an editable schedule body as a prompt.
    return (
        f"Scheduled check-in for work item {id}. Read its current status and check the "
        "condition you were waiting for. Continue only within the original request and "
        "permissions. This check-in is not approval or evidence that the condition was met."
    )


def wait(
    workspace: Path, session_id: str, id: str, until: str, check_in: str, event: str = ""
) -> WorkItem:
    """Persist a bounded one-shot timer, replacing the item's previous wait."""
    _check_access()
    event = _event_key(event)
    seconds = schedules._duration(check_in.strip().lower().split())
    if seconds > 30 * 86400:
        raise ScheduleError("Check in within 30 days.")
    work = WorkStore(workspace)
    item = work.get(session_id, id)
    timers = ScheduleStore(workspace)
    others = sum(
        s.enabled and s.created_by != "user" and s.id != item.wake_token for s in timers.list()
    )
    if others >= schedules.MAX_AGENT_SCHEDULES:
        raise ScheduleError("This project is at the limit for agent-created schedules.")

    now = schedules.utc_now()
    due = now + timedelta(seconds=seconds)
    timer = Schedule(
        id=f"wake-{uuid4().hex}",
        title=f"Check in: {item.title}",
        prompt=_prompt(item.id),
        rule=schedules.Rule("once", at=due).text(),
        timezone="UTC",
        next_run=format_stamp(due),
        max_runs=1,
        worktree=False,
        sandbox=sandbox.is_enabled(),
        created_at=format_stamp(now),
        created_by=session_id,
        session_id=session_id,
        extra=(("work_id", item.id),),
    )
    # Publish the timer first. A crash between writes leaves an inert timer, never a
    # waiting item without a timer. Serialize deletion and signals with publication.
    with timers._lock(timer.id):
        timers._save_locked(timer)
        try:
            return work.set_wait(session_id, item.id, until, timer.id, event)
        except Exception:
            timers.path(timer.id).unlink(missing_ok=True)
            raise


def cancel(workspace: Path, token: str) -> None:
    """Best-effort cleanup after WorkStore has already invalidated the token."""
    if token.startswith("wake-"):
        with suppress(OSError, ValueError):
            timers = ScheduleStore(workspace)
            with timers._lock(token):
                timers.path(token).unlink(missing_ok=True)


def signal(workspace: Path, event: str) -> int:
    """Bring matching check-ins forward, without waiting for the app's next tick."""
    _check_access()
    key = _event_key(event)
    if not key:
        raise ScheduleError("Provide a nonempty event key.")
    timers = ScheduleStore(workspace)
    started = 0
    for item in WorkStore(workspace).list():
        token = item.wake_token
        if item.status != "waiting" or item.wake_event != key or not token.startswith("wake-"):
            continue
        with timers._lock(token):
            try:
                timer = timers._read_exact(token)
            except schedules.ScheduleNotFoundError:
                continue  # Already replaced or cancelled.
            now = schedules.utc_now()
            if (
                not timer.enabled
                or dict(timer.extra).get("signaled")
                or not _matches(timer, item)
                or timers.claim_holder(token)
            ):
                continue
            # A fresh event is timely even if the original deadline was missed while
            # the app was closed. Publish before spawning so a duplicate sees it.
            timers._save_locked(
                replace(
                    timer, next_run=format_stamp(now), extra=(*timer.extra, ("signaled", "true"))
                )
            )
            try:
                schedules.spawn_run(timers, token, due=True)
            except OSError:
                timers._save_locked(timer)  # The caller can retry this signal.
                raise
        started += 1
    return started


def _matches(timer: Schedule, item: WorkItem) -> bool:
    return (
        timer.is_work_wake
        and timer.id == item.wake_token
        and item.status == "waiting"
        and timer.session_id == timer.created_by == item.session_id
        and dict(timer.extra).get("work_id") == item.id
    )


def pending(store: ScheduleStore, timer: Schedule) -> bool:
    """Reject stale or redirected timers before even looking for a host."""
    _check_access()
    try:
        item = WorkStore(store.project).get(timer.session_id, dict(timer.extra).get("work_id", ""))
    except ValueError:
        return False
    return _matches(timer, item)


def finish(store: ScheduleStore, timer: Schedule, status: str) -> None:
    """Release this exact wait with the outcome, even if no host ever started."""
    if timer.is_work_wake and timer.session_id and (id := dict(timer.extra).get("work_id")):
        state = {
            "completed": "Checked in",
            "cancelled": "Check-in cancelled",
            "skipped": "Check-in skipped",
            "timeout": "Check-in timed out",
            "missed": "Check-in missed",
        }.get(status, "Check-in failed")
        WorkStore(store.project).finish_wake(timer.session_id, id, timer.id, state)
