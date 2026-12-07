"""A machine-wide count of idle `claude` CLI processes, shared by every pcode.

Each pool caps its own idle processes, but every session host has its own pool,
so with many sessions open the idle processes added up to gigabytes. Each pool
marks a finished idle process here as a file, `<pid>-<key>`, whose mtime is
when it went idle. A process not among the newest `limit` on the machine is
stopped by the pool that owns it, either at once or on its next expiry check.
Pools only ever stop their own processes, so the ledger needs no lock and no
daemon. A race can leave it over budget until the next check, or count an
entry being removed and stop one process too many; either costs one warm start.
"""

import os
import time
from contextlib import suppress
from pathlib import Path

from pcode.host_protocol import host_dir

# An entry this old is stale even if its pid is alive: the pid was reused, or
# the pool's own expiry would have unmarked it long ago.
STALE_SECONDS = 24 * 60 * 60


def _directory() -> Path:
    return host_dir() / "claude-idle"


def _name(key: str) -> str:
    return f"{os.getpid()}-{key}"


def mark(key: str, when: float) -> None:
    """Record this process's idle `claude` process `key` as idle since `when` (wall time)."""
    path = _directory() / _name(key)
    # Written aside and renamed in, so no reader sees it with the mtime of now.
    staging = path.with_name(f".{path.name}")
    with suppress(OSError):
        try:
            staging.touch()
        except FileNotFoundError:
            path.parent.mkdir(parents=True, exist_ok=True)
            staging.touch()
        os.utime(staging, (when, when))
        os.replace(staging, path)


def unmark(key: str) -> None:
    with suppress(OSError):
        (_directory() / _name(key)).unlink()


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:  # PermissionError: someone else's pid, so not ours
        return True
    return True


def over_budget(limit: int) -> set[str]:
    """This process's keys that are not among the newest `limit` idle ones on the machine.

    Entries left by a process that has exited are removed on the way.
    """
    entries = []
    cutoff = time.time() - STALE_SECONDS
    with suppress(OSError):
        with os.scandir(_directory()) as scan:
            for entry in scan:
                pid, _, key = entry.name.partition("-")
                if not pid.isdecimal() or not key:
                    continue
                try:
                    mtime = entry.stat().st_mtime
                except OSError:
                    continue
                if mtime < cutoff or not _alive(int(pid)):
                    with suppress(OSError):
                        os.unlink(entry.path)
                    continue
                entries.append((mtime, entry.name, int(pid), key))
    entries.sort(reverse=True)
    own = os.getpid()
    return {key for _, _, pid, key in entries[max(0, limit) :] if pid == own}
