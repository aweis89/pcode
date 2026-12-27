"""`pcode mobile`: the running sessions, served to the iPhone app over one WebSocket.

Session hosts speak a protocol whose version has to match exactly, on one Unix
socket each. A phone can have neither: its app updates on its own schedule and
reaches the Mac through one connection. So this process watches the hosts and
sends plain rows that are already reduced for display.

It attaches as a transcript observer, and sends and stops through calls that need
no terminal. So a phone never counts as one: nothing is marked seen, and no
approval is routed to it. What it does do is keep a session it used running for a
while (`_Keeper`), since a host with no terminal stops seconds after its answer.

It listens on loopback and every connection needs the token in `token_path()`.
Messages are one JSON object per frame. From the server:

    {"type": "hello", "version": 2}
    {"type": "sessions", "sessions": [{"id", "title", "group", "mark", ...}]}
                                                        # `pcode.mobile_sessions`
    {"type": "transcript", "session": id, "rows": [...], "truncated": bool}
    {"type": "rows", "session": id, "rows": [...]}      # new rows, or changed ones by id
    {"type": "status", "session": id, "working": bool, "queued": [str]}
    {"type": "ended", "session": id, "message": str}
    {"type": "projects", "projects": [{"path", "name"}]}  # where a session can start
    {"type": "models", "models": [{"id", "detail", "effort": bool}], "efforts": [str]}
    {"type": "model", "session": id, "model": str, "choice": str, "effort": str}
                                                        # `choice` is what was picked: the
                                                        # model, "auto" or "team:NAME"
    {"type": "done", "tag": str, "error": str}          # "" when the host took it;
                                                        # for a start, "session": id too

From the app:

    {"type": "open", "session": id}                     # replaces the one open before
    {"type": "close"}
    {"type": "send", "session": id, "tag": str, "text": str}
    {"type": "stop", "session": id, "tag": str}
    {"type": "start", "project": path, "tag": str, "text": str}   # its first message;
                                                        # "model" and "effort" are optional
    {"type": "tune", "session": id, "tag": str, "model": str, "effort": str}
                                                        # either may be left out

A session is named by its own ID or its host's. One that is not running is shown from
its journal, and a message (or another model) starts it again.

A message sent while the session works joins the running turn, as Enter does on
the Mac; `queued` lists it until then.
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import hmac
import json
import logging
import os
import platform
import secrets
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from http import HTTPStatus
from pathlib import Path

from websockets.exceptions import ConnectionClosed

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
from pcode.mobile_network import REFUSAL
from pcode.mobile_sessions import Found, SessionIndex

logger = logging.getLogger(__name__)

VERSION = 2
DEFAULT_PORT = 8790
SESSION_POLL_SECONDS = 2.0
# How soon an open session that started or stopped elsewhere is noticed.
FOLLOW_SECONDS = 1.0
# Streamed text is merged for this long, so a fast reply is a few frames a second.
FLUSH_SECONDS = 0.1
# The newest rows a phone gets on opening a session.
ROW_LIMIT = 200
PROJECT_LIMIT = 40
SCRATCH = Path("/tmp")
# How long a session stays up after a phone last opened, messaged or started it.
KEEP_SECONDS = 3600.0
KEEP_CHECK_SECONDS = 30.0
# How often the background service looks for a newer pcode.
UPDATE_SECONDS = 60.0
# Making a worktree and running its setup script can take minutes.
START_SECONDS = 300.0
# Switching to a model builds its agent, which can mean a first import of its SDK.
TUNE_SECONDS = 60.0


def token_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "mobile-token"


def load_token() -> str:
    """The token the app must present, made on first use and readable by this user alone."""
    path = token_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        token = path.read_text().strip()
        if not token:
            raise ValueError(f"{path} is empty; delete it to make a new token.") from None
        return token
    token = secrets.token_urlsafe(32)
    with os.fdopen(descriptor, "w") as file:
        file.write(token)
    return token


def list_projects() -> list[dict]:
    """The projects with a saved session, the last used first."""
    from pcode.sessions import list_sessions

    # Scratch folders, and pcode's own (the Conductor's), are not projects.
    folders = SCRATCH, Path(tempfile.gettempdir()), token_path().parent
    skipped = [folder.resolve() for folder in folders]
    found: dict[str, dict] = {}
    for info in list_sessions():
        path = info.project or info.workspace
        if path in found or not Path(path).is_dir():
            continue
        if any(Path(path).resolve().is_relative_to(folder) for folder in skipped):
            continue
        found[path] = {"path": path, "name": Path(path).name}
        if len(found) == PROJECT_LIMIT:
            break
    return list(found.values())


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


async def tune(entry: HostEntry, model: str = "", effort: str = "") -> str:
    """Change a session's model, effort or both; why it did not work, or ""."""
    from pcode.auto_model import is_auto
    from pcode.preferences import EFFORTS
    from pcode.remote import request_host
    from pcode.teams import is_team_spec, list_teams

    # They become a command line, so nothing else may come along.
    if len(model.split()) > 1 or model.startswith("-") or (effort and effort not in EFFORTS):
        return "That is not a model or effort pcode knows."
    if is_team_spec(model) and model not in {team.spec for team in list_teams().values()}:
        return f"There is no {model} on your Mac any more."
    refused = "This session is busy with something else. Try again in a moment."
    if model:
        if not await request_host(entry, "run", f"/model {model}", timeout=TUNE_SECONDS):
            return refused
        now = (await request_host(entry, "peek"))["model"]
        if now != model and not (is_auto(model) or is_team_spec(model)):
            return f"Could not switch to {model}, so this session stays on {now}."
    if effort:
        if not await request_host(entry, "run", f"/effort {effort}", timeout=TUNE_SECONDS):
            return refused
        now = (await request_host(entry, "peek"))["effort"]
        if now != effort:
            return f"Could not set the effort to {effort}; it is {now}."
    return ""


class StartError(Exception):
    """Why a session could not be started, for the phone to show."""


async def _spawn_host(folder: Path, *options: str) -> dict:
    """Start a host from `folder` as a pane in Pcode.app would; what it printed.

    In a process of its own: a project's profile and settings are applied to the
    whole process, and this one serves every project.
    """
    from pcode.remote import workspace_env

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


async def _started(spawned: dict) -> tuple[HostEntry, str]:
    """The host `_spawn_host` started, once it has finished, and why it can't answer if so."""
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
                return entry, state.get("startup_error") or ""
        elif listed or not alive(spawned["pid"]):
            raise StartError(f"The session stopped while starting. See {spawned['log']}")
        await asyncio.sleep(0.1)
    raise StartError(f"The session is taking too long to start. See {spawned['log']}")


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


class Transcript:
    """A session's conversation as rows: `prompt`, `answer`, `tool` or `note`.

    Takes journal records and live view calls alike. `take_changed` returns the
    rows touched since it was last called.
    """

    def __init__(self) -> None:
        self.rows: list[dict] = []
        self._changed: dict[str, dict] = {}
        self._tools: dict[str, dict] = {}
        self._streaming: dict | None = None
        self._next = 0

    def take_changed(self) -> list[dict]:
        changed, self._changed = list(self._changed.values()), {}
        return changed

    def _add(self, kind: str, text: str, **fields) -> dict:
        row = {"id": f"r{self._next}", "kind": kind, "text": text, **fields}
        self._next += 1
        self.rows.append(row)
        self._changed[row["id"]] = row
        return row

    def _update(self, row: dict, **fields) -> None:
        row.update(fields)
        self._changed[row["id"]] = row

    def _end_text(self) -> None:
        if self._streaming is not None:
            self._update(self._streaming, state="done")
            self._streaming = None

    def load(self, records: list[dict]) -> None:
        """Start over from journal `records`. Row ids keep counting, so none is reused."""
        self.rows, self._changed, self._tools = [], {}, {}
        self._streaming = None
        for record in records:
            self.record(record)

    def trim(self, limit: int) -> bool:
        """Forget all but the newest `limit` rows; True when there were more.

        A forgotten row no longer changes, so a late job never sends a row the app
        was not given, which it would take for a new one.
        """
        dropped = {row["id"] for row in self.rows[:-limit]}
        self.rows = self.rows[-limit:]
        self._tools = {call: row for call, row in self._tools.items() if row["id"] not in dropped}
        return bool(dropped)

    def record(self, record: dict) -> None:
        # The host sends the selected branch only, so a side question here was merged.
        kind = record.get("kind")
        if kind == "turn_started":
            self._turn_started(record.get("prompt", ""), record)
        elif kind == "steering":
            self._prompt(record.get("prompt", ""), record)
        elif kind in ("turn_completed", "turn_cancelled"):
            self._turn_ended(kind.removeprefix("turn_"))
        elif kind == "turn_failed":
            error = record.get("error")
            if isinstance(error, dict):
                error = error.get("provider_message") or error.get("message") or error.get("type")
            self._turn_ended("failed", error or "The turn failed.")
        else:
            self._event(kind, record)

    def call(self, method: str, args: list, kwargs: dict) -> bool:
        """Apply a live view call; True when it replaced the whole conversation."""
        first = args[0] if args else None
        if method == "history":
            self.load(first or [])
            return True
        if method == "conversation_reset":
            self.load([])
            return True
        if method == "turn_event" and isinstance(first, dict) and "$event" in first:
            self._event(first["$event"]["kind"], first["$event"]["fields"])
        elif method == "turn_started":
            self._turn_started(first or "", kwargs)
        elif method == "user":
            self._prompt(first or "", kwargs)
        elif method == "cancelled":
            self._turn_ended("cancelled")
        elif method == "after_turn":
            self._turn_ended(first or "completed")
        elif method in ("note", "retained_note", "warning", "error") and first:
            # Text still streaming carries on above it: its `Message` has the whole answer.
            self._add("note", first, state="failed" if method == "error" else "done")
        elif method == "shell_result":
            state = "failed" if kwargs.get("failed") else "done"
            self._add("tool", first or "", title="shell", state=state)
        return False

    def _turn_started(self, prompt: str, fields: dict) -> None:
        self._end_text()
        if not (fields.get("continuation") or fields.get("continue_kind") or fields.get("request")):
            self._prompt(prompt, fields)

    def _prompt(self, text: str, fields: dict) -> None:
        from pcode.app_control import HANDBACK_SOURCE
        from pcode.job_notices import WAKE_SOURCE

        # Those two are pcode talking to the model, not something the user said.
        if text and fields.get("source") not in (WAKE_SOURCE, HANDBACK_SOURCE):
            self._add("prompt", text)

    def _turn_ended(self, outcome: str, error: str = "") -> None:
        self._end_text()
        for row in self._tools.values():
            if row["state"] == "running":
                self._update(row, state="stopped")
        if outcome in ("cancelled", "interrupted"):
            # A cancelled turn is reported twice: `cancelled`, then `after_turn`.
            if not (self.rows and self.rows[-1].get("ending")):
                self._add("note", "Stopped", state="stopped", ending=True)
        elif error:
            self._add("note", error, state="failed")

    def _event(self, kind: str | None, fields: dict) -> None:
        if kind == "TextDelta":
            if self._streaming is None:
                self._streaming = self._add("answer", "", state="running")
            self._update(self._streaming, text=self._streaming["text"] + fields.get("text", ""))
        elif kind == "Message":
            # The whole text its deltas streamed.
            row, self._streaming = self._streaming, None
            text = fields.get("markdown", "")
            if row is not None:
                self._update(row, text=text, state="done")
            elif text.strip():
                self._add("answer", text, state="done")
        elif kind == "ToolStarted" and not fields.get("parent_call_id"):
            self._end_text()
            text = fields.get("purpose") or fields.get("detail") or fields.get("command") or ""
            call_id = fields.get("call_id", "")
            self._tools[call_id] = self._add(
                "tool", text, title=fields.get("name", ""), state="running"
            )
        elif kind in ("ToolSummary", "JobFinished"):
            if (row := self._tools.get(fields.get("call_id", ""))) is not None:
                self._update(row, state="failed" if fields.get("failed") else "done")
        elif kind == "RunWarning":
            self._add("note", fields.get("text", ""), state="done")


class _Connection:
    """One phone: the session list, and the transcript it has open."""

    def __init__(self, socket, keeper: _Keeper, index: SessionIndex) -> None:
        self.socket = socket
        self._index = index
        self._keeper = keeper
        self._following: asyncio.Task | None = None
        # The last request for each session, which the next one waits for.
        self._acting: dict[str, asyncio.Task] = {}

    async def send(self, **message) -> None:
        await self.socket.send(json.dumps(message, ensure_ascii=False))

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
                await self.socket.close(1011)

        return asyncio.create_task(supervised())

    async def run(self) -> None:
        await self.send(type="hello", version=VERSION)
        try:
            projects = await asyncio.to_thread(list_projects)
        except Exception:
            logger.exception("Could not list the projects")
            projects = []  # The sessions still work.
        await self.send(type="projects", projects=projects)
        sessions = self._spawn(self._watch_sessions())
        self._spawn(self._send_models())
        try:
            async for frame in self.socket:
                try:
                    message = json.loads(frame)
                except ValueError:
                    continue
                if not isinstance(message, dict):
                    continue
                if message.get("type") in ("open", "close"):
                    await self._stop_following()
                if message.get("type") == "open":
                    identity = str(message.get("session", ""))
                    self._following = self._spawn(self._follow(identity))
                elif message.get("type") == "start":
                    self._keeper.run(self._start(message, [p["path"] for p in projects]))
                elif message.get("type") in ("send", "stop", "tune"):
                    identity = str(message.get("session", ""))
                    previous = self._acting.get(identity)
                    # Not dropped with the connection: a phone is pocketed right after Send.
                    self._acting[identity] = self._keeper.run(self._answer(message, previous))
        finally:
            sessions.cancel()
            await asyncio.gather(sessions, return_exceptions=True)
            await self._stop_following()

    async def _send_models(self) -> None:
        from pcode.preferences import EFFORTS

        try:
            models = await asyncio.to_thread(list_models)
        except Exception:
            logger.exception("Could not list the models")
            return  # Sessions keep the one they have.
        await self.send(type="models", models=models, efforts=EFFORTS)

    async def _start(self, message: dict, projects: list[str]) -> None:
        """Start a session with its first message. A phone that goes away meanwhile
        finds it in its list, so this outlives the connection."""
        identity, error = "", ""
        text = message.get("text")
        model, effort = str(message.get("model") or ""), str(message.get("effort") or "")
        try:
            if message.get("project") not in projects:
                error = "This project isn't on your Mac any more."
            elif not isinstance(text, str) or not text.strip():
                error = "There was nothing to send."
            else:
                entry = await start_session(message["project"], model)
                identity = entry.id
                self._keeper.keep(entry)
                if effort:
                    error = await self._act({"type": "tune", "session": identity, "effort": effort})
                if not error:
                    error = await self._act({"type": "send", "session": identity, "text": text})
        except StartError as failure:
            error = str(failure)
        except Exception:
            logger.exception("Could not start a session")
            error = "pcode could not start a session."
        tag = str(message.get("tag", ""))
        with contextlib.suppress(ConnectionClosed):
            await self.send(type="done", tag=tag, error=error, session=identity)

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
        """Send, stop or change the model, and why it failed ("" if it did not)."""
        from pcode.gateway import send_nowait
        from pcode.remote import HostError, request_host
        from pcode.rpc import RemoteError

        found = await asyncio.to_thread(self._index.find, str(message.get("session", "")))
        entry = found.entry
        try:
            if entry is None:
                if found.info is None or message["type"] == "stop":
                    return "This session isn't running any more."
                entry = await self._keeper.resume(found)
            if message["type"] == "stop":
                await request_host(entry, "cancel")
            elif message["type"] == "tune":
                return await tune(
                    entry, str(message.get("model") or ""), str(message.get("effort") or "")
                )
            elif isinstance(text := message.get("text"), str) and text.strip():
                # A session that failed to start takes messages only to drop them.
                if startup_error := (await request_host(entry, "peek")).get("startup_error"):
                    return f"This session could not start: {startup_error}"
                try:
                    await send_nowait(entry, text)
                    self._keeper.keep(entry)
                except HostError as error:
                    return f"{error} Your message may still arrive, so check before resending."
            else:
                return "There was nothing to send."
        except (HostError, RemoteError, StartError) as error:
            return str(error)
        except OSError:
            return "This session could not be reached."
        return ""

    async def _stop_following(self) -> None:
        if self._following is not None:
            self._following.cancel()
            await asyncio.gather(self._following, return_exceptions=True)
            self._following = None

    async def _watch_sessions(self) -> None:
        sent = None
        while True:
            rows = await asyncio.to_thread(self._index.rows)
            if rows != sent:
                await self.send(type="sessions", sessions=rows)
                sent = rows
            await asyncio.sleep(SESSION_POLL_SECONDS)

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
                elif transcript.call(method, args, message["kwargs"]):
                    await self._send_transcript(identity, transcript)
            await self._send_changed(identity, transcript)
            return ""
        finally:
            if flusher is not None:
                flusher.cancel()
                await asyncio.gather(flusher, return_exceptions=True)
            writer.close()

    async def _send_transcript(self, identity: str, transcript: Transcript) -> None:
        truncated = transcript.trim(ROW_LIMIT)
        transcript.take_changed()
        rows = transcript.rows
        await self.send(type="transcript", session=identity, rows=rows, truncated=truncated)

    async def _send_changed(self, identity: str, transcript: Transcript) -> None:
        if rows := transcript.take_changed():
            await self.send(type="rows", session=identity, rows=rows)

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


@contextlib.asynccontextmanager
async def listen(token: str, port: int = DEFAULT_PORT, keeper: _Keeper | None = None):
    """The server, as an async context manager."""
    from websockets.asyncio.server import serve

    expected = f"Bearer {token}".encode()

    def authorize(connection, request):
        given = request.headers.get_all("Authorization")
        if len(given) != 1 or not hmac.compare_digest(given[0].encode(), expected):
            return connection.respond(HTTPStatus.UNAUTHORIZED, f"{REFUSAL}\n")
        return None

    keeper, index = keeper or _Keeper(), SessionIndex()

    async def handle(socket) -> None:
        with contextlib.suppress(ConnectionClosed):
            await _Connection(socket, keeper, index).run()

    # `origins=[None]` refuses web pages: a browser always says where it is from.
    options = {"process_request": authorize, "origins": [None]}
    try:
        async with serve(handle, "127.0.0.1", port, **options) as server:
            yield server
    finally:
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
    async with listen(load_token(), port, keeper) as server:
        print(f"Serving pcode sessions on ws://127.0.0.1:{port}")
        print(f"The app's token is in {token_path()}", flush=True)
        if not service:
            await server.serve_forever()
        # launchd starts it again, on the pcode that is installed now.
        started_on = await asyncio.to_thread(code_fingerprint)
        while started_on == await asyncio.to_thread(code_fingerprint) or keeper.busy:
            await asyncio.sleep(UPDATE_SECONDS)
        print("pcode was updated; restarting", flush=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="pcode mobile", description="Let the iPhone app follow and drive the running sessions."
    )
    parser.add_argument(
        "action", nargs="?", choices=("status", "on", "off", "link", "reset"),
        help="on keeps it running in the background, also after a restart; off stops that; "
        "link prints what connects a phone (keep it private); reset disconnects every phone. "
        "Without one it serves until you stop it.",
    )  # fmt: skip
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--service", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.action:
        from pcode.mobile_setup import run

        return run(args.action)
    try:
        asyncio.run(_serve(args.port, args.service))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError) as error:
        print(f"pcode mobile: {error}", file=sys.stderr)
        return 1
    return 0
