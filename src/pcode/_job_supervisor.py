"""Detached supervisor: owns one command's lifetime and publishes its exit status.

Runs in its own interpreter and session. Atomic snapshots survive both the host
exiting mid-wait and a new host adopting the job while it is still queued.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def main() -> None:  # pragma: no cover -- exercised through a real subprocess.
    directory = Path(sys.argv[1])
    command = sys.argv[2]
    options = json.loads(sys.argv[3]) if len(sys.argv) > 3 else {}
    status = directory / "status.json"
    pending = directory / "status.tmp"
    owner = options.get("owner_pid")
    stopped = False
    snapshot: dict = {"pid": None, "started_at": None}

    def stop(*_) -> None:
        nonlocal stopped
        stopped = True

    def cancelled() -> bool:
        # Operations opt into parent-bound lifetime. Checking the actual parent
        # also handles reparenting before this script starts and PID reuse.
        nonlocal stopped
        if owner is not None and os.getppid() != owner:
            stopped = True
        return stopped

    def wait(process: subprocess.Popen) -> int:
        if owner is None:
            return process.wait()
        while not cancelled():
            try:
                return process.wait(timeout=0.25)
            except subprocess.TimeoutExpired:
                pass
        # The owner may be gone, so don't rely on JobRegistry.refresh for
        # escalation. The supervisor is itself the process-group leader.
        os.killpg(os.getpid(), signal.SIGTERM)
        try:
            return process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            os.killpg(os.getpid(), signal.SIGKILL)
            raise

    if os.name != "nt":
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        # Survive group termination to report the exit and release the ticket.
        # A handler, unlike SIG_IGN, resets to default on exec in the child.
        signal.signal(signal.SIGTERM, stop)

    def publish(exit_code: int | None = None) -> None:
        snapshot.update(exit_code=exit_code, ended_at=None if exit_code is None else time.time())
        pending.write_text(json.dumps(snapshot), encoding="utf-8")
        pending.replace(status)

    with (directory / "output.log").open("ab", buffering=0) as output:
        ticket = ""
        code = 1
        try:
            env = None
            prefix = options.get("prefix", [])
            if options.get("resource") and not cancelled():
                # The script runs with -I: import from this installation, not
                # from the command's workspace or PYTHONPATH.
                sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
                env = os.environ.copy()
                os.environ["XDG_STATE_HOME"] = options["state"]
                os.environ["PCODE_PROFILE_ID"] = options["profile"]
                from pcode import resources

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
                if stopped:
                    # SIGTERM may have landed between the guard and fork.
                    os.killpg(os.getpid(), signal.SIGTERM)
                snapshot["pid"] = process.pid
                try:
                    publish()
                finally:
                    code = wait(process)
        except Exception as exc:
            output.write(f"Job supervisor: {exc}\n".encode())
        finally:
            try:
                if ticket:
                    outcome = "cancelled" if stopped else "failed" if code else "succeeded"
                    resources.finish(ticket, outcome)
            finally:
                try:
                    publish(code)
                finally:
                    if owner is not None and stopped and snapshot["pid"]:
                        # A shell can exit on TERM while its grandchildren ignore
                        # it. Sweep the whole group even after reaping the shell.
                        os.killpg(os.getpid(), signal.SIGKILL)


if __name__ == "__main__":  # pragma: no cover
    main()
