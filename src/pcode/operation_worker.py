"""Run one Conductor-authorized shell command, never a requester-supplied plan."""

import asyncio
import os
import signal
import time
from pathlib import Path
from threading import Event
from uuid import uuid4

import anyio

from pcode import remote_profile, sandbox
from pcode.conductor_tools import _matches_conductor_profile, conductor_state_dir
from pcode.coordination import Coordination
from pcode.jobs import COMMAND_SANDBOX, STOP_GRACE_SECONDS, Job, JobRegistry
from pcode.profiles import active_profile_id
from pcode.trust import trust_status
from pcode.worktree import repo_scope


def _workspace(rows: list[dict], selection: str, profile: str) -> Path:
    if not rows or any(row["status"] != "active" for row in rows):
        raise ValueError("An active claimed batch is required")
    main = Path(rows[0]["workspace"])
    if any((r["workspace"], r["target"]) != (str(main), rows[0]["target"]) for r in rows):
        raise ValueError("Batch spans multiple projects or targets")
    origins = {Path(r["origin"]) for r in rows}
    if selection == "origin" and len(origins) != 1:
        raise ValueError("Batch has multiple origins")
    for path in {main, *origins}:
        # Trust scope is cached. Also check current checkout membership and reject
        # paths replaced with symlinks since submission.
        if not path.is_dir() or path.resolve() != path or repo_scope(path) != main:
            raise ValueError("Workspace no longer belongs to the claimed project")
        status = trust_status(path)
        if not status.trusted or status.scope.path != main:
            raise ValueError("Workspace is not trusted for this project")
        if not _matches_conductor_profile(path, profile):
            raise ValueError("Workspace belongs to a different profile")
    return main if selection == "main" else origins.pop()


def _shell_policy(cwd: Path):
    # The bundled extension only wraps tools named `shell`. Respect an outer
    # sandbox, otherwise rebuild the same policy for the selected project. Do
    # not carry temporary grants from the Conductor's own workspace across.
    current = COMMAND_SANDBOX.get()
    if current is not None or not sandbox.is_enabled():
        return current
    config = sandbox.load_config()
    if not sandbox.shell_sandboxed(config):
        return None
    if sandbox.backend() is None:
        raise ValueError("Shell commands are disabled: no OS sandbox is available")
    policy = sandbox.Policy.build(
        sandbox.base_roots(cwd), config=config, grants=sandbox.project_grants(cwd, config=config)
    )
    return lambda directory: sandbox.command_prefix(policy, directory)


def _signal_group(job: Job, signum: int) -> bool:
    try:
        os.killpg(job.supervisor_pid, signum)
    except ProcessLookupError:
        return False
    except PermissionError:
        # macOS can report EPERM while the supervisor is being reaped. This is
        # not proof of death: keep polling and fail closed if it persists.
        return True
    return True


def _stop(job: Job) -> None:
    # JobRegistry.stop refreshes status (which itself may have failed) and
    # skips exited shells, even when their children are still running.
    from pcode.resources import session_pids, signal_session

    leader = job.supervisor_pid
    signal_session(leader, signal.SIGTERM, include_leader=True)
    deadline = time.monotonic() + STOP_GRACE_SECONDS
    hard_deadline = deadline + STOP_GRACE_SECONDS / 2
    fail_deadline = deadline + STOP_GRACE_SECONDS
    killed_children = False
    killed_all = False
    while _signal_group(job, 0) or session_pids(leader, include_leader=True):
        now = time.monotonic()
        if now >= deadline:
            if not killed_children or now < hard_deadline:
                # Kill descendants first so the supervisor can release its
                # resource ticket and publish status before exiting cleanly.
                signal_session(leader, signal.SIGKILL, include_leader=False)
                killed_children = True
            else:
                signal_session(leader, signal.SIGKILL, include_leader=True)
                if killed_all and now >= fail_deadline:
                    raise OSError("Could not verify operation stopped; executor remains bound")
                killed_all = True
        time.sleep(0.025)
    job.stopped = job.running


async def execute_operation(
    batch_id: str, command: str, purpose: str = "", workspace: str = "main"
) -> dict:
    """Block until one job ends. Its exit status does not verify or finish the outcome."""
    # SQLite can block on another process. Keep reservation, launch and teardown
    # in one thread so a cancelled await cannot lose the result of any of them.
    stop = Event()
    worker = asyncio.create_task(
        asyncio.to_thread(_run, batch_id, command, purpose, workspace, stop)
    )
    try:
        return await asyncio.shield(worker)
    except asyncio.CancelledError:
        stop.set()
        with anyio.CancelScope(shield=True):
            await asyncio.shield(worker)
        raise


def _run(batch_id: str, command: str, purpose: str, workspace: str, stop: Event) -> dict:
    from pcode.agent import _job_shell

    if remote_profile.active() is not None:
        raise ValueError("Project operations require a local Conductor")
    if workspace not in ("main", "origin"):
        raise ValueError("workspace must be main or origin")
    if not command.strip() or "\0" in command:
        raise ValueError("Expected a nonempty shell command without NULs")
    profile = active_profile_id()
    store = Coordination(conductor_state_dir(profile) / "coordination.sqlite3")
    rows = [r for r in store.list_requests() if r["batch_id"] == batch_id]
    cwd = _workspace(rows, workspace, profile)
    shell = _job_shell(cwd, opening=False)._make_toolset()
    shell._check_command(command)
    env, _secrets, _note = asyncio.run(shell.environment(cwd))
    prefix = _shell_policy(cwd)
    jobs = JobRegistry()
    executor = jobs.session = uuid4().hex
    if stop.is_set():
        raise asyncio.CancelledError
    bound = store.bind_executor(batch_id, executor)
    try:
        if stop.is_set():
            raise asyncio.CancelledError
        if {r["id"] for r in bound} != {r["id"] for r in rows}:
            raise ValueError("Batch changed before launch")
        token = COMMAND_SANDBOX.set(prefix)
        try:
            job = jobs.launch(
                command,
                cwd=cwd,
                env=env,
                purpose=purpose,
                resource=bound[0]["target"],
                owner_pid=os.getpid(),
            )
        finally:
            COMMAND_SANDBOX.reset(token)
        bound = store.bind_executor(batch_id, executor, job.id)
        while any(r["status"] == "active" and not r["released_at"] for r in bound):
            jobs.refresh()
            if not job.running or not _signal_group(job, 0):
                jobs.refresh()
                break
            if stop.wait(0.2):
                break
            bound = [r for r in store.list_requests() if r["batch_id"] == batch_id]
        output, truncated = jobs.read_output(job)
    finally:
        launched_jobs = list(jobs.jobs.values())
        for launched in launched_jobs:
            _stop(launched)
        jobs.shutdown()
        if launched_jobs:
            released = store.release_executor(batch_id, executor)
        else:
            store.abandon_reservation(batch_id, executor)
    return {
        "batch_id": batch_id,
        "executor_id": executor,
        "job_id": job.id,
        "workspace": str(cwd),
        "exit_code": job.exit_code,
        "output": output,
        "truncated": truncated,
        "cancelled": all(r["status"] == "cancelled" for r in released),
        "verified": False,
    }
