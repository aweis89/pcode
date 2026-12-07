"""One run of a schedule: claim it, start or find its session, send the prompt, follow the turn.

`pcode schedules run-due` starts one of these per due schedule, detached. It
holds the schedule's claim until the turn ends, which is how an overlapping run
knows to skip, how the wall-clock limit is enforced, and how the schedule
learns its outcome.

The prompt is sent without attaching (`gateway.send_nowait`) and the turn is
followed through the host's registry entry: a turn that finishes with nobody
attached is left `unseen`, which is what puts the unread badge on a run in
Pcode.app. An existing session gets the prompt only once it is idle, as its
own turn; a scheduled prompt never steers a turn in flight.

Nobody is watching a run, so a project whose launch-time code is not trusted is
never run, and the session a run starts gets no schedule tools
(`schedules.RUN_ENV`).
"""

from __future__ import annotations

import asyncio
import os
import time
from datetime import datetime
from pathlib import Path

from pcode import schedules
from pcode.schedules import Schedule, ScheduleStore

BOOT_SECONDS = 300.0
POLL_SECONDS = 1.0
MINUTE = 60.0


class RunFailed(Exception):
    """The run could not start or finish. `disable` when retrying cannot help."""

    def __init__(self, message: str, *, status: str = "failed", disable: bool = False) -> None:
        super().__init__(message)
        self.status = status
        self.disable = disable


def run_blocking(store: ScheduleStore, schedule_id: str, *, due: bool) -> str:
    return asyncio.run(run(store, schedule_id, due=due))


async def run(
    store: ScheduleStore, schedule_id: str, *, due: bool, now: datetime | None = None
) -> str:
    """Run one schedule to the end of its turn; returns its status ("" when not due).

    `due` is a tick's run: it happens only if the schedule is still due once
    claimed, and moves the timetable on. Otherwise it is "Run now".
    """
    now = now or schedules.utc_now()
    schedule = store.get(schedule_id)
    if due and not schedules.is_due(schedule, now):
        return ""
    if not store.claim(schedule.id):
        if due:
            # The last run is still going: this slot is skipped, not stacked.
            # Its follower writes the outcome; only the timetable moves here.
            store.record(schedule.id, **_timetable(schedules.advance(schedule, now)))
            return "skipped"
        raise schedules.ScheduleError(f"Schedule {schedule.id} is already running.")
    try:
        schedule = store.get(schedule.id)  # As it is now that the claim is ours.
        if due and not schedules.is_due(schedule, now):
            return ""
        try:
            started, go = schedules.begin(schedule, now, manual=not due)
        except schedules.ScheduleError as error:
            # A rule or zone nothing can read (a hand-edited file): stop ticking it.
            store.record(
                schedule.id, enabled=False, next_run="", last_status="failed", last_error=str(error)
            )
            return "failed"
        store.save(started)
        if not go:
            return started.last_status
        try:
            status, error = await _dispatch(store, started)
        except RunFailed as failure:
            status, error = failure.status, str(failure)
            if failure.disable:
                store.record(schedule.id, enabled=False, next_run="")
        except Exception as failure:  # noqa: BLE001 - a run always records how it ended.
            from pcode.error_report import error_message

            status, error = "failed", error_message(failure)
        store.record(schedule.id, last_status=status, last_error=error)
        return status
    finally:
        store.release_claim(schedule.id)


def _timetable(schedule: Schedule) -> dict:
    return {"next_run": schedule.next_run, "enabled": schedule.enabled}


async def _dispatch(store: ScheduleStore, schedule: Schedule) -> tuple[str, str]:
    from pcode.gateway import send_nowait
    from pcode.gateway import stop as cancel_turn
    from pcode.remote import HostError
    from pcode.rpc import RemoteError

    limit = schedule.max_minutes * MINUTE or None
    deadline = time.monotonic() + limit if limit else None
    if schedule.session_id:
        entry = await _existing_session(schedule.session_id)
        await _wait_idle(entry, deadline)
    else:
        entry = await _new_session(store, schedule)
    turns = _find(entry.id).turns
    try:
        await send_nowait(entry, schedule.prompt, mode="queue", source="schedule", timeout=15.0)
    except (HostError, RemoteError, OSError) as error:
        raise RunFailed(f"Could not send the prompt to host {entry.id}: {error}") from None

    recorded = ""
    while True:
        try:
            current = _find(entry.id)
        except LookupError:
            # An idle host stops itself only after its turn, so this is an early exit.
            return "failed", "The session host stopped before the run finished."
        if current.session_id and current.session_id != recorded:
            recorded = current.session_id
            store.record(schedule.id, ran_session=recorded)
        if current.turns > turns and current.state == "idle":
            if current.outcome == "failed":
                return "failed", "The turn failed; see the session."
            if current.outcome in ("cancelled", "interrupted"):
                return "cancelled", ""
            return "completed", ""
        if deadline is not None and time.monotonic() > deadline:
            try:
                await cancel_turn(current)
            except HostError, RemoteError, OSError:
                pass
            return "timeout", f"Stopped after {schedule.max_minutes} minutes."
        await asyncio.sleep(POLL_SECONDS)


def _find(host_id: str):
    from pcode.host_protocol import find_host

    return find_host(host_id)


async def _new_session(store: ScheduleStore, schedule: Schedule):
    from pcode import worktree
    from pcode.models import qualify_model
    from pcode.preferences import load_preferences, set_project_root
    from pcode.profiles import apply_profile_env
    from pcode.project_trust import is_trusted, project_code

    workspace = store.project
    if not workspace.is_dir():
        raise RunFailed(f"The project directory {workspace} no longer exists.", disable=True)
    set_project_root(workspace)
    apply_profile_env(workspace)
    if project_code(workspace) and not is_trusted(workspace):
        raise RunFailed(
            "This project's extensions or setup script are not trusted yet. "
            "Open a session in it and answer the trust question, then run this again."
        )
    default = (load_preferences(workspace=workspace).get("model") or "").strip()
    model = schedule.model or default
    if not model:
        raise RunFailed("No model: set one on the schedule or a default with /model.")
    use_worktree = schedule.worktree and worktree.main_checkout(workspace) is not None
    return await _boot(
        model=qualify_model(model, default or None),
        effort=schedule.effort or None,
        workspace=workspace,
        worktree=True if use_worktree else None,
        no_worktree=not use_worktree,
        sandbox=True if schedule.sandbox else None,
    )


async def _existing_session(session_id: str):
    from pcode.host_protocol import list_hosts
    from pcode.preferences import load_preferences
    from pcode.sessions import SessionError, is_open, read_info, resolve_session
    from pcode.worktree import restore

    if running := next((e for e in list_hosts() if e.session_id == session_id), None):
        return running
    try:
        path = resolve_session(session_id, None)
        info = read_info(path)
    except SessionError, OSError, ValueError:
        raise RunFailed(f"Session {session_id} no longer exists.", disable=True) from None
    if is_open(path):
        raise RunFailed(
            f"Session {info.id} is open in a terminal without a host; /detach it to schedule it.",
            status="skipped",
        )
    workspace = Path(info.workspace)
    if not workspace.is_dir():
        # A session worktree removed when its pane hibernated comes back at its path.
        await asyncio.to_thread(restore, workspace, (info.id, info.forked_from or ""))
    if not workspace.is_dir():
        raise RunFailed(f"Session {info.id}'s workspace {workspace} is gone.", disable=True)
    model = info.model or load_preferences(workspace=workspace).get("model")
    if not model:
        raise RunFailed(f"Session {info.id} has no model recorded and no default is set.")
    return await _boot(model=model, workspace=workspace, resume=info.id, no_worktree=True)


async def _boot(**spawn):
    """Start a host and return its entry once it has finished starting up."""
    from pcode import remote
    from pcode.host_protocol import socket_path
    from pcode.remote import HostError
    from pcode.rpc import RemoteError

    # Read by the host this starts: its session gets no schedule tools.
    before = os.environ.get(schedules.RUN_ENV)
    os.environ[schedules.RUN_ENV] = "1"
    try:
        identity, process, log = remote.spawn_host(**spawn)
    finally:
        if before is None:
            del os.environ[schedules.RUN_ENV]
        else:
            os.environ[schedules.RUN_ENV] = before
    socket = socket_path(identity)
    deadline = time.monotonic() + BOOT_SECONDS

    def check(waiting_for: str) -> None:
        if process.poll() is not None:
            raise RunFailed(f"The session host exited: {remote.exit_message(process, log)}")
        if time.monotonic() > deadline:
            try:
                process.terminate()
            except OSError:
                pass
            raise RunFailed(
                f"The session host did not {waiting_for} within {BOOT_SECONDS:g} s; see {log}."
            )

    while not socket.exists():
        check("start")
        await asyncio.sleep(0.05)
    while True:
        try:
            entry = _find(identity)
            snapshot = await remote.request_host(entry, "peek", timeout=10.0)
        except LookupError, HostError, RemoteError, OSError:
            check("answer")
            await asyncio.sleep(0.05)
            continue
        if not snapshot.get("startup_pending"):
            break
        check("finish starting")
        await asyncio.sleep(0.05)
    if error := snapshot.get("startup_error"):
        try:
            await remote.stop_entry(entry)
        except HostError, RemoteError, OSError:
            pass
        raise RunFailed(f"The session failed to start: {error}")
    return entry


async def _wait_idle(entry, deadline: float | None) -> None:
    """Wait for an existing session to finish what it is doing."""
    while True:
        try:
            current = _find(entry.id)
        except LookupError:
            raise RunFailed("The session host stopped while it was being waited for.") from None
        if current.state == "idle":
            return
        if deadline is not None and time.monotonic() > deadline:
            raise RunFailed("The session stayed busy, so this run was skipped.", status="skipped")
        await asyncio.sleep(POLL_SECONDS)
