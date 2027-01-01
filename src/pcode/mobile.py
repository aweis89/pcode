"""`pcode mobile`: the running sessions, served to the iPhone app over one WebSocket.

Session hosts speak a protocol whose version has to match exactly, on one Unix
socket each. A phone can have neither: its app updates on its own schedule and
reaches the Mac through one connection. So this process watches the hosts and
sends plain rows that are already reduced for display.

It attaches as a transcript observer, and sends and stops through calls that need
no terminal. So a phone never counts as one: nothing is marked seen, and no
approval is routed to it. What it does do is keep a session it used running for a
while (`_Keeper`), since a host with no terminal stops seconds after its answer.

It listens on loopback and every connection first proves which phone it is, with a key of
that phone's own (`pcode.mobile_access`). All of it is encrypted between the two
(`pcode.mobile_channel`). Messages are one JSON object each. From the server:

    {"type": "hello", "version": 2, "upload_limit": int,   # bytes in one attached file
     "pings": true,                                     # it answers a "ping"
     "usage": true,                                     # and a "usage"
     "fork": true,                                      # and a "fork"
     "edit": true,                                      # and an "edit"
     "read_sync": true,                                 # and syncs read/unread with the Mac
     "pin_sync": true,                                  # and syncs pinned sessions with the Mac
     "done_sync": true,                                 # and which sessions are done
     "reports": true,                                   # and takes a "report"
     "questions": true,                                 # and pushes/dismisses `ask_user` questions
     "options": true,                                   # and an "options"
     "addresses": [url]}                                # where else it is, the best first
    {"type": "sessions", "sessions": [{"id", "title", "group", "mark", ...}],
     "spaces": [{"id", "name", "icon", "color"}]}       # `pcode.mobile_sessions`, and the
                                                        # Spaces that a session's "spaces" name
                                                        # (`pcode.mobile_spaces`)
    {"type": "transcript", "session": id, "rows": [...], "truncated": bool}
    {"type": "rows", "session": id, "rows": [...],      # new rows, or changed ones by id
     "appended": {id: str}}                             # and what to add to the text of
                                                        # others, for an app that "appends"
    {"type": "status", "session": id, "working": bool, "queued": [str]}
    {"type": "ended", "session": id, "message": str}
    {"type": "projects", "projects": [{"path", "name", "spaces": [id]}]}
                                                        # where a session can start
    {"type": "models", "models": [{"id", "detail", "effort": bool}],
     "efforts": [str], "frequent": [str]}
    {"type": "model", "session": id, "model": str, "choice": str, "effort": str}
                                                        # `choice` is what was picked: the
                                                        # model, "auto" or "team:NAME"
    {"type": "changes", "session": id, "added": int, "removed": int, "count": int,
     "state": str, "base": str, "files": [...], "pulls": [...],
     "ci": {...} | null}                                # `pcode.mobile_changes`, and again as
                                                        # that changes. `ci` is what
                                                        # `pcode.commit_ci` prints
    {"type": "question", "session": id, "question": {...} | null}   # open `ask_user` card
    {"type": "done", "tag": str, "error": str}          # "" when the host took it;
                                                        # for a start or fork, "session": id too
                                                        # (and "draft": str if a running turn's
                                                        # prompt was handed back on a tip fork);
                                                        # for an upload's end, "file": how
                                                        # a message's text names it;
                                                        # for a diff, "patch": str and
                                                        # "cut": whether there is more;
                                                        # for a file, "data": base64 and
                                                        # "bytes": how long all of it is;
                                                        # for usage, "plans": [{"provider",
                                                        # "name", "at", "error", "windows",
                                                        # "groups"}] (`auto_model.plan_usage`),
                                                        # "profile": canonical id, and
                                                        # "profiles": [{"id", "name"}];
                                                        # for options, "options": what
                                                        # `mobile_options.start_options` says

From the app:

    {"type": "models"}                                  # refresh the order when picking
    {"type": "ping", "tag": str}                        # a "done" at once. The WebSocket's
                                                        # own pings only reach a relay
    {"type": "open", "session": id, "appends": bool}    # replaces the one open before
    {"type": "close"}
    {"type": "send", "session": id, "tag": str, "text": str}
    {"type": "edit", "session": id, "turn": id, "tag": str, "text": str}
    {"type": "stop", "session": id, "tag": str}
    {"type": "options", "project": path, "model": str, "tag": str}   # what a start would get
    {"type": "start", "project": path, "tag": str, "text": str}   # its first message; optional
                                                        # "model", "effort" and
                                                        # "context_limit": tokens
    {"type": "fork", "session": id, "tag": str}         # optional "turn", "text",
                                                        # "model" and "effort"
    {"type": "tune", "session": id, "tag": str, "model": str, "effort": str}
                                                        # either may be left out
    {"type": "upload", "file": id, "tag": str, "data": base64}    # its pieces in order;
                                                        # "name" on the last one saves it
    {"type": "diff", "session": id, "tag": str, "file": id}       # one of its `changes`
    {"type": "file", "session": id, "tag": str, "path": str, "offset": int, "stamp": str}
                                                        # a piece of one of its `media`
    {"type": "source", "session": id, "tag": str, "path": str, "offset": int, "stamp": str}
                                                        # or of one of its `sources`
    {"type": "usage", "tag": str, "refresh": bool, "profile": str}
                                                        # as last read, or read again first;
                                                        # "profile" is optional (default profile)
    {"type": "read", "session": id, "unread": bool, "tag": str, "mark"?: str}   # sync with the Mac
    {"type": "pin", "session": id, "pinned": bool, "tag": str}    # sync pin/unpin to the Mac
    {"type": "finish", "sessions": [{"session": id, "mark"?: str}], "done": bool, "tag": str}
                                                        # mark them done, or to do again
    {"type": "report", "file": str, "name": str, "tag": str}      # a crash of the app: what was
                                                        # sent as an "upload" without a name
    {"type": "dismiss_question", "session": id, "id": str, "tag": str}  # clear open `ask_user`

Files stay on the Mac until the phone asks for them. A finished `answer` showing files
or a `prompt` with pasted pictures has `media`, one entry for each:

    {"path": as written, "bytes": int, "stamp": str}    # with "width" and "height" when a
                                                        # picture says, "title" for a page
    {"path": as written, "missing": why}                # "refused": true when it is no use
                                                        # to try again
    {"path": as written, "pending": true}               # not looked at yet: the row comes
                                                        # again once it was

The app asks for the next piece once it has the one before. `stamp` changes with the
file, and asking with an old one gets an `error` and the file's `media` entry as it is
now. A pcode without `media` never answers `file`, so only ask for what a row lists.

A row whose words name files of the project has `sources`, each `text` in it that does:

    {"text": str, "path": str, "line": int, "end": int, "at": seconds}   # "line" and "end"
                                                        # when it says; `at` is when

The phone asks for a `source` by that `path` once it is tapped, without a `stamp` or with
the one of a copy it has. The answer's `source` has "stamp", "name" (the path to show),
"modified" (seconds), "moved" when its worktree is gone and this is the main checkout's,
"same" when the copy still does, and "changed" when it did since the piece before.

A session is named by its own ID or its host's. One that is not running is shown from
its journal, and a message (or another model) starts it again.

A message sent while the session works joins the running turn, as Enter does on
the Mac; `queued` lists it until then.
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import logging
import platform
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Coroutine
from http import HTTPStatus
from pathlib import Path

from websockets.exceptions import ConnectionClosed

from pcode import mac_privacy, mobile_access, mobile_relay, mobile_reports
from pcode.host_protocol import (
    LINE_LIMIT,
    HostEntry,
    code_fingerprint,
    dumps,
    list_hosts,
    read_message,
    socket_path,
)
from pcode.host_protocol import _alive as alive
from pcode.mobile_changes import SessionChanges, follow
from pcode.mobile_channel import Broken, Channel
from pcode.mobile_files import AnswerFiles, describe
from pcode.mobile_network import CHALLENGE, MAX_CHALLENGE, REFUSAL
from pcode.mobile_options import (
    TUNE_SECONDS,
    limit_context,
    start_options,
    start_problem,
    tune,
    validate_tune,
)
from pcode.mobile_phones import Phones
from pcode.mobile_sessions import Found, SessionIndex, follow_question
from pcode.mobile_sources import SourceFiles, named_in
from pcode.mobile_spaces import SpaceIndex
from pcode.mobile_transcript import Transcript
from pcode.mobile_uploads import MAX_UPLOAD_BYTES, UploadError, Uploads, save
from pcode.mobile_usage import UsageReader
from pcode.sessions import session_root

logger = logging.getLogger(__name__)

VERSION = 2
DEFAULT_PORT = 8790
SESSION_POLL_SECONDS = 2.0
# How soon an open session that started or stopped elsewhere is noticed.
FOLLOW_SECONDS = 1.0
# Streamed text is merged for this long, so a fast reply is a few frames a second.
FLUSH_SECONDS = 0.1
# The rows a phone gets on opening a session. Older turns lose their steps first.
ROW_LIMIT = 400
PROJECT_LIMIT = 40
SCRATCH = Path("/tmp")
# How long a session stays up after a phone last opened, messaged or started it.
KEEP_SECONDS = 3600.0
KEEP_CHECK_SECONDS = 30.0
# How often the background service looks for a newer pcode.
UPDATE_SECONDS = 60.0
# How many connections may be about to say who they are.
MAX_STRANGERS = 16
# Making a worktree and running its setup script can take minutes.
START_SECONDS = 300.0
# How long an answer waits for what is known of its files. A disk can be asleep.
LOOK_SECONDS = 1.0
# After this a disk isn't going to answer.
READ_SECONDS = 20.0
# A phone answers a ping only after what was sent before it, which can be a long conversation.
PONG_SECONDS = 60.0
# How long a new session waits for the list of projects: a folder on a lost disk never answers.
PROJECT_SECONDS = 30.0


def list_projects() -> list[dict]:
    """The projects with a saved session, the last used first, and the Spaces each is in."""
    from pcode.sessions import list_sessions

    # Scratch folders, and pcode's own (the Conductor's), are not projects.
    folders = SCRATCH, Path(tempfile.gettempdir()), mobile_access.state_dir()
    skipped = [folder.resolve() for folder in folders]
    found: dict[str, dict] = {}
    spaces = SpaceIndex()
    spaces.refresh()
    for info in list_sessions():
        path = info.project or info.workspace
        if path in found or not Path(path).is_dir():
            continue
        if any(Path(path).resolve().is_relative_to(folder) for folder in skipped):
            continue
        found[path] = {"path": path, "name": Path(path).name, "spaces": spaces.of(path)}
        if len(found) == PROJECT_LIMIT:
            break
    return list(found.values())


def list_usage(refresh: bool) -> list[dict]:
    """What each signed-in plan has used of its limits."""
    from pcode.auto_model import plan_usage

    return plan_usage(refresh=refresh)


def list_models() -> list[dict]:
    """What a session can run on: Auto and teams, then the newest of each model family,
    the provider last used first."""
    from pcode import auto_model
    from pcode.models import active_providers, latest_models, model_catalog
    from pcode.preferences import effort_setting
    from pcode.teams import list_teams

    providers = active_providers(None)
    found = []
    if choice := auto_model.preview(providers):
        found.append({"id": auto_model.AUTO, "detail": f"Now {choice['model']}", "effort": True})
    for team in list_teams().values():
        found.append(
            {"id": team.spec, "detail": f"{team.lead} \u2192 {team.worker}", "effort": True}
        )
    for model in latest_models(model_catalog(providers)):
        found.append({"id": model, "detail": "", "effort": effort_setting(model) is not None})
    return found


def refresh_models() -> None:
    """Ask the CLIs that know their account's models for them, unless asked lately."""
    from pcode import account_models
    from pcode.models import active_providers

    account_models.refresh(active_providers(None))


def _saved_state(found: Found) -> tuple[bool, int, str]:
    """Whether a session with no host works in a terminal, and what changes as it does."""
    from pcode.sessions import is_open

    try:
        size = (found.directory / "transcript.jsonl").stat().st_size
    except OSError:
        size = 0
    working = found.info.status == "running" and is_open(found.directory)
    return working, size, found.info.updated


def model_message(state: dict) -> dict:
    """What a session runs on, from its host's welcome or a `session_metadata` call."""
    choice = state.get("model") or ""
    if state.get("auto"):
        choice = "auto"
    elif team := state.get("team"):
        choice = f"team:{team['name']}"
    effort = state.get("effort") or ""
    return {
        "model": state.get("model") or "",
        "choice": choice,
        "effort": "" if effort == "n/a" else effort,
    }


class StartError(Exception):
    """Why a session could not be started, for the phone to show."""


async def _check_readable(folder: Path) -> None:
    """Refuse a project macOS keeps this service from reading, which would hang unexplained.

    The permission is the service's own: Pcode.app may read the same folder. Trying
    raises the prompt on the Mac, so the next try works once it is allowed.
    """
    if (name := await asyncio.to_thread(mac_privacy.guarded, folder)) is None:
        return
    found = await asyncio.to_thread(mac_privacy.access, folder)
    if found == mac_privacy.WAITING:
        raise StartError(
            f"Your Mac is asking whether to let pcode's phone service read your {name} folder. "
            "The prompt may call it Python. Click Allow there, then try again."
        )
    if found == mac_privacy.DENIED:
        raise StartError(
            f"macOS doesn't let pcode's phone service read your {name} folder. On your Mac, open "
            "System Settings > Privacy & Security > Files & Folders, allow it for Python, then "
            "try again."
        )


async def _spawn_host(folder: Path, *options: str) -> dict:
    """Start a host from `folder` as a pane in Pcode.app would; what it printed.

    In a process of its own: a project's profile and settings are applied to the
    whole process, and this one serves every project.
    """
    from pcode.remote import workspace_env

    await _check_readable(folder)
    env, problem = await asyncio.to_thread(workspace_env, folder)
    if problem:
        # Without it the session would run on this process's keys and tokens.
        raise StartError(f"This project's environment did not load: {problem}")
    process = await asyncio.create_subprocess_exec(
        *(
            sys.executable,
            "-P",
            "-m",
            "pcode.cli",
            "--host",
            "--spawn-only",
            *options,
        ),
        cwd=folder,
        env=env,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        output, _ = await asyncio.wait_for(process.communicate(), START_SECONDS)
    except TimeoutError:
        process.kill()
        await process.wait()
        raise StartError("pcode took too long to start a session.") from None
    try:
        reply = json.loads(output.decode().strip().splitlines()[-1])
    except ValueError, IndexError:
        raise StartError("pcode could not start a session.") from None
    if "trust" in reply:
        raise StartError(
            "This project runs its own code when a session starts, and you have not trusted "
            "it yet. Open a session in it on your Mac and answer the question there first."
        )
    if missing := reply.get("missing_project"):
        raise StartError(f"This session's project folder {missing} is no longer on your Mac.")
    if error := reply.get("error"):
        raise StartError(error)
    return reply


async def start_session(project: str, model: str = "") -> HostEntry:
    """A new session in `project`, once it has finished starting."""
    from pcode.remote import HostError, stop_entry
    from pcode.rpc import RemoteError

    options = ("--model", model) if model else ()
    entry, error = await _started(
        await _spawn_host(Path(project), "--workspace", project, *options)
    )
    if error:
        with contextlib.suppress(HostError, RemoteError, OSError):
            await stop_entry(entry)
        raise StartError(f"This session could not start: {error}")
    return entry


async def resume_session(found: Found) -> HostEntry:
    """A saved session running again, once it has finished starting.

    One whose model does not work is returned too: another model is what starts it.
    `_Keeper.resume` makes sure there is only one at a time.
    """
    from pcode.remote import HostError, stop_entry
    from pcode.rpc import RemoteError
    from pcode.sessions import is_open

    if await asyncio.to_thread(is_open, found.directory):
        raise StartError("This session is open in a terminal on your Mac. Continue it there.")
    folders = Path(found.info.workspace), Path(found.info.project or found.info.workspace)
    folder = next((folder for folder in folders if folder.is_dir()), Path.home())
    entry, _ = await _started(await _spawn_host(folder, "--continue", found.info.id))
    if entry.session_id not in ("", found.info.id):
        # Something else opened it first, so this host went on with a copy.
        with contextlib.suppress(HostError, RemoteError, OSError):
            await stop_entry(entry)
        raise StartError("This session was just opened on your Mac. Try again.")
    return entry


def _log_made(what: str, identity: str, error: str, started: float) -> None:
    """Not the error itself: it can name a project's folder."""
    outcome = "with a problem" if error else "without a problem"
    seconds = time.monotonic() - started
    logger.info("%s as %s in %.1f s, %s", what, identity or "nothing", seconds, outcome)


async def fork_session(
    found: Found,
    *,
    turn: str = "",
    keep_turn: bool = False,
    allows_startup_error: bool = False,
) -> tuple[HostEntry, str]:
    """A new session forked from `found`, and any running-turn prompt handed back as a draft.

    Copies lock-free via `pcode --fork`, so `found` can be running a turn right now.
    """
    from pcode.remote import HostError, stop_entry
    from pcode.rpc import RemoteError

    folders = Path(found.info.workspace), Path(found.info.project or found.info.workspace)
    folder = next((folder for folder in folders if folder.is_dir()), Path.home())
    options = ["-c", found.info.id, "--fork", "--worktree"]
    if turn:
        options += ["--fork-turn", turn]
    if keep_turn:
        options.append("--fork-keep-turn")
    entry, state = await _started_state(await _spawn_host(folder, *options))
    error = state.get("startup_error") or ""
    if error and not allows_startup_error:
        with contextlib.suppress(HostError, RemoteError, OSError):
            await stop_entry(entry)
        raise StartError(f"This session could not start: {error}")
    return entry, str(state.get("fork_draft") or "")


async def _started_state(spawned: dict) -> tuple[HostEntry, dict]:
    """The host `_spawn_host` started, once it has finished, and its `peek` state."""
    from pcode.remote import HostError, request_host
    from pcode.rpc import RemoteError

    deadline = time.monotonic() + START_SECONDS
    listed = False
    while time.monotonic() < deadline:
        entries = await asyncio.to_thread(list_hosts)
        entry = next((entry for entry in entries if entry.id == spawned["id"]), None)
        if entry is not None:
            listed = True
            try:
                state = await request_host(entry, "peek")
            except HostError, RemoteError, OSError:
                state = {"startup_pending": True}  # Its socket comes after its entry.
            if not state.get("startup_pending"):
                return entry, state
        elif listed or not alive(spawned["pid"]):
            raise StartError(f"The session stopped while starting. See {spawned['log']}")
        await asyncio.sleep(0.1)
    raise StartError(f"The session is taking too long to start. See {spawned['log']}")


async def _started(spawned: dict) -> tuple[HostEntry, str]:
    """The host `_spawn_host` started, once it has finished, and why it can't answer if so."""
    entry, state = await _started_state(spawned)
    return entry, state.get("startup_error") or ""


class _Keeper:
    """Keeps the sessions phones use running, by staying connected to their hosts.

    A host with no terminal stops seconds after its last answer, which would be gone
    before a phone in a pocket is looked at again. A connection holds it without
    counting as a terminal.
    """

    def __init__(self) -> None:
        self._until: dict[str, float] = {}
        self._tasks: dict[str, asyncio.Task] = {}
        self._running: set[asyncio.Task] = set()
        self._resuming: dict[str, asyncio.Task] = {}

    def run(self, coroutine) -> asyncio.Task:
        """Run what must outlive the phone's connection."""
        task = asyncio.create_task(coroutine)
        self._running.add(task)
        task.add_done_callback(self._running.discard)
        return task

    async def resume(self, found: Found) -> HostEntry:
        """`resume_session`, shared by all who ask meanwhile: a second host would go on
        with a copy of the session."""
        identity = found.info.id
        task = self._resuming.get(identity)
        if task is None:
            task = self._resuming[identity] = self.run(resume_session(found))
            task.add_done_callback(lambda _: self._resuming.pop(identity, None))
        entry = await asyncio.shield(task)
        self.keep(entry)
        return entry

    @property
    def busy(self) -> bool:
        """Whether a session is being started."""
        return bool(self._running)

    def keep(self, entry: HostEntry) -> None:
        self._until[entry.id] = time.monotonic() + KEEP_SECONDS
        if entry.id not in self._tasks:
            self._tasks[entry.id] = asyncio.create_task(self._hold(entry))

    def renew(self, identity: str) -> None:
        """A phone is still showing this session."""
        if identity in self._until:
            self._until[identity] = time.monotonic() + KEEP_SECONDS

    async def _hold(self, entry: HostEntry) -> None:
        from pcode.remote import HostError, _host_peer

        try:
            async with _host_peer(entry, hold=True) as peer:
                while time.monotonic() < self._until[entry.id]:
                    with contextlib.suppress(TimeoutError):
                        await asyncio.wait_for(peer.closed.wait(), KEEP_CHECK_SECONDS)
                        return
                    # The time runs from the end of its last turn, however long that took.
                    entries = await asyncio.to_thread(list_hosts)
                    if any(now.id == entry.id and now.state == "working" for now in entries):
                        self.renew(entry.id)
        except HostError, OSError:
            pass
        finally:
            del self._tasks[entry.id], self._until[entry.id]

    async def close(self) -> None:
        tasks = [*self._tasks.values(), *self._running]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def _projects() -> list[dict]:
    try:
        return await asyncio.to_thread(list_projects)
    except Exception:
        logger.exception("Could not list the projects")
        return []  # The sessions still work.


class _Connection:
    """One phone: the session list, and the transcript it has open."""

    def __init__(
        self,
        channel: Channel,
        keeper: _Keeper,
        index: SessionIndex,
        addresses: list[str] | None = None,
        usage: UsageReader | None = None,
        phone: str = "",
    ) -> None:
        self.channel = channel
        self._phone = phone
        self._addresses = addresses or []
        self._index = index
        self._keeper = keeper
        self._usage = usage or UsageReader()
        self._following: asyncio.Task | None = None
        # When the phone asked for the open session, until it has the conversation.
        self._asked: float | None = None
        # What the open session changed, once that was looked up.
        self._changes: SessionChanges | None = None
        self._following_changes: asyncio.Task | None = None
        self._following_question: asyncio.Task | None = None
        # The last request for each session, which the next one waits for.
        self._acting: dict[str, asyncio.Task] = {}
        self._syncing: asyncio.Task | None = None
        self._sessions_lock = asyncio.Lock()
        self._sent_sessions: tuple[list[dict], list[dict]] | None = None
        self._models: list[dict] = []
        self._uploads = Uploads()
        # Files shown by the open session, which are all the phone may ask for.
        self._files = AnswerFiles("")
        # And those its words name, which the phone asks for when they are tapped.
        self._sources = SourceFiles("", index.find)
        self._looking = asyncio.Semaphore(4)
        self._looks: set[asyncio.Task] = set()
        # Whether the app adds to a row by itself, and the rows still being written as it has them.
        self._appends = False
        self._written: dict[str, dict] = {}

    async def send(self, **message) -> None:
        await self.channel.send(json.dumps(message, ensure_ascii=False))

    def _spawn(self, coroutine) -> asyncio.Task:
        """Run it beside the connection, which ends if it fails: the app then reconnects,
        where one half still running would leave it showing old rows as live."""

        async def supervised():
            try:
                await coroutine
            except ConnectionClosed:
                pass
            except Exception:
                logger.exception("The phone's connection failed")
                await self.channel.close(1011)

        return asyncio.create_task(supervised())

    async def run(self) -> None:
        await self.send(
            type="hello", version=VERSION, upload_limit=MAX_UPLOAD_BYTES, pings=True,
            usage=True, fork=True, edit=True, read_sync=True, pin_sync=True, done_sync=True,
            reports=True, questions=True, posters=True, options=True, addresses=self._addresses,
        )  # fmt: skip
        # Not waited for: a folder can be slow to look at, and pings want an answer.
        projects = asyncio.create_task(_projects())
        self._spawn(self._send_projects(projects))
        sessions = self._spawn(self._watch_sessions())
        self._spawn(self._send_models())
        try:
            async for frame in self.channel:
                try:
                    message = json.loads(frame)
                except ValueError:
                    continue
                if not isinstance(message, dict):
                    continue
                if message.get("type") in ("open", "close"):
                    await self._stop_following()
                if message.get("type") == "ping":
                    # Not waited for: behind a long conversation on a slow link it would keep
                    # the next message, which may be a stop, from being read.
                    self._spawn(self.send(type="done", tag=str(message.get("tag", "")), error=""))
                elif message.get("type") == "open":
                    self._appends = message.get("appends") is True
                    identity = str(message.get("session", ""))
                    self._asked = time.monotonic()
                    self._following = self._spawn(self._follow(identity))
                    self._following_changes = self._spawn(self._follow_changes(identity))
                    self._following_question = self._spawn(self._follow_question(identity))
                elif message.get("type") == "start":
                    self._keeper.run(self._start(message, projects))
                elif message.get("type") == "fork":
                    self._keeper.run(self._fork(message))
                elif message.get("type") == "diff":
                    self._spawn(self._send_diff(message))
                elif message.get("type") == "file":
                    self._spawn(self._send_file(message, self._files.answer))
                elif message.get("type") == "source":
                    self._spawn(self._send_file(message, self._sources.answer))
                elif message.get("type") == "poster":
                    self._spawn(self._send_file(message, self._files.poster))
                elif message.get("type") == "options":
                    self._spawn(self._send_options(message, projects))
                elif message.get("type") == "models":
                    self._spawn(self._send_catalog())
                elif message.get("type") == "usage":
                    self._spawn(self._send_usage(message))
                elif message.get("type") == "read":
                    self._syncing = self._spawn(self._set_unread(message, self._syncing))
                elif message.get("type") == "pin":
                    self._syncing = self._spawn(self._set_pinned(message, self._syncing))
                elif message.get("type") == "finish":
                    self._syncing = self._spawn(self._set_done(message, self._syncing))
                elif message.get("type") == "dismiss_question":
                    self._syncing = self._spawn(self._dismiss_question(message, self._syncing))
                elif message.get("type") == "upload":
                    await self._receive_file(message)
                elif message.get("type") == "report":
                    await self._receive_report(message)
                elif message.get("type") in ("send", "edit", "stop", "tune"):
                    identity = str(message.get("session", ""))
                    previous = self._acting.get(identity)
                    # Not dropped with the connection: a phone is pocketed right after Send.
                    self._acting[identity] = self._keeper.run(self._answer(message, previous))
        finally:
            sessions.cancel()
            await asyncio.gather(sessions, return_exceptions=True)
            await self._stop_following()

    async def _send_projects(self, projects: asyncio.Task[list[dict]]) -> None:
        await self.send(type="projects", projects=await projects)

    async def _send_catalog(self) -> None:
        """Re-read usage on opening the picker, without asking the account CLIs again."""
        from pcode.model_usage import frequent
        from pcode.preferences import EFFORTS

        models = self._models
        first = await asyncio.to_thread(frequent, {model["id"] for model in models})
        if models is self._models:
            await self.send(type="models", models=models, efforts=EFFORTS, frequent=first)

    async def _send_options(self, message: dict, projects: asyncio.Task[list[dict]]) -> None:
        answer: dict = {"error": "Your Mac could not read this project's settings."}
        try:
            project, known = message.get("project"), await asyncio.shield(projects)
            if project in [item["path"] for item in known]:
                found = await start_options(project, str(message.get("model") or ""))
                answer = {"error": "", "options": found}
        except Exception:
            logger.exception("Could not read what a session starts with")
        await self.send(type="done", tag=str(message.get("tag", "")), **answer)

    async def _send_models(self) -> None:
        try:
            self._models = await asyncio.to_thread(list_models)
            await self._send_catalog()
            # Asking the CLIs can take seconds, so what was known shows meanwhile.
            await asyncio.to_thread(refresh_models)
            if (now := await asyncio.to_thread(list_models)) != self._models:
                self._models = now
                await self._send_catalog()
        except ConnectionClosed:
            raise
        except Exception:
            logger.exception("Could not list the models")  # Sessions keep the one they have.

    async def _receive_file(self, message: dict) -> None:
        file, error = "", ""
        try:
            identity = str(message.get("file", ""))
            self._uploads.add(identity, str(message.get("data", "")))
            if name := message.get("name"):
                file = await asyncio.to_thread(save, str(name), self._uploads.take(identity))
        except UploadError as failure:
            error = str(failure)
        except OSError:
            logger.exception("Could not save a file from the phone")
            error = "Your Mac could not save the file."
        # Not waited for, as for a ping.
        self._spawn(self.send(type="done", tag=str(message.get("tag", "")), error=error, file=file))

    async def _receive_report(self, message: dict) -> None:
        error = ""
        try:
            data = self._uploads.take(str(message.get("file", "")))
            name = str(message.get("name", ""))
            path = await asyncio.to_thread(mobile_reports.save, self._phone, name, data)
            logger.warning("The phone app sent a report: %s", path)
        except mobile_reports.ReportError as failure:
            error = str(failure)
        except OSError:
            logger.exception("Could not save a report from the phone")
            error = "Your Mac could not save the report."
        self._spawn(self.send(type="done", tag=str(message.get("tag", "")), error=error))

    async def _start(self, message: dict, projects: asyncio.Task[list[dict]]) -> None:
        """Start a session with its first message. A phone that goes away meanwhile
        finds it in its list, so this outlives the connection."""
        identity, error = "", ""
        started = time.monotonic()
        text = message.get("text")
        model, effort = str(message.get("model") or ""), str(message.get("effort") or "")
        try:
            known = await asyncio.wait_for(asyncio.shield(projects), PROJECT_SECONDS)
            if message.get("project") not in [project["path"] for project in known]:
                error = "This project isn't on your Mac any more."
            elif not isinstance(text, str) or not text.strip():
                error = "There was nothing to send."
            elif problem := start_problem(message):
                error = problem
            else:
                entry = await start_session(message["project"], model)
                identity = entry.id
                self._keeper.keep(entry)
                if effort:
                    error = await self._act({"type": "tune", "session": identity, "effort": effort})
                if not error and (limit := message.get("context_limit")):
                    error = await limit_context(entry, limit)
                if not error:
                    error = await self._act({"type": "send", "session": identity, "text": text})
        except StartError as failure:
            error = str(failure)
        except TimeoutError:
            error = "Your Mac took too long to answer."
        except Exception:
            logger.exception("Could not start a session")
            error = "pcode could not start a session."
        _log_made("Started a session", identity, error, started)
        tag = str(message.get("tag", ""))
        with contextlib.suppress(ConnectionClosed):
            await self.send(type="done", tag=tag, error=error, session=identity)

    async def _fork(self, message: dict) -> None:
        """Fork a session (optionally from a turn, with a model change and/or first message).

        Runs on `_keeper` so it outlives the phone's connection, as `_start` does.
        """
        identity, draft, error = "", "", ""
        started = time.monotonic()
        text = message.get("text") if isinstance(message.get("text"), str) else ""
        has_text = bool(text.strip())
        turn = str(message.get("turn") or "").strip()
        model = str(message.get("model") or "").strip()
        effort = str(message.get("effort") or "").strip()
        try:
            found = await asyncio.to_thread(self._index.find, str(message.get("session", "")))
            if found.info is None:
                error = (
                    "This session has nothing to fork yet."
                    if found.entry is not None
                    else "This session isn't on your Mac any more."
                )
            elif turn and (turn.startswith("-") or len(turn.split()) > 1):
                error = "That turn cannot be forked."
            elif problem := validate_tune(model, effort):
                error = problem
            else:
                entry, draft = await fork_session(
                    found,
                    turn=turn,
                    keep_turn=has_text and not turn,
                    allows_startup_error=bool(model),
                )
                identity = entry.session_id or entry.id
                self._keeper.keep(entry)
                if model or effort:
                    error = await self._act(
                        {"type": "tune", "session": identity, "model": model, "effort": effort}
                    )
                if not error and has_text:
                    error = await self._act({"type": "send", "session": identity, "text": text})
        except StartError as failure:
            error = str(failure)
        except Exception:
            logger.exception("Could not fork a session")
            error = "pcode could not fork this session."
        _log_made(f"Forked session {message.get('session')!r}", identity, error, started)
        tag = str(message.get("tag", ""))
        reply = {"type": "done", "tag": tag, "error": error, "session": identity}
        if draft and not has_text:
            reply["draft"] = draft
        with contextlib.suppress(ConnectionClosed):
            await self.send(**reply)

    async def _answer(self, message: dict, previous: asyncio.Task | None) -> None:
        """Do what `message` asks, after the session's `previous` one: messages arrive in
        the order they were typed, and a stuck session holds up no other."""
        if previous is not None:
            await asyncio.wait([previous])
        try:
            error = await self._act(message)
        except Exception:
            logger.exception("Could not answer the phone's %s", message.get("type"))
            error = "Something went wrong in pcode on your Mac."
        with contextlib.suppress(ConnectionClosed):
            await self.send(type="done", tag=str(message.get("tag", "")), error=error)

    async def _act(self, message: dict) -> str:
        """Send, edit, stop or change the model, and why it failed ("" if it did not)."""
        from pcode.gateway import send_nowait
        from pcode.remote import HostError, request_host
        from pcode.rpc import RemoteError

        kind = message["type"]
        if kind == "edit":
            turn = str(message.get("turn") or "").strip()
            text = message.get("text")
            if not turn:
                return "That prompt cannot be edited."
            if not isinstance(text, str) or not text.strip():
                return "There was nothing to send."
        found = await asyncio.to_thread(self._index.find, str(message.get("session", "")))
        entry = found.entry
        try:
            if entry is None:
                if found.info is None or kind == "stop":
                    return "This session isn't running any more."
                entry = await self._keeper.resume(found)
            if kind == "stop":
                await request_host(entry, "cancel")
            elif kind == "tune":
                return await tune(
                    entry, str(message.get("model") or ""), str(message.get("effort") or "")
                )
            elif kind == "edit":
                if startup_error := (await request_host(entry, "peek")).get("startup_error"):
                    return f"This session could not start: {startup_error}"
                reply = await request_host(
                    entry, "edit_prompt", turn, text.strip(), "queue", timeout=TUNE_SECONDS
                )
                if not isinstance(reply, dict) or not reply.get("ok"):
                    reason = reply.get("message") if isinstance(reply, dict) else None
                    return str(reason or "The prompt could not be edited.")
                self._keeper.keep(entry)
            elif isinstance(text := message.get("text"), str) and text.strip():
                # A session that failed to start takes messages only to drop them.
                if startup_error := (await request_host(entry, "peek")).get("startup_error"):
                    return f"This session could not start: {startup_error}"
                try:
                    if question_id := message.get("question_id"):
                        current = await asyncio.to_thread(self._index.question, found.session)
                        if not current or current["id"] != question_id:
                            return "This question has changed or was already answered."
                        identity, count = question_id, 0
                        if current.get("partial"):
                            identity, _, suffix = question_id.rpartition(":")
                            count = int(suffix)
                        await request_host(entry, "submit", text, "steering", identity, count)
                    else:
                        await send_nowait(entry, text)
                    self._keeper.keep(entry)
                except HostError as error:
                    return f"{error} Your message may still arrive, so check before resending."
            else:
                return "There was nothing to send."
        except RemoteError as error:
            if kind == "edit" and "may not be called remotely" in str(error):
                return "This session started on an older pcode. Restart it on your Mac to edit."
            return str(error)
        except (HostError, StartError) as error:
            return str(error)
        except OSError:
            return "This session could not be reached."
        return ""

    async def _stop_following(self) -> None:
        tasks = [
            task
            for task in (self._following, self._following_changes, self._following_question)
            if task is not None
        ]
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self._following = self._following_changes = self._following_question = self._changes = None
        self._files = AnswerFiles("")
        self._sources = SourceFiles("", self._index.find)
        # Slow files of the session left must not hold up those of the next.
        for look in self._looks:
            look.cancel()

    async def _push_sessions(self) -> None:
        async with self._sessions_lock:
            rows, spaces = listing = await asyncio.to_thread(self._index.listing)
            if listing != self._sent_sessions:
                await self.send(type="sessions", sessions=rows, spaces=spaces)
                self._sent_sessions = listing

    async def _watch_sessions(self) -> None:
        while True:
            await self._push_sessions()
            await asyncio.sleep(SESSION_POLL_SECONDS)

    async def _apply(
        self, message: dict, previous: asyncio.Task | None, what: str, change: Callable[[], bool]
    ) -> None:
        """Make a phone's `change` in order, push the updated list, then reply."""
        if previous is not None:
            await asyncio.wait([previous])
        error = ""
        try:
            if await asyncio.to_thread(change):
                await self._push_sessions()
            else:
                error = "This session isn't saved yet."
        except ConnectionClosed:
            raise
        except Exception:
            logger.exception("Could not update %s state for %s", what, message.get("session"))
            error = f"Your Mac could not update {what} state."
        await self.send(type="done", tag=str(message.get("tag", "")), error=error)

    def _set_unread(self, message: dict, previous: asyncio.Task | None) -> Coroutine:
        identity, unread = str(message.get("session", "")), message.get("unread") is True
        return self._apply(
            message, previous, "unread",
            lambda: self._index.set_unread(identity, unread, message.get("mark")),
        )  # fmt: skip

    def _set_pinned(self, message: dict, previous: asyncio.Task | None) -> Coroutine:
        identity, pinned = str(message.get("session", "")), message.get("pinned") is True
        return self._apply(
            message, previous, "pin", lambda: self._index.set_pinned(identity, pinned)
        )

    def _set_done(self, message: dict, previous: asyncio.Task | None) -> Coroutine:
        named = message.get("sessions")
        marks = {
            str(item.get("session", "")): item.get("mark")
            for item in (named if isinstance(named, list) else ())
            if isinstance(item, dict)
        }
        done = message.get("done") is True
        return self._apply(message, previous, "done", lambda: self._index.set_done(marks, done))

    def _dismiss_question(self, message: dict, previous: asyncio.Task | None) -> Coroutine:
        identity = str(message.get("session") or "")
        question_id = str(message.get("id") or "")
        return self._apply(
            message,
            previous,
            "question",
            lambda: self._index.dismiss_question(identity, question_id),
        )

    async def _follow_question(self, identity: str) -> None:
        async def send(question: dict | None) -> None:
            await self.send(type="question", session=identity, question=question)

        try:
            await follow_question(self._index, identity, send)
        except ConnectionClosed:
            raise
        except Exception:
            logger.exception("Could not follow the question of session %s", identity)

    async def _follow(self, identity: str) -> None:
        """Send session `identity`'s transcript, then what changes, for as long as it is
        open: from its host while it has one, else from its journal."""
        message, shown = "", None
        try:
            while not message:
                found = await asyncio.to_thread(self._index.find, identity)
                if found.entry is not None:
                    self._keeper.keep(found.entry)
                    # Its socket comes after its entry, and goes before it.
                    with contextlib.suppress(OSError):
                        message = await self._observe(identity, found.entry)
                        shown = None
                elif found.info is None:
                    message = "This session isn't running any more."
                elif shown != (now := await asyncio.to_thread(_saved_state, found)):
                    # Again when it changes: a terminal without a host may be writing it.
                    await self._send_saved(identity, found, working=now[0])
                    shown = now
                if not message:
                    await asyncio.sleep(FOLLOW_SECONDS)
        except ConnectionClosed:
            raise
        except Exception:
            # Reconnecting would only fail on the same conversation again.
            logger.exception("Could not follow session %s", identity)
            message = "pcode could not show this session."
        await self.send(type="ended", session=identity, message=message)

    async def _follow_changes(self, identity: str) -> None:
        """Send what session `identity` changed, for as long as it is open. The conversation
        carries on without it if that fails."""
        try:
            # A new one is saved, and so has an ID of its own, a moment after it starts.
            while (info := (await asyncio.to_thread(self._index.find, identity)).info) is None:
                await asyncio.sleep(SESSION_POLL_SECONDS)
            self._changes = SessionChanges(session_root() / info.id, info)

            async def send(**now) -> None:
                await self.send(type="changes", session=identity, **now)

            await follow(self._changes, send)
        except ConnectionClosed:
            raise
        except Exception:
            logger.exception("Could not follow the changes of session %s", identity)

    async def _send_diff(self, message: dict) -> None:
        patch, cut, error = "", False, ""
        try:
            found = self._changes and await asyncio.to_thread(
                self._changes.diff, str(message.get("file", ""))
            )
            if found:
                patch, cut = found
            else:
                error = "This file isn't among the session's changes any more."
        except OSError, subprocess.SubprocessError:
            logger.exception("Could not read a file's diff")
            error = "Your Mac could not read this diff."
        tag = str(message.get("tag", ""))
        await self.send(type="done", tag=tag, error=error, patch=patch, cut=cut)

    async def _send_file(self, message: dict, answer_with: Callable[[dict], dict]) -> None:
        try:
            read = asyncio.to_thread(answer_with, message)
            answer = await asyncio.wait_for(read, READ_SECONDS)
        except TimeoutError:
            answer = {"error": "Your Mac took too long to read this file."}
        await self.send(type="done", tag=str(message.get("tag", "")), **answer)

    async def _send_usage(self, message: dict) -> None:
        try:
            answer = await self._usage.read(
                message.get("profile"), refresh=message.get("refresh") is True
            )
        except Exception:
            logger.exception("Could not read the plans' usage")
            answer = {"error": "Your Mac could not read your usage.", "profile": "", "plans": []}
        await self.send(type="done", tag=str(message.get("tag", "")), **answer)

    async def _send_saved(self, identity: str, found: Found, working: bool) -> None:
        """The conversation of a session with no host."""
        from pcode.host import observer_history
        from pcode.sessions import SessionJournal

        def read() -> Transcript:
            transcript = Transcript()
            transcript.load(observer_history(SessionJournal.read(found.directory)))
            return transcript

        await self._send_transcript(identity, await asyncio.to_thread(read))
        await self.send(type="status", session=identity, working=working, queued=[])
        state = {"model": found.info.model, "team": found.info.team, "auto": found.info.auto}
        await self.send(
            type="model",
            session=identity,
            **model_message({**state, "effort": found.info.effort or ""}),
        )

    async def _observe(self, identity: str, entry: HostEntry) -> str:
        from pcode.host import TRANSCRIPT_OBSERVER_VERSION

        path = str(socket_path(entry.id))
        reader, writer = await asyncio.open_unix_connection(path, limit=LINE_LIMIT)
        flusher = None
        try:
            hello = {"type": "observe_transcript", "version": TRANSCRIPT_OBSERVER_VERSION}
            writer.write(dumps(hello))
            await writer.drain()
            welcome = await read_message(reader)
            if welcome is None or welcome.get("type") != "ready":
                return (welcome or {}).get("message", "")
            transcript = Transcript()
            transcript.load(welcome["history"])
            for method, args, kwargs in welcome["calls"]:
                transcript.call(method, args, kwargs)
            if transcript.needs_turn_id():
                if turn_id := await asyncio.to_thread(self._active_turn_id, identity):
                    transcript.set_turn_id(turn_id)
            elif prompt := transcript.needs_prompt_turn_id():
                if turn_id := await asyncio.to_thread(
                    self._active_prompt_turn_id, identity, prompt, transcript.known_turn_ids()
                ):
                    transcript.set_prompt_turn_id(turn_id)
            transcript.caught_up()
            await self._send_transcript(identity, transcript)
            working, queued = (
                welcome.get("busy", welcome["state"] == "working"),
                welcome["queued_prompts"],
            )
            await self.send(type="status", session=identity, working=working, queued=queued)
            await self.send(type="model", session=identity, **model_message(welcome))
            flusher = self._spawn(self._flush(identity, entry, transcript, writer.close))
            while (message := await read_message(reader)) is not None:
                if message.get("type") != "notify":
                    continue
                method, args = message["method"], message["args"]
                if method == "state":
                    now = (args[0].get("busy", working), args[0].get("queued_prompts", queued))
                    if now != (working, queued):
                        working, queued = now
                        await self.send(
                            type="status", session=identity, working=working, queued=queued
                        )
                elif method == "session_metadata":
                    await self.send(type="model", session=identity, **model_message(args[0]))
                elif method == "session_changed":
                    if prompt := transcript.needs_prompt_turn_id():
                        if turn_id := await asyncio.to_thread(
                            self._active_prompt_turn_id,
                            identity,
                            prompt,
                            transcript.known_turn_ids(),
                        ):
                            transcript.set_prompt_turn_id(turn_id)
                elif transcript.call(method, args, message["kwargs"]):
                    await self._send_transcript(identity, transcript)
                elif method in ("after_turn", "cancelled") and transcript.needs_turn_id():
                    if turn_id := await asyncio.to_thread(self._active_turn_id, identity):
                        transcript.set_turn_id(turn_id)
            await self._send_changed(identity, transcript)
            return ""
        finally:
            if flusher is not None:
                flusher.cancel()
                await asyncio.gather(flusher, return_exceptions=True)
            writer.close()

    def _active_prompt_turn_id(
        self, identity: str, prompt: str, known: frozenset[str] = frozenset()
    ) -> str:
        """The active running turn ID if its journaled prompt matches `prompt`."""
        from pcode.aside import prompt_target
        from pcode.sessions import SessionError, SessionJournal

        found = self._index.find(identity)
        if found.info is None:
            return ""
        try:
            tree = SessionJournal.read(found.directory).tree
        except OSError, SessionError:
            return ""
        node = tree.nodes.get(tree.active) if tree.active else None
        candidates = {prompt.strip(), prompt_target(prompt)[1].strip()}
        if (
            node is not None
            and node.id not in known
            and node.kind == "turn"
            and node.status == "interrupted"
            and not node.continuation
            and node.prompt.strip() in candidates
        ):
            return node.id
        return ""

    def _active_turn_id(self, identity: str) -> str:
        """The active turn ID of `identity` from its journal, as a fallback for older hosts."""
        from pcode.sessions import SessionError, SessionJournal

        found = self._index.find(identity)
        if found.info is None:
            return ""
        try:
            return SessionJournal.read(found.directory).tree.active or ""
        except OSError, SessionError:
            return ""

    async def _send_transcript(self, identity: str, transcript: Transcript) -> None:
        self._files = AnswerFiles(identity)
        self._sources = SourceFiles(identity, self._index.find)
        # Also from answers too old to be sent.
        shown = self._files.take(transcript.rows)
        truncated = transcript.trim(ROW_LIMIT)
        transcript.take_changed()
        left = {row["id"] for row in transcript.rows}
        shown = [(row, names) for row, names in shown if row["id"] in left]
        await self._name_sources(transcript, transcript.rows)
        await self._look(identity, transcript, shown, transcript.rows)
        rows = transcript.rows
        self._written = {}  # Another conversation can have rows of the same names.
        self._note_written(rows)
        await self.send(type="transcript", session=identity, rows=rows, truncated=truncated)
        if self._asked is not None:
            seconds = time.monotonic() - self._asked
            logger.info("Sent session %s, %d rows, after %.2f s", identity, len(rows), seconds)
            self._asked = None

    async def _send_changed(self, identity: str, transcript: Transcript) -> None:
        if rows := transcript.take_changed():
            files = self._files
            shown = files.take(rows)
            await self._name_sources(transcript, rows)
            await self._look(identity, transcript, shown, rows)
            # Else the conversation was replaced meanwhile, and these are of the old one.
            if files is self._files:
                await self._send_rows(identity, rows)

    async def _name_sources(self, transcript: Transcript, rows: list[dict]) -> None:
        """Say in each of `rows` which files its words name. Without, they are only words."""
        named = [
            (row["id"], found, transcript.times.get(row["id"]))
            for row in rows
            if "sources" not in row and (found := named_in(row, transcript.targets.get(row["id"])))
        ]
        if not named:
            return
        try:
            finding = asyncio.to_thread(self._sources.find, named)
            sources = await asyncio.wait_for(finding, READ_SECONDS)
        except Exception:
            # An odd name or a slow disk must not cost the phone the conversation.
            logger.exception("Could not look for the files a conversation names")
            return
        for row in rows:
            if row["id"] in sources:
                row["sources"] = sources[row["id"]]

    async def _send_rows(self, identity: str, rows: list[dict]) -> None:
        appended = self._take_appended(rows) if self._appends else {}
        rows = [row for row in rows if row["id"] not in appended]
        self._note_written(rows)
        # Without what has nothing new: it was sent while its files were looked at.
        if added := {row: text for row, text in appended.items() if text}:
            await self.send(type="rows", session=identity, rows=rows, appended=added)
        elif rows:
            await self.send(type="rows", session=identity, rows=rows)

    def _note_written(self, rows: list[dict]) -> None:
        """Remember `rows` as they are sent, if they are still being written."""
        for row in rows:
            if row["kind"] in ("answer", "thinking") and row.get("state") == "running":
                self._written[row["id"]] = dict(row)
            else:
                self._written.pop(row["id"], None)

    def _take_appended(self, rows: list[dict]) -> dict[str, str]:
        """What was added to the text of each of `rows` that changed in nothing else."""
        appended = {}
        for row in rows:
            before = self._written.get(row["id"])
            if (
                before is not None
                and row["text"].startswith(before["text"])
                and before | {"text": row["text"]} == row
            ):
                appended[row["id"]] = row["text"][len(before["text"]) :]
                before["text"] = row["text"]
        return appended

    async def _look(
        self,
        identity: str,
        transcript: Transcript,
        shown: list[tuple[dict, list[str]]],
        rows: list[dict],
    ) -> None:
        """Say in the rows of the answers `shown` what their files are, before `rows` are
        sent. Those that take long to look at follow later, as a change to the row."""
        files = self._files
        looks: dict[str, asyncio.Task[dict]] = {}

        def fill(row: dict, names: list[str]) -> bool:
            row["media"] = [
                looks[name].result() if looks[name].done() else {"path": name, "pending": True}
                for name in names
            ]
            return all(looks[name].done() for name in names)

        async def follow_up(row: dict, names: list[str]) -> None:
            await asyncio.wait([looks[name] for name in names])
            if files is not self._files:
                return
            fill(row, names)
            if files is self._files and any(row is known for known in transcript.rows):
                await self._send_rows(identity, [row])

        def start(answers: list[tuple[dict, list[str]]]) -> None:
            for name in {name for _, names in answers for name in names} - looks.keys():
                looks[name] = look = asyncio.create_task(self._describe(name))
                self._looks.add(look)
                look.add_done_callback(self._looks.discard)

        start(shown)
        if looks:
            await asyncio.wait(looks.values(), timeout=LOOK_SECONDS)
            # An answer among them can have finished while waiting.
            if files is not self._files:
                return
            late = files.take(rows)
            start(late)
            shown = shown + late
        for row, names in shown:
            if not fill(row, names):
                self._spawn(follow_up(row, names))

    async def _describe(self, name: str) -> dict:
        async with self._looking:
            try:
                return await asyncio.wait_for(asyncio.to_thread(describe, name), READ_SECONDS)
            except TimeoutError:
                return {"path": name, "missing": "Your Mac took too long to read this file."}

    async def _flush(
        self, identity: str, entry: HostEntry, transcript: Transcript, leave: Callable[[], None]
    ) -> None:
        checked = time.monotonic()
        while True:
            await asyncio.sleep(FLUSH_SECONDS)
            self._keeper.renew(entry.id)
            await self._send_changed(identity, transcript)
            if time.monotonic() - checked > SESSION_POLL_SECONDS:
                # `/new` or `/resume` there: the host now shows another session than this.
                found = await asyncio.to_thread(self._index.find, identity)
                if found.entry is None or found.entry.id != entry.id:
                    leave()
                    return
                checked = time.monotonic()


def _screen(connection, request):
    """Refuse what can't be a phone before there is a connection."""
    # `get` fails on a header that is there twice.
    if [value.lower() for value in request.headers.get_all("Upgrade")] == ["websocket"]:
        return None  # It says who it is in its first message.
    answer = REFUSAL
    challenges = request.headers.get_all(CHALLENGE)
    if len(challenges) == 1 and 0 < len(challenges[0]) <= MAX_CHALLENGE:
        answer = f"{REFUSAL} {mobile_access.sign_check(challenges[0])}"
    return connection.respond(HTTPStatus.UNAUTHORIZED, f"{answer}\n")


@contextlib.asynccontextmanager
async def listen(
    port: int = DEFAULT_PORT,
    keeper: _Keeper | None = None,
    *,
    noted: bool = False,
    usage: UsageReader | None = None,
):
    """The server, as an async context manager. `noted` when Settings shows its phones."""
    from websockets.asyncio.server import serve

    keeper, index, phones = keeper or _Keeper(), SessionIndex(), Phones(noted)
    usage = usage or UsageReader()
    strangers: list = []  # Connections that have not said who they are, the oldest first.

    async def identify(socket) -> tuple[mobile_access.Phone, Channel] | None:
        """The phone at the other end and the channel to it. None when it may not come in."""
        if len(strangers) >= MAX_STRANGERS:
            # Not the new one: a phone answers at once, and the others must not keep it out.
            strangers.pop(0).transport.abort()
        strangers.append(socket)
        try:
            return await mobile_access.shake_hands(socket)
        finally:
            if socket in strangers:
                strangers.remove(socket)

    async def handle(socket) -> None:
        try:
            if known := await identify(socket):
                phone, channel = known
                with phones.connected(socket, phone.id):
                    # One run beside the service, on another port, is not at these.
                    addresses = mobile_relay.addresses() if noted else []
                    connection = _Connection(
                        channel, keeper, index, addresses, usage=usage, phone=phone.id
                    )
                    await connection.run()
        except ConnectionClosed:
            pass
        except Broken as error:
            logger.warning("Closed a phone's connection: %s", error)

    # `origins=[None]` refuses web pages: a browser always says where it is from.
    options = {
        "process_request": _screen, "origins": [None], "ping_timeout": PONG_SECONDS,
        "compression": None,  # What is encrypted doesn't get smaller.
    }  # fmt: skip
    try:
        async with serve(handle, "127.0.0.1", port, **options) as server:
            watching = asyncio.create_task(phones.watch())
            try:
                yield server
            finally:
                watching.cancel()
    finally:
        await usage.close()
        await keeper.close()


def computer_name() -> str:
    """What the user calls this Mac."""
    try:
        name = subprocess.run(
            ["/usr/sbin/scutil", "--get", "ComputerName"],
            capture_output=True, text=True, timeout=5, check=False,
        ).stdout.strip()  # fmt: skip
    except OSError, subprocess.TimeoutExpired:
        name = ""
    return name or platform.node().split(".")[0]


async def _serve(port: int, service: bool = False) -> None:
    keeper = _Keeper()
    mobile_access.public_key()  # Made here, so a problem with it is told at once.
    # Settings shows the service's phones, not those of one run beside it on another port.
    async with listen(port, keeper, noted=port == DEFAULT_PORT) as server:
        logger.info("Serving pcode sessions on ws://127.0.0.1:%d", port)
        if not service:
            print("`pcode mobile link` prints what connects a phone.", flush=True)
        if port == DEFAULT_PORT:  # A relay has one place for this Mac.
            relaying = asyncio.create_task(mobile_relay.follow(port))  # noqa: F841 (kept alive)
        if not service:
            await server.serve_forever()
        # launchd starts it again, on the pcode that is installed now.
        started_on = now = await asyncio.to_thread(code_fingerprint)
        while started_on == now or keeper.busy:
            await asyncio.sleep(UPDATE_SECONDS)
            with contextlib.suppress(OSError):  # A file replaced as it was read.
                now = await asyncio.to_thread(code_fingerprint)
        logger.info("pcode was updated; restarting")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="pcode mobile", description="Let the iPhone app follow and drive the running sessions."
    )
    parser.add_argument(
        "action", nargs="?", choices=("status", "on", "off", "link", "remove", "reset", "relay"),
        help="on keeps it running in the background, also after a restart; off stops that; "
        "link prints what connects one phone, once and within 10 minutes; remove disconnects "
        "the PHONE that status lists, and reset every phone; relay URL also lets phones in "
        "that can't reach this Mac, through a relay you run, and relay off stops that. "
        "Without one it serves until you stop it.",
    )  # fmt: skip
    parser.add_argument(
        "target", nargs="?", help="the id of the phone to remove; the relay's address, or off"
    )
    parser.add_argument("--url", help="for link: the address to put in it, unchecked")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--service", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.action in ("remove", "relay") and args.target is None:
        parser.error("remove takes the id of a phone, and relay an address or off")
    if args.target and args.action not in ("remove", "relay"):
        parser.error(f"{args.action} takes nothing more")
    if args.action:
        from pcode.mobile_setup import run

        return run(args.action, target=args.target, url=args.url)
    # Other libraries only when something is wrong: a line for each socket is no use here.
    logging.basicConfig(format="%(asctime)s %(levelname)s %(message)s")
    logging.getLogger("pcode").setLevel(logging.INFO)
    try:
        asyncio.run(_serve(args.port, args.service))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError) as error:
        print(f"pcode mobile: {error}", file=sys.stderr)
        return 1
    return 0
