"""Every session a phone can open, for `pcode mobile`: the running ones and the saved ones.

They come in the groups of Pcode.app's Status view, worked out from what is on disk. A host
only knows that nobody was attached when it finished, and the app is attached to every
session it has open, so what is unread comes from the app (`_Unread`). A phone also gets a
`mark` that changes with each turn, and remembers itself which of them it has seen.
"""

from __future__ import annotations

import json
import os
import threading
import time
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from pcode.host_protocol import HostEntry, list_hosts, list_stopped
from pcode.sessions import SessionError, SessionInfo, first_prompt, is_open, read_info, session_root

# The newest sessions a phone gets; what needs the user or runs comes on top of it.
SESSION_LIMIT = 100
# A failure older than this is no longer news.
FAILURE_SECONDS = 3 * 86400.0

NEEDS, UNREAD, RUNNING, READ = "needs", "unread", "running", "read"


@dataclass(frozen=True)
class Found:
    """A session a phone named: its running host, what is saved of it, or both."""

    entry: HostEntry | None = None
    info: SessionInfo | None = None

    @property
    def directory(self) -> Path:
        return session_root() / self.info.id


@dataclass(frozen=True)
class _Unread:
    """What Pcode.app has as unread (`ReadStateStore.SharedUnread`), and since when it does."""

    sessions: frozenset[str] = frozenset()
    updated: float = 0.0

    @classmethod
    def load(cls) -> _Unread:
        try:
            saved = json.loads((session_root().parent / "app-unread.json").read_text())
            return cls(frozenset(saved["sessions"]), float(saved["updated"]))
        except OSError, ValueError, KeyError, TypeError:
            return cls()  # The app never ran here, or is older than this.

    def has(self, entry: HostEntry | None, session: str) -> bool:
        """Whether `session` is unread, given its host. What finished unseen before the app
        last wrote was the app's to list, so if it is not there it has been read."""
        return session in self.sessions or bool(
            entry and entry.unseen and entry.updated > self.updated
        )


class SessionIndex:
    """The sessions on this Mac, read again only where they changed."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._saved: dict[str, tuple[int, SessionInfo | None]] = {}
        self._prompts: dict[str, str] = {}
        # Which session a host ran, for a phone that opened it before it had one.
        self._session_of: dict[str, str] = {}

    def _infos(self) -> dict[str, SessionInfo]:
        """Every saved session. There can be thousands, so one is read when it changes."""
        root, seen = session_root(), {}
        try:
            names = [item.name for item in os.scandir(root) if item.is_dir(follow_symlinks=False)]
        except OSError:
            names = []
        for name in names:
            try:
                changed = (root / name / "session.json").stat().st_mtime_ns
            except OSError:
                continue
            known = self._saved.get(name)
            if known is None or known[0] != changed:
                try:
                    known = changed, read_info(root / name)
                except SessionError:
                    known = changed, None
            seen[name] = known
        self._saved = seen
        return {name: info for name, (_, info) in seen.items() if info is not None}

    def _hosts(self) -> list[HostEntry]:
        hosts = list_hosts()
        self._session_of.update({host.id: host.session_id for host in hosts if host.session_id})
        return hosts

    def rows(self) -> list[dict]:
        """The sessions to list, newest first."""
        with self._lock:
            infos, hosts = self._infos(), self._hosts()
            unread = _Unread.load()
            idled = {entry.session_id: entry for entry in list_stopped()}
            running = {host.session_id for host in hosts}
            rows = [
                self._row(host, infos.get(host.session_id), unread.has(host, host.session_id))
                for host in hosts
            ]
            conductor = session_root().parent / "conductor"
            stopped = [
                info
                for info in infos.values()
                if info.id not in running
                and not info.archived_at
                and info.has_activity
                and not Path(info.workspace).is_relative_to(conductor)
            ]
            stopped.sort(key=lambda info: info.updated, reverse=True)
            for number, info in enumerate(stopped):
                unseen = unread.has(idled.get(info.id), info.id)
                if number < SESSION_LIMIT or unseen:
                    rows.append(self._row(None, info, unseen))
        return sorted(rows, key=lambda row: row["updated"], reverse=True)

    def find(self, identity: str) -> Found:
        """The session with this session or host ID, neither of which need be running."""
        with self._lock:
            hosts = self._hosts()
            session = self._session_of.get(identity, identity)
            entry = next((h for h in hosts if identity in (h.id, h.session_id)), None) or next(
                (h for h in hosts if h.session_id == session), None
            )
            if entry is not None:
                session = entry.session_id
            # Only a listed name becomes a path.
            return Found(entry, self._infos().get(session))

    def _row(self, host: HostEntry | None, info: SessionInfo | None, unseen: bool) -> dict:
        updated = host.updated if host else _timestamp(info.updated)
        status = info.status if info else "new"
        if host is not None:
            working = host.state in ("starting", "working")
        else:  # In a terminal with no host, or cut off with its process.
            working = status == "running" and is_open(session_root() / info.id)
        failed = not working and (
            status in ("failed", "interrupted") or (status == "running" and host is None)
        )
        if (host and host.waiting_for_user) or (info and _asks(info)):
            group = NEEDS
        elif working or (host and host.running_commands):
            group = RUNNING
        elif failed and time.time() - updated < FAILURE_SECONDS:
            group = NEEDS
        else:
            group = UNREAD if unseen else READ
        if group == NEEDS and not failed:
            state = "waiting"
        elif failed:
            state = "failed"
        else:
            state = host.state if host else "working" if working else "idle"
        project = Path(info.project or info.workspace if info else host.workspace)
        forked_from = (host.forked_from if host else "") or (info.forked_from if info else "") or ""
        row = {
            "id": (info.id if info else host.session_id) or host.id,
            "host": host.id if host else "",
            "title": self._title(host, info),
            "project": project.name,
            "model": host.model if host else info.model,
            "state": state,
            "group": group,
            # A turn that fails is not counted, so the time tells two failures apart.
            "mark": f"{info.turns if info else 0}:{status}"
            + (f":{info.updated}" if failed else ""),
            "unseen": unseen,
            "updated": updated,
        }
        if forked_from:
            row["forked_from"] = forked_from
        return row

    def _title(self, host: HostEntry | None, info: SessionInfo | None) -> str:
        if host is not None and host.title:
            return host.title
        if info is None:
            return host.label()
        if title := info.name or info.title:
            return title
        if info.id not in self._prompts:
            prompt = first_prompt(info)
            if not info.turns:
                return prompt[:200]  # It may not be written yet.
            self._prompts[info.id] = prompt
        return self._prompts[info.id][:200]


def _timestamp(value: str) -> float:
    try:
        return datetime.fromisoformat(value).timestamp()
    except ValueError:
        return 0.0


def _asks(info: SessionInfo) -> bool:
    """Whether it stopped to ask the user something, or to say it is stuck."""
    from pcode.notifications import ATTENTION_KINDS, load_attention

    flag = load_attention(session_root(), info.id)
    return flag is not None and flag.kind in ATTENTION_KINDS
