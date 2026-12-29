"""Every session a phone can open, for `pcode mobile`: the running ones and the saved ones.

They come in the groups of Pcode.app's Status view, worked out from what is on disk. A host
only knows that nobody was attached when it finished, and the app is attached to every
session it has open, so what is unread comes from the app (`_Unread`). A phone also gets a
`mark` that changes with each turn, and remembers itself which of them it has seen.
"""

from __future__ import annotations

import fcntl
import json
import os
import threading
import time
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from pcode import session_changes
from pcode.host_protocol import HostEntry, list_hosts, list_stopped
from pcode.sessions import SessionError, SessionInfo, first_prompt, is_open, read_info, session_root
from pcode.worktree import DETACHED

# The newest sessions a phone gets; what needs the user or runs comes on top of it.
SESSION_LIMIT = 100
# A failure older than this is no longer news.
FAILURE_SECONDS = 3 * 86400.0
# Cap saved phone read/unread and pin overrides so the shared files stay small.
_MOBILE_STATE_LIMIT = 1000
_mobile_unread_lock = threading.Lock()
_mobile_pinned_lock = threading.Lock()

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
class _MobileMark:
    """A read or unread choice sent by a phone, waiting for Pcode.app to absorb it."""

    unread: bool
    updated: float
    turns: int


def _mobile_unread_path() -> Path:
    return session_root().parent / "mobile-unread.json"


def _load_mobile_unread() -> dict[str, _MobileMark]:
    try:
        saved = json.loads(_mobile_unread_path().read_text())
        sessions = saved["sessions"]
        if not isinstance(sessions, dict):
            return {}
        marks: dict[str, _MobileMark] = {}
        for session_id, item in sessions.items():
            if (
                isinstance(session_id, str)
                and isinstance(item, dict)
                and isinstance(item.get("unread"), bool)
            ):
                try:
                    marks[session_id] = _MobileMark(
                        unread=item["unread"],
                        updated=float(item["updated"]),
                        turns=int(item.get("turns", 0)),
                    )
                except KeyError, TypeError, ValueError:
                    continue
        return marks
    except OSError, ValueError, KeyError, TypeError:
        return {}


def _record_mobile_unread(session_id: str, unread: bool, turns: int) -> None:
    """Persist a phone's read/unread change for Pcode.app and every connected phone."""
    path = _mobile_unread_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_name(f".{path.name}.lock")
    with _mobile_unread_lock, open(lock_path, "a+") as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        marks = _load_mobile_unread()
        newest = max((mark.updated for mark in marks.values()), default=0.0)
        # Strictly monotonic so Pcode.app can track absorbed marks with one high-water timestamp.
        updated = max(time.time(), newest + 0.001)
        marks[session_id] = _MobileMark(unread=unread, updated=updated, turns=turns)
        if len(marks) > _MOBILE_STATE_LIMIT:
            kept = sorted(marks.items(), key=lambda item: item[1].updated, reverse=True)
            marks = dict(kept[:_MOBILE_STATE_LIMIT])
        payload = {
            "sessions": {
                sid: {"unread": mark.unread, "updated": mark.updated, "turns": mark.turns}
                for sid, mark in marks.items()
            }
        }
        temp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
        temp.write_text(json.dumps(payload, separators=(",", ":")))
        os.replace(temp, path)


@dataclass(frozen=True)
class _Unread:
    """What Pcode.app has as unread (`ReadStateStore.SharedUnread`), plus phone changes
    the app has not absorbed yet (`mobile-unread.json`)."""

    sessions: frozenset[str] = frozenset()
    updated: float = 0.0
    mobile_applied: float = 0.0
    mobile: dict[str, _MobileMark] = field(default_factory=dict)

    @classmethod
    def load(cls) -> _Unread:
        mobile = _load_mobile_unread()
        try:
            saved = json.loads((session_root().parent / "app-unread.json").read_text())
            return cls(
                frozenset(saved["sessions"]),
                float(saved["updated"]),
                float(saved.get("mobile_applied") or 0.0),
                mobile,
            )
        except OSError, ValueError, KeyError, TypeError:
            return cls(mobile=mobile)  # The app never ran here, or is older than this.

    def has(self, entry: HostEntry | None, session: str, turns: int | None = None) -> bool:
        """Whether `session` is unread, given its host and saved turn count. Unabsorbed phone
        changes override Pcode.app until the app writes `mobile_applied` past them, unless a
        newer turn finished after the phone read it."""
        mark = self.mobile.get(session)
        if mark is not None and mark.updated > self.mobile_applied:
            if mark.unread:
                return True
            if entry and entry.unseen and entry.updated > mark.updated:
                return True
            current_turns = turns if turns is not None else (entry.turns if entry else 0)
            return current_turns > mark.turns
        return session in self.sessions or bool(
            entry and entry.unseen and entry.updated > self.updated
        )


@dataclass(frozen=True)
class _MobilePin:
    """A pin or unpin choice sent by a phone, waiting for Pcode.app to absorb it."""

    pinned: bool
    updated: float


def _mobile_pinned_path() -> Path:
    return session_root().parent / "mobile-pinned.json"


def _load_mobile_pinned() -> dict[str, _MobilePin]:
    try:
        saved = json.loads(_mobile_pinned_path().read_text())
        sessions = saved["sessions"]
        if not isinstance(sessions, dict):
            return {}
        marks: dict[str, _MobilePin] = {}
        for session_id, item in sessions.items():
            if (
                isinstance(session_id, str)
                and isinstance(item, dict)
                and isinstance(item.get("pinned"), bool)
            ):
                try:
                    marks[session_id] = _MobilePin(
                        pinned=item["pinned"],
                        updated=float(item["updated"]),
                    )
                except KeyError, TypeError, ValueError:
                    continue
        return marks
    except OSError, ValueError, KeyError, TypeError:
        return {}


def _record_mobile_pinned(session_id: str, pinned: bool) -> None:
    """Persist a phone's pin/unpin change for Pcode.app and every connected phone."""
    path = _mobile_pinned_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_name(f".{path.name}.lock")
    with _mobile_pinned_lock, open(lock_path, "a+") as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        marks = _load_mobile_pinned()
        newest = max((mark.updated for mark in marks.values()), default=0.0)
        updated = max(time.time(), newest + 0.001)
        marks[session_id] = _MobilePin(pinned=pinned, updated=updated)
        if len(marks) > _MOBILE_STATE_LIMIT:
            kept = sorted(marks.items(), key=lambda item: item[1].updated, reverse=True)
            marks = dict(kept[:_MOBILE_STATE_LIMIT])
        payload = {
            "sessions": {
                sid: {"pinned": mark.pinned, "updated": mark.updated} for sid, mark in marks.items()
            }
        }
        temp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
        temp.write_text(json.dumps(payload, separators=(",", ":")))
        os.replace(temp, path)


@dataclass(frozen=True)
class _Pinned:
    """What Pcode.app has pinned (`HistoryStore.SharedPinned`), plus phone changes the app
    has not absorbed yet (`mobile-pinned.json`)."""

    sessions: frozenset[str] = frozenset()
    mobile_applied: float = 0.0
    mobile: dict[str, _MobilePin] = field(default_factory=dict)

    @classmethod
    def load(cls) -> _Pinned:
        mobile = _load_mobile_pinned()
        try:
            saved = json.loads((session_root().parent / "app-pinned.json").read_text())
            return cls(
                frozenset(saved["sessions"]),
                float(saved.get("mobile_applied") or 0.0),
                mobile,
            )
        except OSError, ValueError, KeyError, TypeError:
            return cls(mobile=mobile)

    def has(self, session: str) -> bool:
        mark = self.mobile.get(session)
        if mark is not None and mark.updated > self.mobile_applied:
            return mark.pinned
        return session in self.sessions


class SessionIndex:
    """The sessions on this Mac, read again only where they changed."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._saved: dict[str, tuple[int, SessionInfo | None]] = {}
        self._prompts: dict[str, str] = {}
        self._branches: dict[str, tuple[int, str]] = {}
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
        """The sessions to list, in the order of Pcode.app within each group (`_place`)."""
        with self._lock:
            infos, hosts = self._infos(), self._hosts()
            unread, pinned = _Unread.load(), _Pinned.load()
            idled = {entry.session_id: entry for entry in list_stopped()}
            running = {host.session_id for host in hosts}
            rows = [
                self._row(
                    host,
                    info := infos.get(host.session_id),
                    unread.has(host, host.session_id, info.turns if info is not None else None),
                    pinned.has(host.session_id),
                )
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
                unseen = unread.has(idled.get(info.id), info.id, info.turns)
                is_pinned = pinned.has(info.id)
                if number < SESSION_LIMIT or unseen or is_pinned:
                    rows.append(self._row(None, info, unseen, is_pinned))
        return sorted(rows, key=_place)

    def set_unread(self, identity: str, unread: bool, mark: str | None = None) -> bool:
        """Record that a phone marked `identity` read or unread. False if unknown."""
        found = self.find(identity)
        session = (
            found.info.id
            if found.info is not None
            else (found.entry.session_id if found.entry is not None else "")
        )
        if not session:
            return False
        # A newer reply may have arrived while the read receipt was in flight. Refresh the
        # phone's list without acknowledging a turn the reader never saw. Older clients
        # send no mark; explicitly marking unread is safe even if the turn has changed.
        if not unread and mark is not None:
            with self._lock:
                if self._row(found.entry, found.info, False)["mark"] != mark:
                    return True
        # Prefer cumulative session turns over per-host turns (which diverge after /tree rewinds).
        turns = (
            found.info.turns
            if found.info is not None
            else (found.entry.turns if found.entry is not None else 0)
        )
        _record_mobile_unread(session, unread, turns)
        return True

    def set_pinned(self, identity: str, pinned: bool) -> bool:
        """Record that a phone pinned or unpinned `identity`. False if unknown."""
        found = self.find(identity)
        session = (
            found.info.id
            if found.info is not None
            else (found.entry.session_id if found.entry is not None else "")
        )
        if not session:
            return False
        _record_mobile_pinned(session, pinned)
        return True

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

    def _row(
        self,
        host: HostEntry | None,
        info: SessionInfo | None,
        unseen: bool,
        pinned: bool = False,
    ) -> dict:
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
        elif failed and time.time() - updated < FAILURE_SECONDS:
            group = NEEDS  # Even with a command still running, as in Pcode.app.
        elif working or (host and host.running_commands):
            group = RUNNING
        else:
            group = UNREAD if unseen else READ
        if group == NEEDS and not failed:
            state = "waiting"
        elif failed:
            state = "failed"
        else:
            state = host.state if host else "working" if working else "idle"
        project = Path((info.project or info.workspace) if info else host.workspace)
        forked_from = (host.forked_from if host else "") or (info.forked_from if info else "") or ""
        row = {
            "id": (info.id if info else host.session_id) or host.id,
            "host": host.id if host else "",
            "title": self._title(host, info),
            "project": project.name,
            # As `list_projects` names it: two projects can share a folder name.
            "project_path": str(project),
            "model": host.model if host else info.model,
            "state": state,
            "group": group,
            # A turn that fails is not counted, so the time tells two failures apart.
            "mark": f"{info.turns if info else 0}:{status}"
            + (f":{info.updated}" if failed else ""),
            "unseen": unseen,
            "pinned": pinned,
            "updated": updated,
        }
        if forked_from:
            row["forked_from"] = forked_from
        if group == RUNNING:
            if not working:
                row["activity"] = "command"
            else:
                row["activity"] = "quiet" if host and host.quiet_since else "active"
        if info and (branch := self._branch(info.id)):
            row["branch"] = branch
        return row

    def _branch(self, session: str) -> str:
        """The branch `session` changed files on, from its saved record rather than Git.

        Empty until it has changed something, and in a shared checkout."""
        directory = session_root() / session
        try:
            changed = (directory / session_changes.FILE).stat().st_mtime_ns
        except OSError:
            return ""
        known = self._branches.get(session)
        if known is None or known[0] != changed:
            known = changed, _work_branch(session_changes.load(directory) or {})
            self._branches[session] = known
        return known[1]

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


def _place(row: dict) -> tuple[int, float]:
    """Where `row` goes: what waits on the user, then failures, then what runs, each oldest
    first so that rows hold still. The rest is newest first. Pinned rows are no exception:
    the phone keeps those that wait or run in their own groups."""
    updated = row["updated"]
    if row["group"] == NEEDS:
        return (1 if row["state"] == "failed" else 0), updated
    if row["group"] == RUNNING:
        return 2, updated
    return 3, -updated


def _work_branch(record: dict) -> str:
    """The branch of the newest worktree in a `changes.json` record, one still there first."""
    made = record.get("worktrees") or []
    trees = [tree for tree in made if not tree.get("gone")][::-1]
    trees += [record] if "root" in record else []
    trees += [tree for tree in made if tree.get("gone")][::-1]
    for tree in trees:
        branch = tree.get("branch")
        if branch and branch not in (DETACHED, tree.get("base")):
            return branch
    return ""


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
