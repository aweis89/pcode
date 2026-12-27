"""Which of a CLI's saved sessions are pcode's own, for the CLIs that don't say.

Antigravity and Grok Build list every session alike, and pcode's turns, workers
and side questions each make one there. Their IDs are written down as they are
made. Sessions from before that record began are told by their folder and time.
"""

from __future__ import annotations

import contextlib
import os
import re
from collections.abc import Iterable
from datetime import datetime
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.outside.readers import Found
    from pcode.sessions import SessionInfo

# An agent may still save its session a little after pcode recorded the turn's end.
SLACK_SECONDS = 120
# A worktree pcode made for a session or a worker.
_WORKTREE = re.compile(r"/\.worktrees/(?:pcode|task)-[0-9a-f]{8,}(?:/|$)")


def ledger(tool: str) -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / f"{tool}-own-sessions.txt"


def record(tool: str, identity: str) -> None:
    """Note that pcode made this session. Never fails: it only tidies a list."""
    with contextlib.suppress(OSError):
        path = ledger(tool)
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        # One short append, so sessions starting together cannot tear each other's line.
        with path.open("a", encoding="utf-8") as file:
            file.write(f"{identity}\n")


def _recorded(tool: str) -> tuple[set[str], float]:
    """The IDs written down, and when that began (infinity if it has not)."""
    path = ledger(tool)
    try:
        known = set(path.read_text(encoding="utf-8").split())
        status = path.stat()
    except OSError:
        return set(), float("inf")
    # Linux has no birth time to ask for; there the folder-and-time rule always applies.
    return known, getattr(status, "st_birthtime", float("inf"))


def without_own(tool: str, found: Iterable[Found], saved: Iterable[SessionInfo]) -> list[Found]:
    known, since = _recorded(tool)
    spans: dict[str, list[tuple[float, float]]] = {}
    for info in saved:
        with contextlib.suppress(ValueError):
            spans.setdefault(info.workspace, []).append(
                (
                    datetime.fromisoformat(info.created).timestamp(),
                    datetime.fromisoformat(info.updated).timestamp() + SLACK_SECONDS,
                )
            )

    def ours(session: Found) -> bool:
        if session.id in known:
            return True
        if session.updated >= since:
            return False
        if _WORKTREE.search(session.cwd):
            return True
        folder = str(Path(session.cwd).resolve()) if session.cwd else ""
        return any(start <= session.updated <= end for start, end in spans.get(folder, ()))

    return [session for session in found if not ours(session)]
