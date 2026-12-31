"""The pull requests a session created, saved with it as its commands finish.

A finished command is judged by its own text and output (`pr_history.created`): no
network, since this starts on a UI tick. Pcode.app reads the file, shows the links and
asks GitHub about them (`pcode --session-pr-status`).

A pull request can be in any repository, and the session need not be in one. Kept apart
from `change_events`, which requires a project and leaves isolated workers out.
"""

import json
import logging
import os
import re
import threading
from contextlib import contextmanager
from contextvars import ContextVar
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.jobs import Job

FILE = "pull-requests.jsonl"
# The link comes last, or close to it.
MAX_OUTPUT = 1024 * 1024

# Cheap, and only to leave most commands alone: `pr_history` decides.
_COULD_CREATE = re.compile(r"\bgh\b.*\b(?:pr\s+(?:create|new)|api)\b|\bpublish\b", re.S)
_log = logging.getLogger(__name__)
_writing = threading.Lock()
_directory: ContextVar[Path | None] = ContextVar("session_prs", default=None)


@contextmanager
def capture(directory: Path | None):
    """Commands launched inside, workers' too, count as those of the session kept here."""
    with _directory.set(directory):
        yield


def session_directory() -> Path | None:
    """The directory of the session whose command this is."""
    return _directory.get()


def owner(command: str) -> Path | None:
    """The session directory to save to if `command` creates a pull request."""
    return _directory.get() if _COULD_CREATE.search(command) else None


def record_in_background(job: Job) -> threading.Thread:
    """Not a daemon: a one-shot run can exit right after its last command."""
    thread = threading.Thread(target=record, args=(job,), name="session-prs")
    thread.start()
    return thread


def record(job: Job) -> None:
    """Save the pull request a finished job created, if it did. Best effort."""
    from pcode import pr_history  # Not at startup: it needs the session and task stores.

    try:
        if job.pulls is None or job.pulls.is_symlink() or not job.pulls.is_dir():
            return
        found = pr_history.created(job.command, _output(job.output_path), job.exit_code)
        if found:
            append(
                job.pulls / FILE,
                {
                    "repo": found.repo,
                    "number": found.number,
                    "confirmed": found.confirmed,
                    "startedAt": job.started_at,
                    "endedAt": job.ended_at,
                },
            )
    except Exception as error:  # noqa: BLE001 - a finished command must not fail over this.
        _log.debug("pull request not recorded: %s", error)


def _output(path: Path) -> str:
    with path.open("rb") as stream:
        size = os.fstat(stream.fileno()).st_size
        if size > MAX_OUTPUT:
            stream.seek(size - MAX_OUTPUT)
            stream.readline()  # Cut off.
        return stream.read().decode("utf-8", "replace")


def append(path: Path, row: dict) -> None:
    """Add a line to a file kept with a session."""
    # One append per row: another pcode can finish a job of this session after a handover.
    flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW
    with _writing:
        fd = os.open(path, flags, 0o600)
        try:
            os.write(fd, json.dumps(row).encode() + b"\n")
        finally:
            os.close(fd)
