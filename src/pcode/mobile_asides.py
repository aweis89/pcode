"""`/btw` side-thread streaming and RPCs for `pcode mobile`."""

from __future__ import annotations

import asyncio
import contextlib
import logging
import time
from collections.abc import Awaitable, Callable
from typing import TYPE_CHECKING

from websockets.exceptions import ConnectionClosed

from pcode.host_protocol import LINE_LIMIT, HostEntry, dumps, read_message, socket_path
from pcode.mobile_options import TUNE_SECONDS

if TYPE_CHECKING:
    from pcode.mobile_files import AnswerFiles
    from pcode.mobile_sessions import Found, SessionIndex

logger = logging.getLogger(__name__)


def saved_asides(found: Found) -> list[dict]:
    """Saved `/btw` side threads from a stopped session's journal."""
    from pcode.sessions import SessionError, SessionJournal

    try:
        journal = SessionJournal.read(found.directory)
    except OSError, SessionError:
        return []
    conversation = journal.info.id if journal.info else ""
    asides: list[dict] = []
    for node in journal.tree.nodes.values():
        side = node.side
        if not side:
            continue
        status = side.get("status") or {"completed": "answered"}.get(node.status, node.status)
        thread = side.get("thread") or node.id
        entry = {
            "id": node.id,
            "question": node.prompt,
            "model": side.get("model", ""),
            "label": side.get("label", ""),
            "effort": side.get("effort", ""),
            "status": status,
            "answer": node.response,
            "activity": "",
            "error": side.get("error", ""),
            "thread": thread,
            "conversation": conversation,
            "base": node.parent if thread == node.id else None,
            "bridged": side.get("kept", ""),
            "steers": [],
            "queued": [],
            "replied": status == "answered",
            "recorded": True,
            "read": True,
        }
        if elapsed := side.get("elapsed"):
            entry["elapsed"] = round(float(elapsed), 2)
        asides.append(entry)
    return asides


def aside_argument(text: str, model: str = "", effort: str = "") -> str:
    """Prefix `text` with `$model[+effort]` or `+effort` unless it already names a target.

    Ignores quoted (`>`) lines to match `pcode.aside._split_targets`.
    """
    from pcode.aside import _split_targets
    from pcode.preferences import EFFORTS

    cleaned = text.strip()
    if _split_targets(cleaned)[0]:
        return cleaned
    model = model.strip()
    effort = effort.strip().lower()
    suffix = f"+{effort}" if effort in EFFORTS else ""
    if (
        model
        and ":" in model
        and not model.startswith("team:")
        and not any(c.isspace() for c in model)
    ):
        target = f"${model}{suffix}"
    else:
        target = suffix
    return f"{target} {cleaned}" if target else cleaned


def format_aside(raw: dict, started_at_cache: dict[str, float]) -> dict:
    """Convert a host `aside_state` dict to cross-device wall-clock timing fields."""
    aside_id = str(raw.get("id") or "")
    status = str(raw.get("status") or "running")
    started = raw.get("started")
    finished = raw.get("finished")
    formatted = {
        "id": aside_id,
        "question": str(raw.get("question") or ""),
        "model": str(raw.get("model") or ""),
        "label": str(raw.get("label") or ""),
        "effort": str(raw.get("effort") or ""),
        "status": status,
        "answer": str(raw.get("answer") or ""),
        "activity": str(raw.get("activity") or ""),
        "error": str(raw.get("error") or ""),
        "thread": str(raw.get("thread") or ""),
        "conversation": str(raw.get("conversation") or ""),
        "base": raw.get("base"),
        "bridged": str(raw.get("bridged") or ""),
        "steers": [str(s) for s in (raw.get("steers") or ())],
        "queued": [str(q) for q in (raw.get("queued") or ())],
        "replied": bool(raw.get("replied")),
        "recorded": bool(raw.get("recorded")),
        "read": bool(raw.get("read")),
    }
    if isinstance(raw.get("elapsed"), (int, float)):
        formatted["elapsed"] = round(float(raw["elapsed"]), 2)
    elif (
        isinstance(started, (int, float))
        and isinstance(finished, (int, float))
        and finished >= started
    ):
        formatted["elapsed"] = round(float(finished - started), 2)
    if status == "running":
        if aside_id in started_at_cache:
            formatted["started_at"] = started_at_cache[aside_id]
        elif isinstance(started, (int, float)):
            started_at = round(time.time() - max(0.0, time.monotonic() - float(started)), 2)
            started_at_cache[aside_id] = started_at
            formatted["started_at"] = started_at
    else:
        started_at_cache.pop(aside_id, None)
    return formatted


async def act_aside(
    kind: str, entry: HostEntry, message: dict, keep: Callable[[HostEntry], None]
) -> str | tuple[str, dict]:
    """Run a side-thread action (`ask_aside`, `follow_up_aside`, `keep_aside`, `stop_aside`)."""
    from pcode.remote import request_host
    from pcode.rpc import RemoteError

    if kind == "stop_aside":
        thread = str(message.get("thread") or "").strip()
        try:
            await request_host(entry, "query", "cancel_aside", thread)
        except RemoteError as error:
            if "Unknown query" not in str(error):
                raise
            await request_host(entry, "cancel_asides")
        return ""
    if kind == "ask_aside":
        text = message.get("text")
        if not isinstance(text, str) or not text.strip():
            return "Ask a side question first."
        if startup_error := (await request_host(entry, "peek")).get("startup_error"):
            return f"This session could not start: {startup_error}"
        argument = aside_argument(
            text, str(message.get("model") or ""), str(message.get("effort") or "")
        )
        thread = ""
        try:
            reply = await request_host(
                entry, "query", "start_aside", argument, timeout=TUNE_SECONDS
            )
            if isinstance(reply, str):
                thread = reply
        except RemoteError as error:
            if "Unknown query" not in str(error):
                raise
            await request_host(entry, "command", f"/btw {argument}")
        keep(entry)
        return ("", {"thread": thread} if thread else {})
    if kind == "follow_up_aside":
        thread = str(message.get("thread") or "").strip()
        text = message.get("text")
        if not thread:
            return "Choose a side thread first."
        if not isinstance(text, str) or not text.strip():
            return "There was nothing to send."
        if startup_error := (await request_host(entry, "peek")).get("startup_error"):
            return f"This session could not start: {startup_error}"
        mode = str(message.get("mode") or "steering")
        if mode not in ("steering", "queue"):
            mode = "steering"
        argument = aside_argument(
            text, str(message.get("model") or ""), str(message.get("effort") or "")
        )
        args = [thread, argument] if mode == "steering" else [thread, argument, mode]
        await request_host(entry, "query", "follow_up_aside", *args, timeout=TUNE_SECONDS)
        keep(entry)
        return ""
    if kind == "keep_aside":
        thread = str(message.get("thread") or "").strip()
        action = str(message.get("action") or "").strip()
        instructions = str(message.get("instructions") or "").strip()
        if not thread or action not in ("summary", "merge"):
            return "Choose Summarize or Merge on a side thread."
        await request_host(
            entry,
            "query",
            "keep_thread",
            thread,
            action,
            instructions,
            timeout=TUNE_SECONDS,
        )
        keep(entry)
        return ""
    return "Unknown side-thread request."


async def mark_asides_read(index: SessionIndex, message: dict) -> str:
    """Mark finished side answers as read on the host; returns an error string or ''."""
    from pcode.remote import HostError, request_host
    from pcode.rpc import RemoteError

    identity = str(message.get("session") or "")
    raw_ids = message.get("ids")
    ids = (
        [str(item) for item in raw_ids if isinstance(item, str) and item]
        if isinstance(raw_ids, list)
        else []
    )
    if not ids:
        return ""
    found = await asyncio.to_thread(index.find, identity)
    if found.entry is None:
        return ""
    try:
        await request_host(found.entry, "asides_read", ids)
    except (HostError, RemoteError, OSError) as exc:
        return str(exc)
    return ""


class AsideFollower:
    """Streams `/btw` side threads for one open session over a phone connection."""

    def __init__(
        self,
        *,
        index: SessionIndex,
        send: Callable[..., Awaitable[None]],
        files: Callable[[], AnswerFiles],
        describe: Callable[[str], Awaitable[dict]],
        spawn: Callable[[Awaitable[None]], asyncio.Task],
        looks: set[asyncio.Task],
        appends: bool,
        saved_state: Callable[[Found], tuple],
        follow_seconds: float,
        look_seconds: float,
    ) -> None:
        self._index = index
        self._send = send
        self._files = files
        self._describe = describe
        self._spawn = spawn
        self._looks = looks
        self._appends = appends
        self._saved_state = saved_state
        self._follow_seconds = follow_seconds
        self._look_seconds = look_seconds
        self._written: dict[str, dict] = {}
        self._latest: dict[str, dict] = {}
        self._described: dict[str, dict] = {}
        self._started_at: dict[str, float] = {}

    async def follow(self, identity: str) -> None:
        shown = None
        try:
            while True:
                found = await asyncio.to_thread(self._index.find, identity)
                if found.entry is not None:
                    with contextlib.suppress(OSError):
                        ok = await self._observe(identity, found.entry)
                        if ok:
                            shown = None
                        else:
                            return
                elif found.info is None:
                    return
                elif shown != (now := await asyncio.to_thread(self._saved_state, found)):
                    await self._send_all(identity, await asyncio.to_thread(saved_asides, found))
                    shown = now
                await asyncio.sleep(self._follow_seconds)
        except ConnectionClosed:
            raise
        except Exception:
            logger.exception("Could not follow side threads of session %s", identity)

    async def _observe(self, identity: str, entry: HostEntry) -> bool:
        from pcode import drawer

        path = str(socket_path(entry.id))
        reader, writer = await asyncio.open_unix_connection(path, limit=LINE_LIMIT)
        try:
            writer.write(dumps({"type": "observe", "version": drawer.OBSERVER_VERSION}))
            await writer.drain()
            welcome = await read_message(reader)
            if welcome is None:
                # Transient EOF (host shutting down or restarting): retry or fall back to journal.
                return True
            if welcome.get("type") != "ready":
                return False
            while (message := await read_message(reader)) is not None:
                if message.get("type") != "notify":
                    continue
                method, args = message["method"], message["args"]
                if method == "asides" and args and isinstance(args[0], list):
                    raw = [item for item in args[0] if isinstance(item, dict)]
                    formatted = [format_aside(item, self._started_at) for item in raw]
                    await self._send_all(identity, formatted)
                elif method == "aside_changed" and args and isinstance(args[0], dict):
                    await self._send_one(identity, format_aside(args[0], self._started_at))
            return True
        finally:
            writer.close()

    async def _send_all(self, identity: str, asides: list[dict]) -> None:
        files = self._files()
        self._latest = {a["id"]: a for a in asides if a.get("id")}
        await self._attach_media(identity, files, asides)
        if files is not self._files():
            return
        self._written = {a["id"]: dict(a) for a in asides if a.get("status") == "running"}
        await self._send(type="asides", session=identity, asides=asides)

    async def _send_one(self, identity: str, aside: dict) -> None:
        files = self._files()
        aside_id = aside["id"]
        self._latest[aside_id] = aside
        await self._attach_media(identity, files, [aside])
        if files is not self._files():
            return
        if self._appends and aside.get("status") == "running":
            before = self._written.get(aside_id)
            if (
                before is not None
                and aside["answer"].startswith(before["answer"])
                and before | {"answer": aside["answer"]} == aside
            ):
                delta = aside["answer"][len(before["answer"]) :]
                before["answer"] = aside["answer"]
                if delta:
                    await self._send(
                        type="aside_appended", session=identity, id=aside_id, text=delta
                    )
                return
        if aside.get("status") == "running":
            self._written[aside_id] = dict(aside)
        else:
            self._written.pop(aside_id, None)
        await self._send(type="aside_changed", session=identity, aside=aside)

    async def _attach_media(self, identity: str, files: AnswerFiles, asides: list[dict]) -> None:
        """Attach cached or freshly-described media metadata to `asides`.

        Re-attaches cached media on every emit so read/bridged/streaming updates never
        drop media or break `aside_appended` diffs, and slow follow-ups update the latest
        aside snapshot rather than re-sending stale text or status.
        """
        need_describe: dict[str, list[str]] = {}
        for aside in asides:
            aside_id = str(aside.get("id") or "")
            if not aside_id:
                continue
            paths = files.aside_media_paths(aside)
            if not paths:
                continue
            if all(path in self._described for path in paths):
                aside["media"] = [self._described[path] for path in paths]
            else:
                need_describe[aside_id] = paths
        if not need_describe:
            return
        looks: dict[str, asyncio.Task[dict]] = {}
        for paths in need_describe.values():
            for name in paths:
                if name not in self._described and name not in looks:
                    looks[name] = look = asyncio.create_task(self._describe(name))
                    self._looks.add(look)
                    look.add_done_callback(self._looks.discard)
        if looks:
            await asyncio.wait(looks.values(), timeout=self._look_seconds)
            if files is not self._files():
                return
            for name, look in looks.items():
                if look.done() and not look.cancelled():
                    self._described[name] = look.result()

        def fill(aside: dict, paths: list[str]) -> bool:
            aside["media"] = [
                self._described.get(name, {"path": name, "pending": True}) for name in paths
            ]
            return all(name in self._described for name in paths)

        async def follow_up(aside_id: str, paths: list[str]) -> None:
            pending = [looks[name] for name in paths if name in looks]
            if pending:
                await asyncio.wait(pending)
            if files is not self._files():
                return
            for name in paths:
                if (look := looks.get(name)) is not None and look.done() and not look.cancelled():
                    self._described[name] = look.result()
            current = self._latest.get(aside_id)
            if current is None:
                return
            current_paths = files.aside_media_paths(current)
            if not current_paths:
                return
            fill(current, current_paths)
            if current.get("status") == "running":
                self._written[aside_id] = dict(current)
            await self._send(type="aside_changed", session=identity, aside=current)

        for aside in asides:
            aside_id = str(aside.get("id") or "")
            if (paths := need_describe.get(aside_id)) is None:
                continue
            if not fill(aside, paths):
                self._spawn(follow_up(aside_id, paths))
