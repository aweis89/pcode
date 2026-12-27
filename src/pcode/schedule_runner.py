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
    if schedule.is_work_wake and not due:
        raise schedules.ScheduleError("Work check-ins only run on their timer or event.")
    if due and not schedules.is_due(schedule, now):
        return ""
    if not store.claim(schedule.id):
        if due:
            # The last run is still going: this slot is skipped, not stacked.
            # Its follower writes the outcome; only the timetable moves here, under lock.
            if not schedule.is_work_wake:
                store.skip_due(schedule.id, now)
            return "skipped"
        raise schedules.ScheduleError(f"Schedule {schedule.id} is already running.")
    status = "failed"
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
            _notify_problem(store, schedule, "failed", str(error))
            return "failed"
        if schedule.is_work_wake:
            # A concurrent work update can delete this timer. Never recreate it.
            if not store.record(
                schedule.id,
                enabled=False,
                next_run="",
                last_run=started.last_run,
                last_status=started.last_status,
                last_error=started.last_error,
                run_count=started.run_count,
            ):
                return "skipped"
        else:
            store.save(started)
        if not go:
            if started.last_status == "missed":
                _notify_problem(store, started, "missed", started.last_error)
            status = started.last_status
            return status
        recorded = ""
        try:
            status, error, recorded = await _dispatch(store, started)
        except RunFailed as failure:
            status, error = failure.status, str(failure)
            if failure.disable:
                store.record(schedule.id, enabled=False, next_run="")
        except Exception as failure:  # noqa: BLE001 - a run always records how it ended.
            from pcode.error_report import error_message

            status, error = "failed", error_message(failure)
        store.record(schedule.id, last_status=status, last_error=error)
        if status in ("failed", "timeout") or (
            schedule.is_work_wake and status == "skipped" and error
        ):
            _notify_problem(store, started, status, error, session_id=recorded)
        return status
    finally:
        store.release_claim(schedule.id)
        if schedule.is_work_wake and schedules.is_due(schedule, now):
            from pcode.work_wake import finish

            finish(store, schedule, status)


def _notify_problem(
    store: ScheduleStore,
    schedule: Schedule,
    status: str,
    error: str,
    *,
    session_id: str = "",
) -> None:
    """Surface an unattended failure, timeout, or missed run in Pcode.app."""
    from pcode import notifications, sessions

    detail = error or f"Run ended with status {status}."
    message = f"Schedule “{schedule.title}” {status}: {detail}"
    try:
        notifications.publish(
            session_dir=sessions.session_root() if session_id else None,
            session_id=session_id,
            kind="incomplete",
            message=message,
            workspace=store.project_str,
            title=schedule.title,
        )
    except OSError, ValueError:
        pass


async def _dispatch(store: ScheduleStore, schedule: Schedule) -> tuple[str, str, str]:
    from pcode import remote
    from pcode.gateway import send_nowait
    from pcode.gateway import stop as cancel_turn
    from pcode.remote import HostError
    from pcode.rpc import RemoteError

    limit = schedule.max_minutes * MINUTE or None
    deadline = time.monotonic() + limit if limit else None
    if schedule.is_work_wake:
        return await _dispatch_work(store, schedule, deadline)
    if schedule.session_id:
        entry = await _existing_session(schedule)
        await _wait_idle(entry, deadline)
    else:
        entry = await _new_session(store, schedule)
    if deadline is not None and time.monotonic() > deadline:
        if schedule.session_id:
            raise RunFailed("The session stayed busy, so this run was skipped.", status="skipped")
        raise RunFailed(
            f"Stopped after {schedule.max_minutes} minutes before the prompt could be sent.",
            status="timeout",
        )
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
            return "failed", "The session host stopped before the run finished.", recorded
        if current.session_id and current.session_id != recorded:
            recorded = current.session_id
            store.record(schedule.id, ran_session=recorded)
        if current.turns > turns and current.state == "idle":
            if schedule.session_id:
                # If a user turn slipped in ahead of our queued prompt, wait until the
                # host has drained its queue and finished our turn too.
                try:
                    snapshot = await remote.request_host(current, "peek", timeout=5.0)
                except HostError, RemoteError, OSError:
                    snapshot = {}
                activity = snapshot.get("activity") if isinstance(snapshot, dict) else None
                if isinstance(activity, dict) and (activity.get("busy") or activity.get("queued")):
                    await asyncio.sleep(POLL_SECONDS)
                    continue
            if current.outcome == "failed":
                return "failed", "The turn failed; see the session.", recorded
            if current.outcome in ("cancelled", "interrupted"):
                return "cancelled", "", recorded
            return "completed", "", recorded
        if deadline is not None and time.monotonic() > deadline:
            try:
                await cancel_turn(current)
            except HostError, RemoteError, OSError:
                pass
            settle_by = time.monotonic() + min(5.0, max(POLL_SECONDS * 5, 0.5))
            while time.monotonic() < settle_by:
                try:
                    if _find(entry.id).state == "idle":
                        break
                except LookupError:
                    break
                await asyncio.sleep(min(0.1, POLL_SECONDS))
            return "timeout", f"Stopped after {schedule.max_minutes} minutes.", recorded
        await asyncio.sleep(POLL_SECONDS)


async def _dispatch_work(
    store: ScheduleStore, schedule: Schedule, deadline: float | None
) -> tuple[str, str, str]:
    from filelock import AsyncFileLock

    from pcode import gateway, work_wake
    from pcode.remote import HostError
    from pcode.rpc import RemoteError
    from pcode.work_items import WorkStore

    sid = schedule.session_id
    if not schedules.TASK_ID_RE.fullmatch(sid) or not work_wake.pending(store, schedule):
        return "skipped", "", ""
    # Only serialize startup. While one follower restores a stopped session, the
    # others must not race it into is_open() or accidentally start a fork.
    lock = store.claims_dir / f"resume-{sid}.lock"
    async with AsyncFileLock(lock, timeout=BOOT_SECONDS, mode=0o600):
        if not work_wake.pending(store, schedule):
            return "skipped", "", ""
        entry = await _existing_session(schedule, project=store.project)
    await _wait_idle(entry, deadline)
    current = _find(entry.id)
    workspace = Path(current.workspace)
    if current.session_id != sid or schedules.resolve_project(workspace) != store.project:
        raise RunFailed("The host is no longer serving the original work session.")
    _prepare_workspace(workspace)
    remaining = deadline - time.monotonic() if deadline else schedules.DEFAULT_MAX_MINUTES * MINUTE
    if remaining <= 0:
        raise RunFailed("The session stayed busy, so this check-in was skipped.", status="skipped")
    id = dict(schedule.extra)["work_id"]
    if not WorkStore(store.project).claim_wake(sid, id, schedule.id):
        return "skipped", "", ""
    store.record(schedule.id, ran_session=sid)
    try:
        # Never stop a shared host: a timeout ends observation, not another user's turn.
        async with asyncio.timeout(remaining):
            outcome = await gateway.work_check(
                current, sid, id, schedule.id, schedule.sandbox, timeout=remaining + 1
            )
    except TimeoutError:
        return "timeout", "Stopped waiting for the check-in; see the session.", sid
    except (HostError, RemoteError, OSError) as error:
        return "failed", f"Could not confirm the guarded check-in; see the session: {error}", sid
    if outcome == "done":
        return "completed", "", sid
    if outcome == "cancelled":
        return "cancelled", "", sid
    return "failed", "The check-in failed; see the session.", sid


def _find(host_id: str):
    from pcode.host_protocol import find_host

    return find_host(host_id)


def _prepare_workspace(workspace: Path) -> None:
    from pcode.preferences import set_project_root
    from pcode.profiles import apply_profile_env
    from pcode.project_trust import is_trusted, project_code

    set_project_root(workspace)
    apply_profile_env(workspace)
    if project_code(workspace) and not is_trusted(workspace):
        raise RunFailed(
            "This project's extensions or setup script are not trusted yet. "
            "Open a session in it and answer the trust question, then run this again."
        )


async def _new_session(store: ScheduleStore, schedule: Schedule):
    from pcode import worktree
    from pcode.models import qualify_model
    from pcode.preferences import default_session_model, load_preferences

    workspace = store.project
    if not workspace.is_dir():
        raise RunFailed(f"The project directory {workspace} no longer exists.", disable=True)
    _prepare_workspace(workspace)
    preferences = load_preferences(workspace=workspace)
    default = (preferences.get("model") or "").strip()
    model = (
        qualify_model(schedule.model, default or None)
        if schedule.model
        else default_session_model(preferences)
    )
    if not model:
        raise RunFailed("No model: set one on the schedule or a default with /model.")
    use_worktree = schedule.worktree and worktree.main_checkout(workspace) is not None
    return await _boot(
        model=model,
        effort=schedule.effort or None,
        workspace=workspace,
        worktree=True if use_worktree else None,
        no_worktree=not use_worktree,
        sandbox=True if schedule.sandbox else None,
    )


def _find_running_session(session_id: str):
    from pcode.host_protocol import list_hosts

    needle = session_id.strip().lower()
    hosts = [e for e in list_hosts() if e.session_id]
    exact = [e for e in hosts if e.session_id.lower() == needle]
    if exact:
        return exact[0]
    matches = [e for e in hosts if e.session_id.lower().startswith(needle)]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        ids = ", ".join(e.session_id for e in matches[:5])
        raise RunFailed(f"Session prefix {session_id!r} is ambiguous ({ids}).")
    return None


async def _existing_session(schedule: Schedule, *, project: Path | None = None):
    from pcode.preferences import load_preferences
    from pcode.session_paths import workspace_present
    from pcode.sessions import SessionError, is_open, read_info, resolve_session
    from pcode.worktree import WorktreeBusy
    from pcode.worktree_recovery import restore

    session_id = schedule.session_id
    if running := _find_running_session(session_id):
        return running
    try:
        path = resolve_session(session_id, None)
        info = read_info(path)
    except SessionError, OSError, ValueError:
        raise RunFailed(f"Session {session_id} no longer exists.", disable=True) from None
    if schedule.is_work_wake and (
        info.id != session_id
        or schedules.resolve_project(info.project or info.workspace) != project
    ):
        raise RunFailed("The original work session could not be identified in this project.")
    if running := _find_running_session(info.id):
        return running
    if is_open(path):
        raise RunFailed(
            f"Session {info.id} is open in a terminal without a host; /detach it to schedule it.",
            status="skipped",
        )
    workspace = Path(info.workspace)
    if not workspace_present(workspace):
        # A session worktree removed when its pane hibernated comes back at its path.
        try:
            await asyncio.to_thread(restore, workspace, (info.id, info.forked_from or ""))
        except WorktreeBusy as error:
            raise RunFailed(str(error), status="skipped") from error
    if not workspace_present(workspace):
        raise RunFailed(f"Session {info.id}'s workspace {workspace} is gone.", disable=True)
    _prepare_workspace(workspace)
    model = info.model or load_preferences(workspace=workspace).get("model")
    if not model:
        raise RunFailed(f"Session {info.id} has no model recorded and no default is set.")
    return await _boot(
        model=model,
        workspace=workspace,
        resume=info.id,
        no_worktree=True,
        sandbox=True if schedule.sandbox else None,
    )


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
