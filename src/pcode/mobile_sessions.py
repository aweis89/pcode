"""Every session a phone can open, for `pcode mobile`: the running ones and the saved ones.

They come in the groups of Pcode.app's Status view, worked out from what is on disk, and say
whether they are done, for its To Do view (`_Done`). A host only knows that nobody was attached
when it finished, and the app is attached to every session it has open, so what is unread comes
from the app (`_Unread`). A phone also gets a
`mark` that changes with each turn, and remembers itself which of them it has seen.
"""

from __future__ import annotations

import asyncio
import fcntl
import json
import logging
import math
import os
import threading
import time
from collections.abc import Callable, Coroutine
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from pcode import session_changes
from pcode.closing_question import session_ends_asking
from pcode.host_protocol import HostEntry, list_hosts, list_stopped
from pcode.mobile_changes import unfinished
from pcode.mobile_spaces import SpaceIndex
from pcode.notifications import (
    ATTENTION_KINDS,
    AskedQuestion,
    QuestionOption,
    SessionNotification,
    attention_path,
    clear_attention,
    load_attention,
)
from pcode.session_naming import prompt_title
from pcode.sessions import SessionError, SessionInfo, first_prompt, is_open, read_info, session_root
from pcode.worktree import DETACHED

logger = logging.getLogger(__name__)

# The newest sessions a phone gets; what needs the user or runs comes on top of it.
SESSION_LIMIT = 100
# As many older ones come too while they are still to do.
TODO_LIMIT = 300
# Sessions marked done this recently come too, however old, to be found where they went.
JUST_DONE_SECONDS = 3 * 86400.0
# A failure older than this is no longer news.
FAILURE_SECONDS = 3 * 86400.0
# Days without activity after which a session counts as done where Pcode.app never said
# which are, so that a phone doesn't list years of them.
QUIET_DAYS = 3
# How long an answer from Git about unmerged changes is good for.
CHANGES_SECONDS = 60.0
# Cap saved phone choices so the shared files stay small.
_PHONE_CHOICE_LIMIT = 1000

NEEDS, UNREAD, RUNNING, READ = "needs", "unread", "running", "read"


@dataclass(frozen=True)
class Found:
    """A session a phone named: its running host, what is saved of it, or both."""

    entry: HostEntry | None = None
    info: SessionInfo | None = None

    @property
    def directory(self) -> Path:
        return session_root() / self.info.id

    @property
    def session(self) -> str:
        """Its session's ID, empty when it has none yet."""
        return self.info.id if self.info else self.entry.session_id if self.entry else ""

    @property
    def turns(self) -> int:
        """The session's turns rather than its host's, which differ after a /tree rewind."""
        return self.info.turns if self.info else self.entry.turns if self.entry else 0


@dataclass(frozen=True)
class _Choice:
    """A choice sent by a phone, waiting for Pcode.app to absorb it."""

    value: bool
    updated: float
    turns: int = 0


class _PhoneChoices:
    """What phones chose for sessions, in a file of its own beside the app's: `mobile-unread.json`
    says which they marked read or unread, and so on."""

    def __init__(self, name: str, key: str) -> None:
        self._name, self._key = name, key
        self._lock = threading.Lock()

    @property
    def _path(self) -> Path:
        return session_root().parent / self._name

    def load(self) -> dict[str, _Choice]:
        try:
            sessions = json.loads(self._path.read_text())["sessions"]
        except OSError, ValueError, KeyError, TypeError:
            return {}
        choices: dict[str, _Choice] = {}
        for session, item in sessions.items() if isinstance(sessions, dict) else ():
            if isinstance(item, dict) and isinstance(item.get(self._key), bool):
                try:
                    choices[session] = _Choice(
                        item[self._key], float(item["updated"]), int(item.get("turns", 0))
                    )
                except KeyError, TypeError, ValueError:
                    continue
        return choices

    def record(self, value: bool, turns: dict[str, int]) -> None:
        """Save `value` for every session in `turns`, for Pcode.app and every connected phone."""
        path = self._path
        path.parent.mkdir(parents=True, exist_ok=True)
        with self._lock, open(path.with_name(f".{path.name}.lock"), "a+") as lock_file:
            fcntl.flock(lock_file, fcntl.LOCK_EX)
            choices = self.load()
            newest = max((choice.updated for choice in choices.values()), default=0.0)
            # Strictly monotonic so Pcode.app can track what it absorbed with one timestamp.
            updated = max(time.time(), newest + 0.001)
            choices |= {session: _Choice(value, updated, count) for session, count in turns.items()}
            kept = sorted(choices.items(), key=lambda item: item[1].updated, reverse=True)
            payload = {
                "sessions": {
                    session: {
                        self._key: choice.value,
                        "updated": choice.updated,
                        "turns": choice.turns,
                    }
                    for session, choice in kept[:_PHONE_CHOICE_LIMIT]
                }
            }
            temp = path.with_name(f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp")
            temp.write_text(json.dumps(payload, separators=(",", ":")))
            os.replace(temp, path)


_phone_unread = _PhoneChoices("mobile-unread.json", "unread")
_phone_pinned = _PhoneChoices("mobile-pinned.json", "pinned")
_phone_done = _PhoneChoices("mobile-done.json", "done")


@dataclass(frozen=True)
class _Unread:
    """What Pcode.app has as unread (`ReadStateStore.SharedUnread`), plus phone changes
    the app has not absorbed yet (`mobile-unread.json`)."""

    sessions: frozenset[str] = frozenset()
    updated: float = 0.0
    mobile_applied: float = 0.0
    mobile: dict[str, _Choice] = field(default_factory=dict)

    @classmethod
    def load(cls) -> _Unread:
        mobile = _phone_unread.load()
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

    def read_at(self, session: str) -> float:
        """When a phone last read it, 0 if none did."""
        mark = self.mobile.get(session)
        return mark.updated if mark is not None and not mark.value else 0.0

    def has(self, entry: HostEntry | None, session: str, turns: int | None = None) -> bool:
        """Whether `session` is unread, given its host and saved turn count. Unabsorbed phone
        changes override Pcode.app until the app writes `mobile_applied` past them, unless a
        newer turn finished after the phone read it."""
        mark = self.mobile.get(session)
        if mark is not None and mark.updated > self.mobile_applied:
            if mark.value:
                return True
            if entry and entry.unseen and entry.updated > mark.updated:
                return True
            current_turns = turns if turns is not None else (entry.turns if entry else 0)
            return current_turns > mark.turns
        return session in self.sessions or bool(
            entry and entry.unseen and entry.updated > self.updated
        )


@dataclass(frozen=True)
class _Pinned:
    """What Pcode.app has pinned (`HistoryStore.SharedPinned`), plus phone changes the app
    has not absorbed yet (`mobile-pinned.json`)."""

    sessions: frozenset[str] = frozenset()
    mobile_applied: float = 0.0
    mobile: dict[str, _Choice] = field(default_factory=dict)

    @classmethod
    def load(cls) -> _Pinned:
        mobile = _phone_pinned.load()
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
            return mark.value
        return session in self.sessions


@dataclass(frozen=True)
class _DoneMark:
    """What was last decided about whether a session is done (`DoneMark` in Pcode.app)."""

    done: bool
    turns: int
    at: float
    automatic: bool = False
    # Whether its work already needed the user then. None until that is known.
    needs_action: bool | None = None


@dataclass(frozen=True)
class _Done:
    """What Pcode.app has as done (`HistoryStore.SharedDone`), plus phone changes the app
    has not absorbed yet (`mobile-done.json`)."""

    marks: dict[str, _DoneMark] = field(default_factory=dict)
    after_days: int = QUIET_DAYS
    # Sessions whose work needs the user, such as a pull request with failed checks.
    needing_action: frozenset[str] = frozenset()
    # Why the work of a session isn't finished as far as the app's board knows, such as an open
    # pull request.
    open_work: dict[str, str] = field(default_factory=dict)
    # Sessions whose pull request GitHub says is merged.
    merged_work: frozenset[str] = frozenset()

    @classmethod
    def load(cls) -> _Done:
        marks, after_days, applied = {}, QUIET_DAYS, 0.0
        needing_action: frozenset[str] = frozenset()
        open_work: dict[str, str] = {}
        merged_work: frozenset[str] = frozenset()
        try:
            saved = json.loads((session_root().parent / "app-done.json").read_text())
            marks = {
                session: _DoneMark(
                    bool(item["done"]),
                    int(item["turns"]),
                    float(item["at"]),
                    bool(item["automatic"]),
                    item.get("needs_action"),
                )
                for session, item in saved["sessions"].items()
            }
            after_days = int(saved["after_days"])
            needing_action = frozenset(saved.get("needing_action") or ())
            open_work = dict(saved.get("open_work") or {})
            merged_work = frozenset(saved.get("merged_work") or ())
            applied = float(saved.get("mobile_applied") or 0.0)
        except OSError, ValueError, KeyError, TypeError, AttributeError:
            pass  # The app never ran here, or is older than this.
        for session, choice in _phone_done.load().items():
            if choice.updated > applied:
                marks[session] = _DoneMark(choice.value, choice.turns, choice.updated)
        return cls(marks, after_days, needing_action, open_work, merged_work)

    def has(
        self, session: str, turns: int, *,
        updated: float, used: float, failed: bool, in_use: bool, held: Callable[[], bool],
    ) -> bool:  # fmt: skip
        """`SessionDone.isDone` in Pcode.app, for a session with no turn under way. `in_use` ones
        (pinned, waiting on the user, with a command running) are done only by hand, and `held`
        ones may still need the user, so going quiet doesn't make them done."""
        mark = self.marks.get(session)
        marked = mark is not None and mark.done and turns <= mark.turns
        # A turn that fails is not counted, so only the time tells that it came after the mark.
        # Pcode.app keeps a session's own time without its microseconds, hence the second.
        if marked and failed and updated > mark.at + 1:
            marked = False
        needs_action = session in self.needing_action
        # A blocker that came up after the mark brings it back.
        if marked and not mark.automatic and not (needs_action and mark.needs_action is False):
            return True
        if in_use or needs_action:
            return False
        if marked:
            return True
        last = max(mark.at if mark else 0.0, used)
        quiet = self.after_days > 0 and time.time() - last > self.after_days * 86400
        return quiet and not held()

    def since(self, session: str, turns: int, *, used: float) -> float:
        """When a done session was marked so, or else last used (`doneDate` in Pcode.app)."""
        mark = self.marks.get(session)
        return mark.at if mark and mark.done and turns <= mark.turns else used


class SessionIndex:
    """The sessions on this Mac, read again only where they changed."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._saved: dict[str, tuple[int, SessionInfo | None]] = {}
        self._prompts: dict[str, str] = {}
        self._branches: dict[str, tuple[int, str]] = {}
        self._attentions: dict[str, tuple[tuple[int, int, int], SessionNotification | None]] = {}
        # Whether a session's last message asks the user something, by when it was last saved.
        self._asking: dict[str, tuple[str, bool]] = {}
        # Why a session's changes aren't finished, by its record and when Git was asked.
        self._unfinished: dict[str, tuple[int, float, str]] = {}
        self._to_ask: set[str] = set()
        self._is_asking = False
        # Which session a host ran, for a phone that opened it before it had one.
        self._session_of: dict[str, str] = {}
        self._spaces = SpaceIndex()
        # The first message of each session being made for a phone, by host, until it is taken.
        self._beginning: dict[str, str] = {}

    def begin(self, host: str, text: str) -> None:
        """List the new session of `host` as running, named after `text`. Its host is idle
        until it has that message, and would be listed as one to do meanwhile."""
        self._beginning[host] = text

    def settle(self, host: str) -> None:
        """From now on, list the session of `host` as it says itself."""
        self._beginning.pop(host, None)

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
        if self._attentions:
            self._attentions = {k: v for k, v in self._attentions.items() if k in seen}
        return {name: info for name, (_, info) in seen.items() if info is not None}

    def _hosts(self) -> list[HostEntry]:
        hosts = list_hosts()
        self._session_of.update({host.id: host.session_id for host in hosts if host.session_id})
        return hosts

    def listing(self) -> tuple[list[dict], list[dict]]:
        """The sessions to list, and the Spaces of Pcode.app that they can be narrowed to."""
        with self._lock:  # Once for both, as another phone's poll can read newer Spaces.
            return self._rows(), self._spaces.rows()

    def rows(self) -> list[dict]:
        """The sessions to list, in the order of Pcode.app within each group (`_place`)."""
        with self._lock:
            return self._rows()

    def _rows(self) -> list[dict]:
        self._spaces.refresh()
        # Before the hosts are read: one that took its message since is still read as idle.
        beginning = dict(self._beginning)
        infos, hosts = self._infos(), self._hosts()
        unread, pinned, done = _Unread.load(), _Pinned.load(), _Done.load()
        idled = {entry.session_id: entry for entry in list_stopped()}
        running = {host.session_id for host in hosts}
        rows = [
            self._row(
                host,
                info := infos.get(host.session_id),
                unread.has(host, host.session_id, info.turns if info is not None else None),
                pinned.has(host.session_id),
                done,
                unread.read_at(host.session_id),
                beginning.get(host.id),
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
            done_at = done.since(info.id, info.turns, used=0.0)
            just_done = time.time() - done_at < JUST_DONE_SECONDS
            listed = number < SESSION_LIMIT or unseen or is_pinned or just_done
            if listed or number < SESSION_LIMIT + TODO_LIMIT:
                row = self._row(None, info, unseen, is_pinned, done, unread.read_at(info.id))
                if listed or row.get("done") is False:
                    rows.append(row)
        return sorted(rows, key=_place)

    def set_unread(self, identity: str, unread: bool, mark: str | None = None) -> bool:
        """Record that a phone marked `identity` read or unread. False if unknown."""
        found = self.find(identity)
        if not (session := found.session):
            return False
        # A newer reply may have arrived while the read receipt was in flight. Refresh the
        # phone's list without acknowledging a turn the reader never saw. Older clients
        # send no mark; explicitly marking unread is safe even if the turn has changed.
        if unread or mark is None or self._mark(found) == mark:
            _phone_unread.record(unread, {session: found.turns})
        return True

    def set_pinned(self, identity: str, pinned: bool) -> bool:
        """Record that a phone pinned or unpinned `identity`. False if unknown."""
        found = self.find(identity)
        if not (session := found.session):
            return False
        _phone_pinned.record(pinned, {session: found.turns})
        return True

    def set_done(self, marks: dict[str, str | None], done: bool) -> bool:
        """Record that a phone marked sessions done, which also reads them, or put them back in
        To Do. `marks` says which turn of each it saw: one that has moved on since stays.
        False if none is known."""
        with self._lock:
            hosts, infos = self._hosts(), self._infos()
            named = [(self._find(name, hosts, infos), mark) for name, mark in marks.items()]
        turns = {
            found.session: found.turns
            for found, mark in named
            if found.session and (not done or mark is None or self._mark(found) == mark)
        }
        if turns:
            _phone_done.record(done, turns)
            if done:
                _phone_unread.record(False, turns)
        return any(found.session for found, _ in named)

    def _asks(self, info: SessionInfo) -> bool:
        known = self._asking.get(info.id)
        if known is None or known[0] != info.updated:
            known = info.updated, session_ends_asking(session_root() / info.id)
            self._asking[info.id] = known
        return known[1]

    def _changes(self, session: str) -> str:
        """Why `session`'s own changes aren't finished: uncommitted, or not merged yet."""
        directory = session_root() / session
        try:
            changed = (directory / session_changes.FILE).stat().st_mtime_ns
        except OSError:
            return ""
        known = self._unfinished.get(session)
        if known is None or known[0] != changed:
            # What the record says will do until Git has answered.
            reason = unfinished(session_changes.load(directory) or {}, ask=False)
            known = self._unfinished[session] = changed, -math.inf, reason
        # Once finished it stays so, until the session changes more.
        if known[2] and time.monotonic() - known[1] > CHANGES_SECONDS:
            self._to_ask.add(session)
            # From now on, so that the next poll doesn't ask again meanwhile.
            self._unfinished[session] = changed, time.monotonic(), known[2]
            if not self._is_asking:
                self._is_asking = True
                threading.Thread(target=self._ask_git, daemon=True).start()
        return known[2]

    def _ask_git(self) -> None:
        """Ask Git about the changes in `_to_ask`, one session at a time and without the lock:
        it can be slow, and a phone may be opening a session or answering a question."""
        while True:
            with self._lock:
                if not self._to_ask:
                    self._is_asking = False
                    return
                session = self._to_ask.pop()
                changed, _, reason = self._unfinished[session]
            try:
                reason = unfinished(session_changes.load(session_root() / session) or {})
            except Exception:
                logger.exception("Could not tell whether the changes of %s are merged", session)
            with self._lock:
                if self._unfinished[session][0] == changed:
                    self._unfinished[session] = changed, time.monotonic(), reason

    def _hold(self, session: str, info: SessionInfo | None, done: _Done) -> str:
        """Why a session may still need the user, empty when nothing says so. Whether it is
        unread the phone knows by itself."""
        if reason := done.open_work.get(session):
            return reason
        # A squash merge can look unmerged to Git, until it is fetched.
        if session not in done.merged_work and (reason := self._changes(session)):
            return reason
        return "Ended with a question" if info and self._asks(info) else ""

    def question(self, identity: str) -> dict | None:
        """The open `ask_user` question waiting on `identity`, or None."""
        with self._lock:
            session = self._session_id(identity)
            if not session:
                return None
            return _question_payload(self._attention(session), session)

    def dismiss_question(self, identity: str, question_id: str = "") -> bool:
        """Clear an open `ask_user` question if it still matches `question_id`.

        Idempotent if another device already answered or dismissed it; False only if the
        session itself is unknown.
        """
        with self._lock:
            found = self._find(identity, self._hosts(), self._infos())
            session = found.session
            if not session:
                return False
            flag = load_attention(session_root(), session)
            if flag is not None and flag.kind == "question":
                expected_id = _question_id(flag, session)
                if question_id and expected_id == question_id:
                    clear_attention(session_root(), session)
            self._attentions.pop(session, None)
            return True

    def _session_id(self, identity: str) -> str:
        """Resolve a host or session ID to its session directory name in O(1) when known."""
        if not identity:
            return ""
        if mapped := self._session_of.get(identity):
            return mapped
        path = attention_path(session_root(), identity)
        if path is not None and path.parent.is_dir():
            return path.parent.name
        hosts = self._hosts()
        if mapped := self._session_of.get(identity):
            return mapped
        entry = next((h for h in hosts if identity in (h.id, h.session_id)), None)
        return entry.session_id if entry and entry.session_id else ""

    def _attention(self, session: str) -> SessionNotification | None:
        """Read `attention.json` for `session`, cached by `(mtime_ns, ino, size)`."""
        path = attention_path(session_root(), session)
        if path is None:
            return None
        try:
            st = path.lstat()
        except OSError:
            self._attentions.pop(session, None)
            return None
        key = (st.st_mtime_ns, st.st_ino, st.st_size)
        known = self._attentions.get(session)
        if known is None or known[0] != key:
            known = key, load_attention(session_root(), session)
            self._attentions[session] = known
        return known[1]

    def _mark(self, found: Found) -> str:
        with self._lock:
            return self._row(found.entry, found.info, False)["mark"]

    def find(self, identity: str) -> Found:
        """The session with this session or host ID, neither of which need be running."""
        with self._lock:
            return self._find(identity, self._hosts(), self._infos())

    def _find(self, identity: str, hosts: list[HostEntry], infos: dict[str, SessionInfo]) -> Found:
        session = self._session_of.get(identity, identity)
        entry = next((h for h in hosts if identity in (h.id, h.session_id)), None) or next(
            (h for h in hosts if h.session_id == session), None
        )
        if entry is not None:
            session = entry.session_id
        # Only a listed name becomes a path.
        return Found(entry, infos.get(session))

    def _row(
        self,
        host: HostEntry | None,
        info: SessionInfo | None,
        unseen: bool,
        pinned: bool = False,
        done: _Done | None = None,
        read_at: float = 0.0,
        beginning: str | None = None,
    ) -> dict:
        """`beginning` is the first message of a session whose host has yet to take it."""
        updated = host.updated if host else _timestamp(info.updated)
        status = info.status if info else "new"
        if host is not None:
            working = beginning is not None or host.state in ("starting", "working")
        else:  # In a terminal with no host, or cut off with its process.
            working = status == "running" and is_open(session_root() / info.id)
        failed = not working and (
            status in ("failed", "interrupted") or (status == "running" and host is None)
        )
        session = info.id if info else host.session_id
        flag = self._attention(session) if session else None
        needs_attention = flag is not None and flag.kind in ATTENTION_KINDS
        if (host and host.waiting_for_user) or needs_attention:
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
            if beginning is not None and state == "idle":
                state = "starting"
        project = Path((info.project or info.workspace) if info else host.workspace)
        forked_from = (host.forked_from if host else "") or (info.forked_from if info else "") or ""
        row = {
            "id": (info.id if info else host.session_id) or host.id,
            "host": host.id if host else "",
            "title": self._title(host, info, beginning or ""),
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
        # Left out while a turn runs or waits on the user, when it can't be decided, and for
        # a session not saved yet.
        if done and session and not working and not (host and host.waiting_for_user):
            saved = _timestamp(info.updated) if info else host.updated
            turns = info.turns if info else host.turns
            in_use = group in (NEEDS, RUNNING)
            row["done"] = done.has(
                session,
                turns,
                updated=saved,
                used=max(saved, read_at),
                failed=failed,
                in_use=pinned or in_use,
                held=lambda: unseen or bool(self._hold(session, info, done)),
            )
            if row["done"]:
                row["done_at"] = done.since(session, turns, used=saved)
            mark = done.marks.get(session)
            if row["done"] and not (mark and mark.done):
                row["quiet"] = True  # By itself, so a draft on the phone holds it back.
            # Also of a failure, which the phone can clear by itself.
            if not (row["done"] or pinned) and (failed or not in_use):
                reason = self._hold(session, info, done)
                if not reason and failed and not in_use:
                    reason = "The last turn failed"
                if reason:
                    row["held"] = reason
        if forked_from:
            row["forked_from"] = forked_from
        if group == RUNNING:
            if not working:
                row["activity"] = "command"
            else:
                row["activity"] = "quiet" if host and host.quiet_since else "active"
        # Until it is saved, the project is only its host's folder, which can be a worktree.
        if info:
            row["spaces"] = self._spaces.of(str(project))
        if info and (branch := self._branch(info.id)):
            row["branch"] = branch
        if session and (question := _question_payload(flag, session)):
            row["question"] = question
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

    def _title(self, host: HostEntry | None, info: SessionInfo | None, beginning: str) -> str:
        if host is not None and host.title:
            return host.title
        if title := prompt_title(beginning):
            return title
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


def _question_id(flag: SessionNotification, session: str) -> str:
    # Phone drafts use positions within the remaining list. Never reuse a draft
    # after a partial answer changes what those positions mean.
    identity = flag.id or (f"question:{session}" if session else "")
    return f"{identity}:{len(flag.sent_answers)}" if flag.sent_answers else identity


def _question_payload(flag: SessionNotification | None, session: str = "") -> dict | None:
    """Wire payload for an open `ask_user` question, matching macOS `SessionAttention.asks`."""
    if flag is None or flag.kind != "question":
        return None
    asks = flag.questions or (
        AskedQuestion(
            question=flag.question or flag.message,
            options=tuple(QuestionOption(label) for label in flag.options),
        ),
    )
    topics = ", ".join(item.header or item.question for item in asks)
    repeats = len(asks) == 1 and asks[0].question.startswith(flag.message)
    context = "" if (not flag.message or flag.message == topics or repeats) else flag.message
    return {
        "id": _question_id(flag, session),
        "partial": bool(flag.sent_answers),
        "context": context,
        "created_at": flag.created_at,
        "questions": [
            {
                "question": item.question,
                "header": item.header,
                "multi_select": item.multi_select,
                "options": [
                    {
                        "label": opt.label,
                        "description": opt.description,
                        "recommended": opt.recommended,
                    }
                    for opt in item.options
                ],
            }
            for i, item in enumerate(asks)
            if str(i) not in flag.sent_answers
        ],
    }


async def follow_question(
    index: SessionIndex,
    identity: str,
    send: Callable[[dict | None], Coroutine],
    poll_seconds: float = 0.5,
) -> None:
    """Push `identity`'s active `ask_user` question on open and whenever it changes."""
    sentinel = object()
    sent: object = sentinel
    while True:
        current = await asyncio.to_thread(index.question, identity)
        if current != sent:
            await send(current)
            sent = current
        await asyncio.sleep(poll_seconds)
