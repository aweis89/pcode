"""A session shared with another tool: opening it in Claude Code, and catching up after.

`OutsideSessions` is a collaborator of `SessionController`, which holds one as
`controller.outside`. It adds turns to the conversation only when the user asks;
on its own it only says that there are some.
"""

from __future__ import annotations

import asyncio
import logging
import os
import shlex
import time
from pathlib import Path
from typing import TYPE_CHECKING

from pcode.outside.readers import (
    LABELS,
    OutsideError,
    claude_answer,
    claude_opens_in,
    newer_turns,
    session_file,
)
from pcode.outside.store import link, write_turns

if TYPE_CHECKING:
    from pcode.controller import SessionController
    from pcode.outside.turns import Turn

logger = logging.getLogger(__name__)

# How often an idle session looks whether the other tool's file changed.
CHECK_SECONDS = 5.0


def turn_count(count: int) -> str:
    return "1 new turn" if count == 1 else f"{count} new turns"


class OutsideSessions:
    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        self._checked = 0.0
        # The link being watched, its file, and that file's time when last read.
        self._watching: dict | None = None
        self._file: Path | None = None
        self._read = 0.0
        # Whether this link's new turns were already announced.
        self._told = False

    @property
    def saved(self):
        return getattr(self.controller.runtime, "session", None)

    @property
    def link(self) -> dict | None:
        return self.saved.info.outside if self.saved is not None else None

    def _require_idle(self, name: str) -> None:
        if self.controller.activity.busy or self.controller.activity.queued_prompts:
            raise ValueError(f"{name} is unavailable while working. Cancel or wait, then retry.")

    async def _newer(self) -> list[Turn]:
        shared = self.link
        assert shared is not None
        return await newer_turns(
            shared["tool"], shared["id"], shared["seen"], self.controller.workspace
        )

    async def check(self) -> None:
        """Say so, once, when the other tool has added turns. Never raises."""
        now = time.monotonic()
        shared = self.link
        if shared is None or now - self._checked < CHECK_SECONDS:
            return
        self._checked = now
        try:
            if shared != self._watching:
                self._watching, self._read, self._told = shared, 0.0, False
                self._file = await asyncio.to_thread(session_file, shared["tool"], shared["id"])
            if self._told or self._file is None:
                return
            changed = self._file.stat().st_mtime
            # Left alone for a moment, so a turn still being answered isn't announced.
            if changed == self._read or time.time() - changed < CHECK_SECONDS:
                return
            self._read = changed
            turns = await self._newer()
        except OutsideError, OSError:
            return  # /catch-up says why, when asked.
        except Exception:
            logger.warning("could not check %s for new turns", shared["tool"], exc_info=True)
            return
        if turns and self.link == shared:
            self._told = True
            self.controller.view.note(
                f"{turn_count(len(turns))} in {LABELS[shared['tool']]}. "
                f"/catch-up brings {'it' if len(turns) == 1 else 'them'} here."
            )

    async def catch_up(self, argument: str) -> None:
        """`/catch-up`: add what was said in the other tool since this copy was made."""
        if argument:
            raise ValueError("/catch-up takes no arguments.")
        shared = self.link
        if shared is None:
            raise ValueError(
                "This session isn't shared with another tool. /import copies one from "
                "Claude Code, Antigravity, Grok Build or Codex; /open-in-claude shares this one."
            )
        self._require_idle("/catch-up")
        label = LABELS[shared["tool"]]
        controller = self.controller
        with controller.changing_branch():
            with controller.activity.waiting(f"Reading the {label} session"):
                turns = await self._newer()
            if not turns:
                controller.view.flash(f"Nothing new in {label}.")
                return
            last, branched = await self._add(turns, label, shared["node"])
            saved = self.saved
            saved.info.outside = link(
                shared["tool"], shared["id"], turns[-1].key, last, shared["source"]
            )
            saved.save_info()
        controller.branch_changed()
        if branched:
            controller.view.note(
                f"This session had moved on since, so {turn_count(len(turns))} from {label} "
                "went on a branch of their own. /tree switches to it."
            )
        else:
            controller.view.note(f"Added {turn_count(len(turns))} from {label}.")

    async def _add(self, turns: list[Turn], label: str, after: str | None) -> tuple[str, bool]:
        """Add turns after our turn `after`; the last one's ID.

        If the conversation has moved on since, they become a branch and it stays
        where it was, which the second value says.
        """
        runtime = self.controller.runtime
        if runtime.recovery_blocked:
            raise ValueError(runtime.recovery_blocked)
        session, tip = runtime.session, runtime.tree.active
        history = await session.history_at(after)
        try:
            last = await write_turns(session, turns, label=label, parent=after, history=history)
        except BaseException:
            # What was written stays as a branch; the conversation goes on from where it was.
            await runtime.navigate(tip)
            raise
        runtime.turns += len(turns)
        session.info.turns = runtime.turns
        branched = tip != after
        await runtime.navigate(tip if branched else last)
        return last, branched

    async def open_in_claude(self) -> dict[str, str]:
        """The command that opens this conversation in Claude Code, and where to run it."""
        saved = self.saved
        if saved is None or not saved.tree.active:
            raise ValueError("Nothing to open yet: send a message first.")
        self._require_idle("/open-in-claude")
        cwd = str(self.controller.workspace)
        shared = self.link
        if (
            shared
            and shared["tool"] == "claude"
            and shared["node"] == saved.tree.active
            and await asyncio.to_thread(claude_opens_in, shared["id"], cwd)
        ):
            identity = shared["id"]  # It has all of this already.
        else:
            await self._require_caught_up()
            identity = await self._fork_for_claude(cwd)
        # The session is in this process's Claude profile. Pcode.app runs the command in a
        # shell of its own, which may be set to another, or set to one when this has none.
        profile = os.environ.get("CLAUDE_CONFIG_DIR")
        setting = f"CLAUDE_CONFIG_DIR={shlex.quote(profile)}" if profile else "-u CLAUDE_CONFIG_DIR"
        return {"command": f"env {setting} claude --resume {identity}", "directory": cwd}

    async def _require_caught_up(self) -> None:
        """Refuse to share with a new session while the last one has turns not yet here."""
        if (shared := self.link) is None:
            return
        try:
            turns = await self._newer()
        except OutsideError:
            return  # Gone or rewound: there is nothing left to bring over.
        if turns:
            raise ValueError(
                f"{turn_count(len(turns))} in {LABELS[shared['tool']]} would be left behind. "
                "/catch-up first, then try again."
            )

    async def _fork_for_claude(self, cwd: str) -> str:
        """A Claude Code session of its own holding this conversation; its ID."""
        from claude_agent_sdk import fork_session, get_session_messages

        saved = self.saved
        node = saved.tree.active
        history = self.controller.runtime.history
        last = history[-1] if history else None
        answer = None
        # Another provider's answer is in no Claude Code session.
        if getattr(last, "provider_name", None) == "claude" and last.provider_response_id:
            answer = await asyncio.to_thread(claude_answer, last.provider_response_id, cwd)
        if answer is None:
            raise ValueError(
                "Claude Code can only open a conversation whose last answer came from a "
                "claude: model in this folder. Send one message on one, then try again."
            )
        source, upto = answer
        title = saved.info.name or saved.info.title

        def fork() -> tuple[str, str]:
            made = fork_session(source, directory=cwd, up_to_message_id=upto, title=title)
            return made.session_id, get_session_messages(made.session_id)[-1].uuid

        try:
            identity, seen = await asyncio.to_thread(fork)
        except (OSError, ValueError, IndexError) as error:
            raise ValueError(f"Could not prepare the session for Claude Code: {error}") from error
        saved.info.outside = link(
            "claude", identity, seen, node, (self.link or {}).get("source", "")
        )
        saved.save_info()
        return identity

    async def open_in_claude_command(self, argument: str) -> None:
        """`/open-in-claude` in a terminal, which shows the command to run."""
        if argument:
            raise ValueError("/open-in-claude takes no arguments.")
        opened = await self.open_in_claude()
        self.controller.view.note(
            "Open this conversation in Claude Code with:\n"
            f"cd {shlex.quote(opened['directory'])} && {opened['command']}\n"
            "Back here, /catch-up brings over what you did there."
        )
