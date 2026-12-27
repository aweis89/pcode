"""A terminal's copy of what a session host keeps on disk, sent over its channel.

An attached terminal reads the conversation (`/tree`, `/tools`, `/diffs`,
replay) and the jobs browser from the host's files. That works when both run on
one machine. A host in a remote environment has a disk the terminal cannot
see, so the terminal asks for a mirror in its `hello` and the host pushes what
changed as a `mirror` notification:

- the session's `transcript.jsonl` (appended bytes) and `session.json`;
- the job registry's `registry.json`, and per job `status.json` and the tail
  of `output.log` (appended bytes).

The host sends one before every view call that reads them (`MIRROR_FIRST`),
in the attach reply, and on a timer, so notifications arriving in order are
enough: by the time `replay_conversation` reaches the terminal, its copy holds
every record the host had written when it sent the call. Pulling instead
would deadlock, since the terminal handles notifications one at a time on the
loop that reads replies.

The terminal keeps the copy under a private directory and points the
ordinary readers (`SessionJournal`, `JobsView`) at it, so nothing that reads a
session needs to know where the host runs.
"""

from __future__ import annotations

import base64
import os
import re
import shutil
from dataclasses import dataclass
from pathlib import Path

from pcode.session_secrets import STORE, diff_start

# Bytes of one append-only file sent per flush; the rest follows next flush.
CHUNK = 4 * 1024 * 1024
# Bytes in one delta, across all files: one notification stays far below the
# channel's line limit (base64 adds a third), and building one never holds the
# host's loop for long.
DELTA_BUDGET = 16 * 1024 * 1024
# Deltas sent back to back to bring a terminal current before a view call
# (1 GiB); a log growing faster than that is left for the timer.
MAX_DELTAS = 64
# A job log is mirrored from this far before its end the first time it is seen.
LOG_TAIL = 256 * 1024
# Set to "1" for a terminal to mirror even a host on this machine: tests, and
# checking the remote path without a remote.
MIRROR_ENV = "PCODE_HOST_MIRROR"
# Seconds between timer flushes, for job logs and anything without a view call.
FLUSH_SECONDS = 1.0
# Mirrored file names and directory names a host may send: nothing that can
# climb out of the mirror, or be confused with something else.
_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
_SESSION_FILES = ("session.json", "transcript.jsonl")
_APPENDED = frozenset({"transcript.jsonl", "output.log"})

# View calls that read the journal or job state on the terminal; the mirror
# goes out right before each one.
MIRROR_FIRST = frozenset(
    {
        "turn_ended",
        "replay_conversation",
        "show_branch",
        "conversation_reset",
        "after_command",
        "after_turn",
        "session_changed",
        "tool_result",
        "shell_result",
        "show_events",
        "browse_jobs",
    }
)
# Of the streamed `turn_event`s, the ones whose rendering reads the journal
# (an edit, for /diffs) or the jobs (a shell call's label). Not every delta:
# a flush stats files, and text deltas come many times a second.
_EVENTS_FIRST = frozenset({"EditCompleted", "ToolStarted", "ToolSummary", "JobFinished"})


def mirror_first(method: str, args: tuple) -> bool:
    """Whether the mirror must be current before view call `method` reaches a terminal."""
    if method == "turn_event":
        return bool(args) and type(args[0]).__name__ in _EVENTS_FIRST
    return method in MIRROR_FIRST


@dataclass
class _Seen:
    identity: tuple[int, int]
    offset: int = 0
    stamp: tuple[int, int] = (0, 0)


class MirrorSource:
    """The host's side, one per mirroring terminal: what that terminal has been sent."""

    def __init__(self) -> None:
        self._seen: dict[str, _Seen] = {}
        self._budget = 0

    def reset(self) -> None:
        """Send everything again: the terminal lost its copy."""
        self._seen.clear()

    def delta(self, session_directory: str, jobs_directory: str) -> dict | None:
        """What changed since the last delta, at most `DELTA_BUDGET` bytes; None when nothing.

        What did not fit comes in the next delta, so a caller that must be
        current calls until this returns None.
        """
        files: list[dict] = []
        self._budget = DELTA_BUDGET
        session = Path(session_directory) if session_directory else None
        session_id = session.name if session is not None and _NAME.fullmatch(session.name) else ""
        if session is not None and session_id:
            for name in _SESSION_FILES:
                self._file(files, session / name, f"session/{session_id}/{name}")
        jobs = Path(jobs_directory) if jobs_directory else None
        if jobs is not None:
            self._jobs(files, jobs)
        if not files:
            return None
        return {"session": session_id, "jobs": jobs is not None, "files": files}

    def _jobs(self, files: list[dict], home: Path) -> None:
        import json

        registry = home / "registry.json"
        self._file(files, registry, "jobs/registry.json")
        try:
            record = json.loads(registry.read_text(encoding="utf-8"))
        except OSError, ValueError:
            return
        entries = record.get("jobs") if isinstance(record, dict) else None
        for identity, entry in (entries if isinstance(entries, dict) else {}).items():
            # Keyed by job id, not directory name: an adopted job keeps a
            # directory from another process's home, maybe named like another.
            if not isinstance(entry, dict) or not _NAME.fullmatch(str(identity)):
                continue
            directory = Path(str(entry.get("directory") or ""))
            if not directory.name:
                continue
            for leaf in ("status.json", "output.log"):
                self._file(files, directory / leaf, f"jobs/{identity}/{leaf}")

    def _file(self, files: list[dict], path: Path, key: str) -> None:
        if self._budget <= 0:
            return
        try:
            stat = path.stat()
        except OSError:
            return
        identity = (stat.st_dev, stat.st_ino)
        seen = self._seen.get(key)
        if path.name not in _APPENDED:
            stamp = (stat.st_mtime_ns, stat.st_size)
            if seen is not None and seen.identity == identity and seen.stamp == stamp:
                return
            if files and stat.st_size > self._budget:
                return  # Next delta, whole.
            try:
                data = path.read_bytes()
            except OSError:
                return
            self._budget -= len(data)
            self._seen[key] = _Seen(identity, stamp=stamp)
            files.append({"path": key, "mode": "replace", "data": _encode(data)})
            return
        replace = seen is None or seen.identity != identity or stat.st_size < seen.offset
        if replace:
            start = max(0, stat.st_size - LOG_TAIL) if path.name == "output.log" else 0
            seen = _Seen(identity, offset=start)
        if not replace and stat.st_size == seen.offset:
            return
        limit = min(CHUNK, self._budget)
        try:
            with path.open("rb") as file:
                file.seek(seen.offset)
                data = file.read(limit)
        except OSError:
            return
        if path.name == "transcript.jsonl":
            # Whole records only: a torn final line is still being written, and
            # a record longer than `limit` waits for a delta with room for it.
            end = data.rfind(b"\n") + 1
            if end == 0 and len(data) == limit and files:
                return
            data = data[:end] if end or len(data) < limit else data
        if path.name == "output.log" and STORE.active:
            data = _masked(data)
        if not data and not replace:
            return
        self._seen[key] = seen
        seen.offset += len(data)
        self._budget -= len(data)
        files.append(
            {"path": key, "mode": "replace" if replace else "append", "data": _encode(data)}
        )


class MirrorSink:
    """The terminal's side: applies deltas under `root`, which it owns."""

    def __init__(self, root: Path) -> None:
        self.root = root
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(root, 0o700)

    def session_dir(self, host_directory: str) -> str:
        """Where the copy of the host's session directory `host_directory` is."""
        name = Path(host_directory).name if host_directory else ""
        return str(self.root / "session" / name) if _NAME.fullmatch(name) else ""

    def jobs_dir(self, host_directory: str) -> str:
        return str(self.root / "jobs") if host_directory else ""

    def apply(self, delta: dict) -> bool:
        """Write `delta` into the copy; False when it could not be (start over)."""
        try:
            for entry in delta.get("files") or ():
                self._apply(entry)
        except OSError:
            # A gap now would stay forever: clear the copy for a full resend.
            shutil.rmtree(self.root, ignore_errors=True)
            self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
            return False
        return True

    def _apply(self, entry: dict) -> None:
        try:
            target = self._target(str(entry["path"]))
            data = base64.b64decode(entry.get("data") or "")
        except KeyError, TypeError, ValueError:
            return
        target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        if entry.get("mode") == "append":
            with target.open("ab") as file:
                file.write(data)
            return
        if target.name in _APPENDED:
            # Truncated in place: a reader following it sees it shrink and restarts.
            with target.open("wb") as file:
                file.write(data)
            return
        # Replaced whole, never seen half-written.
        partial = target.with_name(f".{target.name}.part")
        partial.write_bytes(data)
        os.replace(partial, target)

    def _target(self, relative: str) -> Path:
        parts = relative.split("/")
        if not parts or not all(_NAME.fullmatch(part) for part in parts):
            raise ValueError(f"Refusing mirror path {relative!r}.")
        return self.root.joinpath(*parts)

    def remove(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


def _masked(data: bytes) -> bytes:
    """A job log's bytes without shared secrets. The host's own copy is cleaned when the
    job ends, which this mirror, sending only what was appended, would never see."""
    redactor = STORE.redactor
    # Latin-1 keeps one character per byte.
    if len(data) - (begun := diff_start(data.decode("latin-1"))) >= 4:
        data = data[:begun]
    data = redactor.mask(data)
    text = data.decode("utf-8", errors="replace")
    # Half a value stays for the next delta, where the rest of it is.
    held = text[len(text) - redactor.trailing_fragment(text) :].encode()
    return data[: len(data) - len(held)] if len(held) >= 4 else data


def _encode(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def mirror_root(host_id: str) -> Path:
    """A fresh private directory for the copy of host `host_id`'s files.

    Named with this terminal's pid, so copies a killed terminal left behind
    are removed by the next one.
    """
    from uuid import uuid4

    from pcode.jobs import _state_home

    parent = _state_home() / "pcode" / "host-mirrors"
    _prune(parent)
    return parent / f"{host_id}-{os.getpid()}-{uuid4().hex[:8]}"


def _prune(parent: Path) -> None:
    try:
        children = list(parent.iterdir())
    except OSError:
        return
    for child in children:
        parts = child.name.split("-")
        if len(parts) != 3 or not parts[1].isdigit():
            continue
        try:
            os.kill(int(parts[1]), 0)
        except ProcessLookupError:
            shutil.rmtree(child, ignore_errors=True)
        except OSError:
            pass
