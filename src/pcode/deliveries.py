"""Verified deliveries per session: where one change ends and the next begins.

A session can deliver several changes. Once a probe verifies one as done, its
last turn becomes a checkpoint: later evidence starts after it, so a follow-up
question doesn't reopen delivered work and a new edit starts a new change.

A record is a receipt of what Pcode already verified, never authority to act.
Only the read-only probe writes it, into the session's own directory.
"""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import stat
import tempfile
import time
from contextlib import contextmanager, suppress
from pathlib import Path

from pcode.sessions import session_root

_FILE = "deliveries.json"
_LIMIT = 50
_MAX_BYTES = 1 << 20


def _path(session_id: str) -> Path | None:
    if not re.fullmatch(r"[\w-]+", session_id):
        return None
    directory = session_root() / session_id
    if directory.is_symlink() or not directory.is_dir():
        return None
    return directory / _FILE


def load(session_id: str) -> list[dict]:
    """Oldest first. A damaged or tampered ledger reads as no deliveries."""
    path = _path(session_id)
    if path is None:
        return []
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return []
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return []
        with os.fdopen(fd, "rb", closefd=False) as stream:
            data = stream.read(_MAX_BYTES + 1)
    finally:
        os.close(fd)
    if len(data) > _MAX_BYTES:
        return []
    try:
        rows = json.loads(data)
    except ValueError:
        return []
    if not isinstance(rows, list):
        return []
    return [r for r in rows if _valid(r, session_id)]


def _valid(entry: object, session_id: str) -> bool:
    return (
        isinstance(entry, dict)
        and isinstance(entry.get("revision"), str)
        and bool(entry["revision"])
        and isinstance(entry.get("since"), str)
        and isinstance(entry.get("landed"), str)
        and isinstance(entry.get("row"), dict)
        and entry["row"].get("sessionID") == session_id
        and entry["row"].get("status") == "done"
    )


def change_id(session_id: str, since: str) -> str:
    """Stable for every turn of one change, until it is delivered."""
    return hashlib.sha256(f"{session_id}:{since or 'start'}".encode()).hexdigest()[:16]


def checkpoint(entries: list[dict]) -> tuple[str, str | None]:
    """The last delivered turn and the baseline it landed on."""
    if not entries:
        return "", None
    last = entries[-1]
    landed = last["landed"]
    return last["revision"], landed if re.fullmatch(r"[0-9a-f]{40,64}", landed) else None


@contextmanager
def _locked(path: Path):
    fd = os.open(path.with_name(".deliveries.lock"), os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def _write(path: Path, entries: list[dict]) -> None:
    fd, name = tempfile.mkstemp(prefix=".deliveries.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(entries, stream)
        os.replace(name, path)
    except BaseException:
        with suppress(OSError):
            os.unlink(name)
        raise


def record(
    session_id: str, row: dict, *, since: str, revision: str, landed: str, policy: dict
) -> list[dict]:
    """Append a verified done row once per checkpoint; return the ledger.

    Probes for one session can overlap. Each reads its evidence from the same
    checkpoint, so the first delivery recorded from it wins. A slower probe of
    an older turn must not land after it and rewind the checkpoint.
    """
    path = _path(session_id)
    if path is None or not revision or row.get("status") != "done":
        return load(session_id)
    if row.get("sessionID") != session_id:
        return load(session_id)
    try:
        with _locked(path):
            entries = load(session_id)
            if since != checkpoint(entries)[0] or any(e["revision"] == revision for e in entries):
                return entries
            # A receipt never carries a click revision or an action.
            stored = {k: v for k, v in row.items() if k != "changes"}
            stored.update(revision="", canMerge=False, canAccept=False)
            stored.setdefault("changedAt", time.time())
            entry = {"revision": revision, "since": since, "landed": landed, "policy": policy}
            entries = [*entries, entry | {"row": stored}][-_LIMIT:]
            _write(path, entries)
            return entries
    except OSError:
        return load(session_id)


def reverify(session_id: str, since: str, policy: dict, row: dict, *, through: str) -> None:
    """A delivered change passed again: keep its fresh receipt, the policy it
    passed and the latest turn checked, so later probes can skip the recheck."""
    path = _path(session_id)
    if path is None or row.get("status") != "done" or row.get("sessionID") != session_id:
        return
    with suppress(OSError), _locked(path):
        entries = load(session_id)
        match = [e for e in entries if e["since"] == since]
        if not match:
            return
        stored = {k: v for k, v in row.items() if k != "changes"}
        stored.update(revision="", canMerge=False, canAccept=False)
        stored.setdefault("changedAt", match[-1]["row"].get("changedAt", time.time()))
        match[-1].update(policy=policy, through=through, row=stored)
        _write(path, entries)


def history(entries: list[dict], *, exclude: str = "") -> list[dict]:
    """Earlier delivered changes for the app, newest first."""
    return [dict(e["row"]) for e in reversed(entries) if e["row"].get("changeID") != exclude]
