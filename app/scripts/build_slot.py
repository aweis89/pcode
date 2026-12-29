#!/usr/bin/env python3
"""Claim one of the machine's app build slots for build.sh, first come first served.

    build_slot.py ROOT COUNT PID CHECKOUT

One attempt, never waiting: prints the slot's number and exits 0, or prints why
not and exits 75 (EX_TEMPFAIL) for the caller to try again. The caller keeps its
place in line between attempts, because its ticket is named after PID.

ROOT/queue/<pid>    a waiting build: when it arrived, then the process's identity
ROOT/<n>/owner      the build using slot n: its pid, then the process's identity
ROOT/<n>/checkout   the checkout slot n last built, whose files it is warm for

A build gives its slot back by deleting ROOT/<n>/owner. One that died without
doing so is noticed here: its process is gone, or its pid now belongs to another.
"""

from __future__ import annotations

import fcntl
import os
import subprocess
import sys
import time
from pathlib import Path

BUSY = 75


def process(pid: str) -> tuple[str, bool]:
    """When `pid` started ("" if it isn't running), and whether it is stopped (^Z)."""
    found = subprocess.run(
        ["ps", "-o", "stat=,lstart=", "-p", pid],
        capture_output=True,
        text=True,
        env={**os.environ, "LC_ALL": "C", "TZ": "UTC"},
    ).stdout.split(None, 1)
    if len(found) < 2 or found[0].startswith("Z"):
        return "", False
    return found[1].strip(), found[0].startswith("T")


def lines(path: Path) -> list[str]:
    try:
        return path.read_text().splitlines()
    except OSError:
        return []


def owned(slot: Path) -> bool:
    owner = lines(slot / "owner")
    return (len(owner) == 2 and process(owner[0])[0] == owner[1]) or still_building(slot)


def still_building(slot: Path) -> bool:
    """Whether an xcodebuild outlived the build that started it (which was stopped or killed)."""
    commands = subprocess.run(["ps", "-axww", "-o", "command="], capture_output=True).stdout
    ios = lines(slot / "ios-derived")
    path = ios[0] if ios else slot / "derived"
    derived = f"-derivedDataPath {path} ".encode()
    return any(b"xcodebuild " in line and derived in line for line in commands.splitlines())


def waiting_before(queue: Path, pid: str, started: str) -> int:
    """Take or keep `pid`'s place in line, and count the live builds ahead of it."""
    mine = queue / pid
    ticket = lines(mine)
    if len(ticket) != 2 or ticket[1] != started:  # none yet, or a dead build's with our pid
        ticket = [str(time.time_ns()), started]
        mine.write_text("\n".join(ticket))
    ahead = 0
    for other in queue.iterdir():
        if other == mine:
            continue
        entry = lines(other)
        identity, stopped = process(other.name)
        if len(entry) != 2 or entry[1] != identity:
            other.unlink(missing_ok=True)
        elif not stopped and int(entry[0]) < int(ticket[0]):
            ahead += 1
    return ahead


def claim(root: Path, count: int, pid: str, checkout: str) -> tuple[int | None, str]:
    """The slot now owned by `pid`, or None and what it is waiting for."""
    queue = root / "queue"
    queue.mkdir(parents=True, exist_ok=True)
    with (root / "lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        started, _ = process(pid)
        if not started:
            raise SystemExit(f"error: no process {pid}")
        ahead = waiting_before(queue, pid, started)
        slots = {n: root / str(n) for n in range(1, count + 1)}
        free = [n for n, slot in slots.items() if not owned(slot)]
        if ahead >= len(free):
            building = [
                Path(line).name
                for n, slot in slots.items()
                if n not in free
                for line in lines(slot / "checkout")
            ]
            return None, f"{ahead} ahead; building: {', '.join(building) or 'none'}"

        def preference(n: int) -> tuple[bool, bool, float]:
            # Its own last slot, then a warm one over an empty one, then the
            # one that has gone unused longest.
            last = slots[n] / "checkout"
            warm = last.exists()
            return (
                lines(last) != [checkout],
                not warm,
                last.stat().st_mtime if warm else 0,
            )

        best = min(free, key=preference)
        slot = slots[best]
        slot.mkdir(exist_ok=True)
        (slot / "ios-derived").unlink(missing_ok=True)
        (slot / "checkout").write_text(checkout + "\n")
        (slot / "owner").write_text(f"{pid}\n{started}\n")
        (queue / pid).unlink()
        return best, ""


def main() -> int:
    root, count, pid, checkout = sys.argv[1:]
    slot, reason = claim(Path(root), int(count), pid, checkout)
    print(reason if slot is None else slot)
    return BUSY if slot is None else 0


if __name__ == "__main__":
    sys.exit(main())
