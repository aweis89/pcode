"""`pcode mobile`: the running sessions, served to the iPhone app over one WebSocket.

Session hosts speak a protocol whose version has to match exactly, on one Unix
socket each. A phone can have neither: its app updates on its own schedule and
reaches the Mac through one connection. So this process watches the hosts and
sends plain rows that are already reduced for display.

It attaches as a transcript observer, and sends and stops through calls that need
no terminal. So a phone never counts as one: nothing is marked seen, and no
approval is routed to it.

It listens on loopback and every connection needs the token in `token_path()`.
Messages are one JSON object per frame. From the server:

    {"type": "hello", "version": 2}
    {"type": "sessions", "sessions": [{"id", "title", "project", "state", ...}]}
    {"type": "transcript", "session": id, "rows": [...], "truncated": bool}
    {"type": "rows", "session": id, "rows": [...]}      # new rows, or changed ones by id
    {"type": "status", "session": id, "working": bool, "queued": [str]}
    {"type": "ended", "session": id, "message": str}
    {"type": "done", "tag": str, "error": str}          # "" when the host took it

From the app:

    {"type": "open", "session": id}                     # replaces the one open before
    {"type": "close"}
    {"type": "send", "session": id, "tag": str, "text": str}
    {"type": "stop", "session": id, "tag": str}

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
import secrets
import sys
from http import HTTPStatus
from pathlib import Path

from websockets.exceptions import ConnectionClosed

from pcode.host_protocol import LINE_LIMIT, HostEntry, dumps, list_hosts, read_message, socket_path

logger = logging.getLogger(__name__)

VERSION = 2
DEFAULT_PORT = 8790
SESSION_POLL_SECONDS = 2.0
# Streamed text is merged for this long, so a fast reply is a few frames a second.
FLUSH_SECONDS = 0.1
# The newest rows a phone gets on opening a session.
ROW_LIMIT = 200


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


def session_row(entry: HostEntry) -> dict:
    return {
        "id": entry.id,
        "title": entry.label(),
        "project": Path(entry.workspace).name,
        "model": entry.model,
        "state": "waiting" if entry.waiting_for_user else entry.state,
        "unseen": entry.unseen,
        "updated": entry.updated,
    }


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

    def __init__(self, socket) -> None:
        self.socket = socket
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
        sessions = self._spawn(self._watch_sessions())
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
                elif message.get("type") in ("send", "stop"):
                    identity = str(message.get("session", ""))
                    previous = self._acting.get(identity)
                    self._acting[identity] = self._spawn(self._answer(message, previous))
        finally:
            sessions.cancel()
            await asyncio.gather(sessions, return_exceptions=True)
            await self._stop_following()
            for task in self._acting.values():
                task.cancel()
            await asyncio.gather(*self._acting.values(), return_exceptions=True)

    async def _answer(self, message: dict, previous: asyncio.Task | None) -> None:
        """Do what `message` asks, after the session's `previous` one: messages arrive in
        the order they were typed, and a stuck session holds up no other."""
        if previous is not None:
            await asyncio.wait([previous])
        error = await self._act(message)
        await self.send(type="done", tag=str(message.get("tag", "")), error=error)

    async def _act(self, message: dict) -> str:
        """Send or stop, and why it failed ("" if it did not)."""
        from pcode.gateway import send_nowait
        from pcode.remote import HostError, request_host
        from pcode.rpc import RemoteError

        entries = await asyncio.to_thread(list_hosts)
        entry = next((entry for entry in entries if entry.id == message.get("session")), None)
        if entry is None:
            return "This session isn't running any more."
        try:
            if message["type"] == "stop":
                await request_host(entry, "cancel")
            elif isinstance(text := message.get("text"), str) and text.strip():
                # A session that failed to start takes messages only to drop them.
                if startup_error := (await request_host(entry, "peek")).get("startup_error"):
                    return f"This session could not start: {startup_error}"
                try:
                    await send_nowait(entry, text)
                except HostError as error:
                    return f"{error} Your message may still arrive, so check before resending."
            else:
                return "There was nothing to send."
        except (HostError, RemoteError) as error:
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
            rows = [session_row(entry) for entry in await asyncio.to_thread(list_hosts)]
            if rows != sent:
                await self.send(type="sessions", sessions=rows)
                sent = rows
            await asyncio.sleep(SESSION_POLL_SECONDS)

    async def _follow(self, identity: str) -> None:
        """Send session `identity`'s transcript, then what changes, until its host goes."""
        message = "This session isn't running any more."
        # Only a listed id becomes a path.
        if any(entry.id == identity for entry in await asyncio.to_thread(list_hosts)):
            try:
                message = await self._observe(identity) or message
            except OSError:
                pass
            except ConnectionClosed:
                raise
            except Exception:
                # Reconnecting would only fail on the same conversation again.
                logger.exception("Could not follow session %s", identity)
                message = "pcode could not show this session."
        await self.send(type="ended", session=identity, message=message)

    async def _observe(self, identity: str) -> str:
        from pcode.host import TRANSCRIPT_OBSERVER_VERSION

        path = str(socket_path(identity))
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
            flusher = self._spawn(self._flush(identity, transcript))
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

    async def _flush(self, identity: str, transcript: Transcript) -> None:
        while True:
            await asyncio.sleep(FLUSH_SECONDS)
            await self._send_changed(identity, transcript)


async def _handle(socket) -> None:
    with contextlib.suppress(ConnectionClosed):
        await _Connection(socket).run()


def listen(token: str, port: int = DEFAULT_PORT):
    """The server, as an async context manager."""
    from websockets.asyncio.server import serve

    expected = f"Bearer {token}".encode()

    def authorize(connection, request):
        given = request.headers.get_all("Authorization")
        if len(given) != 1 or not hmac.compare_digest(given[0].encode(), expected):
            return connection.respond(HTTPStatus.UNAUTHORIZED, "Wrong or missing token.\n")
        return None

    # `origins=[None]` refuses web pages: a browser always says where it is from.
    return serve(_handle, "127.0.0.1", port, process_request=authorize, origins=[None])


async def _serve(port: int) -> None:
    async with listen(load_token(), port) as server:
        print(f"Serving pcode sessions on ws://127.0.0.1:{port}")
        print(f"The app's token is in {token_path()}", flush=True)
        await server.serve_forever()


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="pcode mobile", description="Let the iPhone app follow and drive the running sessions."
    )
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    args = parser.parse_args(argv)
    try:
        asyncio.run(_serve(args.port))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError) as error:
        print(f"pcode mobile: {error}", file=sys.stderr)
        return 1
    return 0
