"""Copying outside turns into a pcode session, and finding what there is to copy."""

from __future__ import annotations

import asyncio
import logging
import time
from collections import Counter
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any
from uuid import uuid4

from pcode.outside import readers
from pcode.outside.own import without_own
from pcode.outside.readers import LABELS, Conversation, Found, OutsideError
from pcode.outside.turns import Turn, model_messages, rows

if TYPE_CHECKING:
    from pydantic_ai.messages import ModelMessage

    from pcode.sessions import SavedSession, SessionInfo

logger = logging.getLogger(__name__)

# How far back a new project's offer looks.
RECENT_DAYS = 30


@dataclass(frozen=True)
class Listed:
    """An outside session to offer, and the pcode session it was already copied to."""

    found: Found
    imported: str = ""


@dataclass(frozen=True)
class Listing:
    sessions: list[Listed]
    # Tools that are installed but did not answer, by their labels.
    unreachable: list[str]


def offer(listing: Listing, now: float | None = None) -> str:
    """What to say of a new project's outside sessions, e.g. "3 Claude Code sessions"."""
    oldest = (time.time() if now is None else now) - RECENT_DAYS * 86_400
    counts = Counter(item.found.label for item in listing.sessions if item.found.updated >= oldest)
    return " and ".join(
        f"{count} {label} session{'s' if count != 1 else ''}" for label, count in counts.items()
    )


async def offer_for_new_project(workspace: Path, root: Path | None = None) -> str:
    """The offer for a project pcode has no sessions in yet, else "".

    Only from tools whose sessions are files: this runs unasked at startup, and
    must not start another CLI.
    """
    from pcode.sessions import list_sessions
    from pcode.worktree import repo_scope, session_scope

    def used_here() -> bool:
        scope = repo_scope(workspace)
        saved = list_sessions(root, include_archived=True)
        return any(session_scope(info) == scope for info in saved if info.has_activity)

    if await asyncio.to_thread(used_here):
        return ""
    listing = await find(workspace, root, files_only=True)
    return offer(listing)


async def find(
    workspace: Path, root: Path | None = None, tool: str = "", *, files_only: bool = False
) -> Listing:
    """Every tool's sessions in this project, newest first, without pcode's own."""
    from pcode.sessions import list_sessions

    saved = await asyncio.to_thread(list_sessions, root, include_archived=True)
    names = ("claude", "codex") if files_only else tuple(LABELS)
    tools = [name for name in names if tool in {"", name} and readers.available(name)]
    replies = await asyncio.gather(
        *(readers.sessions(name, workspace) for name in tools), return_exceptions=True
    )
    return await asyncio.to_thread(_listing, workspace, saved, dict(zip(tools, replies)))


def _listing(workspace: Path, saved: list[SessionInfo], replies: dict[str, Any]) -> Listing:
    from pcode.worktree import repo_scope

    scope = repo_scope(workspace)
    scopes: dict[str, bool] = {}

    def here(folder: str) -> bool:
        if folder not in scopes:
            path = Path(folder)
            # A worktree that is gone can still be told by the project it was under.
            scopes[folder] = bool(folder) and (
                repo_scope(path) == scope if path.is_dir() else path.is_relative_to(scope)
            )
        return scopes[folder]

    copies = {
        info.outside["source"]: info.id
        for info in saved
        # A fork keeps its source's link; the source is the copy to open. An archived
        # copy was put away, so picking its original makes a new one.
        if info.outside
        and info.outside.get("source")
        and not info.forked_from
        and not info.archived_at
    }
    listed: list[Listed] = []
    unreachable: list[str] = []
    for tool, reply in replies.items():
        if isinstance(reply, BaseException):
            logger.warning("could not list %s sessions: %r", tool, reply)
            unreachable.append(LABELS[tool])
            continue
        sessions = [session for session in reply if here(session.cwd)]
        if tool in {"antigravity", "grok"}:
            sessions = without_own(tool, sessions, saved)
        listed += [Listed(found, copies.get(found.ref, "")) for found in sessions]
    listed.sort(key=lambda item: item.found.updated, reverse=True)
    return Listing(listed, unreachable)


def parse_ref(ref: str) -> tuple[str, str]:
    tool, _, identity = ref.partition(":")
    if tool not in LABELS or not identity:
        raise OutsideError(f"Not a session to import: {ref!r}. Use TOOL:ID, as `--list` shows it.")
    return tool, identity


async def write_turns(
    session: SavedSession,
    turns: Sequence[Turn],
    *,
    label: str,
    parent: str | None,
    history: Sequence[ModelMessage],
) -> str:
    """Record `turns` after `parent`, whose model history is `history`; the last one's ID.

    A turn's history is saved before the turn is, so an interruption leaves no
    turn that cannot be continued from.
    """
    from pydantic_ai_harness.step_persistence import ContinuableSnapshot

    # All of it first: a turn that can't be converted must not leave the ones before it.
    made = [
        (turn, run_id, messages, rows(turn, run_id))
        for turn, messages in zip(turns, model_messages(turns, label), strict=True)
        for run_id in [str(uuid4())]
    ]
    so_far = list(history)
    for turn, run_id, messages, events in made:
        so_far += messages
        await session.store.save_snapshot(
            ContinuableSnapshot(
                run_id=run_id,
                step_index=0,
                messages=list(so_far),
                conversation_id=session.info.id,
            )
        )
        stamp = {"time": turn.time} if turn.time else {}
        session.append(
            "turn_started",
            prompt=turn.prompt,
            run_id=run_id,
            parent_id=parent,
            continuation=False,
            request="",
            **stamp,
        )
        for event in events:
            session.event(event, run_id=run_id)
        session.append("turn_completed", run_id=run_id, **stamp)
        parent = run_id
    if parent is None:
        raise OutsideError("There is nothing in that session to import.")
    return parent


def link(tool: str, identity: str, seen: str, node: str | None, source: str = "") -> dict:
    """What a session remembers of the outside one it shares a conversation with.

    `seen` is the last outside turn it holds, and `node` the pcode turn that was
    then the latest. `source` is the reference it was imported from, "" for a
    session begun here; it outlasts a link to another session.
    """
    return {"tool": tool, "id": identity, "seen": seen, "node": node, "source": source}


async def import_session(ref: str, workspace: Path, model: str, root: Path | None = None) -> str:
    """Copy an outside session into a new pcode one; its ID. The original is only read."""
    from pcode.sessions import SavedSession, delete_session

    tool, identity = parse_ref(ref)
    source: Conversation = await readers.conversation(tool, identity, workspace)
    if not source.turns:
        raise OutsideError("There is nothing in that session to import.")
    # Where the work is: its own checkout, unless that has been removed since.
    place = Path(source.cwd) if source.cwd and Path(source.cwd).is_dir() else workspace
    session = SavedSession.create(model, place, root)
    try:
        last = await write_turns(session, source.turns, label=LABELS[tool], parent=None, history=())
        session.info.title = source.title or None
        session.info.turns = len(source.turns)
        session.info.status = "complete"
        session.info.outside = link(tool, identity, source.turns[-1].key, last, ref)
        session.save_info()
    except BaseException:
        session.close()
        delete_session(session.info.id, root)
        raise
    session.close()
    return session.info.id
