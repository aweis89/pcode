"""Detached supervisor: owns one command's lifetime and publishes its exit status.

Runs in its own interpreter and session. Atomic snapshots survive both the host
exiting mid-wait and a new host adopting the job while it is still queued.
"""

from __future__ import annotations

import contextlib
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

STOP_GRACE_SECONDS = 2.0


def main() -> None:  # pragma: no cover -- exercised through a real subprocess.
    directory = Path(sys.argv[1])
    command = sys.argv[2]
    options = json.loads(sys.argv[3]) if len(sys.argv) > 3 else {}
    status = directory / "status.json"
    pending = directory / "status.tmp"
    owner = options.get("owner_pid")
    me = os.getpid()
    stopped = False
    got_term = False
    snapshot: dict = {"pid": None, "started_at": None}
    resources_mod = None
    rescrub = None

    def importable() -> None:
        # The script may run with -I: import from this installation, not
        # from the command's workspace or PYTHONPATH.
        src = str(Path(__file__).resolve().parents[1])
        if src not in sys.path:
            sys.path.insert(0, src)

    def load_resources():
        nonlocal resources_mod
        if resources_mod is None:
            importable()
            from pcode import resources

            resources_mod = resources
        return resources_mod

    def stop(*_) -> None:
        nonlocal stopped, got_term
        stopped = True
        got_term = True

    def cancelled() -> bool:
        # Operations opt into parent-bound lifetime. Checking the actual parent
        # also handles reparenting before this script starts and PID reuse.
        nonlocal stopped
        if owner is not None and os.getppid() != owner:
            stopped = True
        return stopped

    def children() -> list[int]:
        try:
            return load_resources().session_pids(me, include_leader=False)
        except Exception:
            return []

    def signal_children(signum: int) -> None:
        if os.name == "nt":
            return
        if signum != signal.SIGKILL:
            # Supervisor catches SIGTERM, so signaling its own pgrp catches any
            # child forked since the last scan without killing the supervisor.
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(me, signum)
        try:
            load_resources().signal_session(me, signum, include_leader=False)
        except Exception:
            pass

    def wait(process: subprocess.Popen, *, hold_resource: bool) -> tuple[int, bool]:
        code: int | None = None
        while not cancelled():
            try:
                code = process.wait(timeout=0.25)
                break
            except subprocess.TimeoutExpired:
                pass
        if code is not None and hold_resource:
            # Never release a resource lease while session descendants still run.
            while not cancelled() and children():
                time.sleep(0.05)
        if not cancelled():
            return (0 if code is None else code), True
        # Terminate direct child and all live session descendants (including
        # separate process groups) without self-killing before cleanup finishes.
        started_stop = time.monotonic()
        deadline = started_stop + STOP_GRACE_SECONDS
        fail_deadline = deadline + STOP_GRACE_SECONDS
        # On group SIGTERM, give fast handlers a moment so we don't double-signal.
        term_at = started_stop if not got_term else started_stop + 0.05
        sent_term = False
        killed = False
        while True:
            if code is None:
                code = process.poll()
            remaining = children()
            if code is not None and not remaining:
                return code, True
            now = time.monotonic()
            if not sent_term and now >= term_at:
                signal_children(signal.SIGTERM)
                if code is None:
                    with contextlib.suppress(ProcessLookupError, PermissionError):
                        os.kill(process.pid, signal.SIGTERM)
                sent_term = True
            if now >= deadline:
                signal_children(signal.SIGKILL)
                if code is None:
                    with contextlib.suppress(ProcessLookupError, PermissionError):
                        os.kill(process.pid, signal.SIGKILL)
                if killed and now >= fail_deadline:
                    return (code if code is not None else -signal.SIGKILL), False
                killed = True
            time.sleep(0.025)

    if os.name != "nt":
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        # Survive group termination to report the exit and release the ticket.
        # A handler, unlike SIG_IGN, resets to default on exec in the child.
        signal.signal(signal.SIGTERM, stop)

    def publish(exit_code: int | None = None) -> None:
        snapshot.update(exit_code=exit_code, ended_at=None if exit_code is None else time.time())
        flags = os.O_CREAT | os.O_TRUNC | os.O_WRONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(pending, flags, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                if hasattr(os, "fchmod"):
                    os.fchmod(handle.fileno(), 0o600)
                handle.write(json.dumps(snapshot))
        except BaseException:
            with contextlib.suppress(OSError):
                pending.unlink()
            raise
        pending.replace(status)

    with (directory / "output.log").open("ab", buffering=0) as output:
        ticket = ""
        code = 1
        cleaned = True
        try:
            env = None
            prefix = options.get("prefix", [])
            if options.get("resource") and not cancelled():
                env = os.environ.copy()
                os.environ["XDG_STATE_HOME"] = options["state"]
                os.environ["PCODE_PROFILE_ID"] = options["profile"]
                resources = load_resources()

                ticket = resources.enqueue(
                    Path.cwd(),
                    options["resource"],
                    options["session"],
                    options["job"],
                    options["purpose"],
                )
                snapshot["ticket"] = ticket
                while not cancelled():
                    acquired = resources.try_acquire(ticket)
                    row = resources.describe(ticket)
                    snapshot["resource"] = row["resource"]
                    if acquired:
                        break
                    if row["status"] != "waiting":
                        stopped = True
                        break
                    holder = row["holder"] or {}
                    snapshot.update(
                        position=row["position"],
                        holder="/".join(
                            filter(None, [holder.get("session_id"), holder.get("job_id")])
                        ),
                    )
                    publish()
                    time.sleep(0.25)
                snapshot.pop("position", None)
                snapshot.pop("holder", None)
            if cancelled():
                code = -signal.SIGTERM
            else:
                snapshot["started_at"] = time.time()
                process = subprocess.Popen(
                    [*prefix, "/bin/sh", "-c", command] if prefix else command,
                    shell=not prefix,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=output,
                    stderr=output,
                )
                cleaned = False
                if stopped:
                    # SIGTERM may have landed between the guard and fork.
                    got_term = False
                snapshot["pid"] = process.pid
                try:
                    publish()
                finally:
                    code, cleaned = wait(process, hold_resource=bool(ticket))
        except Exception as exc:
            output.write(f"Job supervisor: {exc}\n".encode())
        finally:
            if options.get("secrets"):
                # Before the exit is published, so whoever reads the finished log reads
                # a clean one. Here rather than in pcode, which may be gone by now.
                try:
                    importable()
                    from pcode.session_secrets import scrub_log

                    rescrub = scrub_log(directory / "output.log", options["secrets"], os.environ)
                except Exception as exc:
                    output.write(
                        f"Job supervisor: log not scrubbed: {type(exc).__name__}\n".encode()
                    )
            try:
                if ticket and cleaned:
                    outcome = "cancelled" if stopped else "failed" if code else "succeeded"
                    load_resources().finish(ticket, outcome)
            finally:
                try:
                    if cleaned:
                        publish(code)
                    if rescrub is not None:
                        # What the command left running may still print what it was given.
                        with contextlib.suppress(OSError, ValueError):
                            while not cancelled() and children():
                                time.sleep(1)
                                rescrub()
                            rescrub()
                finally:
                    if os.name != "nt" and stopped and snapshot["pid"] and cleaned:
                        # Only sweep our own pgrp after verified cleanup, lease
                        # release, and status publication have completed.
                        os.killpg(me, signal.SIGKILL)


if __name__ == "__main__":  # pragma: no cover
    main()
