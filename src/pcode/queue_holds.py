"""What holds queued messages back, by name.

`QueueHolds` is a collaborator of `SessionController`, which has one as
`controller.holds`. Work that messages must wait for takes a `Hold` of its kind
before it starts and releases that same hold once it is over. The queue is open
while nobody has one. Two holders of a kind are apart: neither can let through
what the other still holds back.
"""

from __future__ import annotations

import asyncio
from collections.abc import Callable
from enum import Enum


class HoldKind(Enum):
    """Why messages wait."""

    # The agent is not built yet. Released once, for good.
    STARTUP = "startup"
    # A slash command waits or runs, or the browser pane is being switched.
    COMMAND = "command"
    # MCP servers are being enabled, signed in to, or signed out of.
    MCP = "mcp"
    # The conversation's history is being compacted.
    HISTORY = "history"
    # The conversation is moving to another branch: `/tree`, a side-thread merge.
    # Slash commands wait too, as a merge runs outside their queue.
    BRANCH = "branch"
    # The session is moving to another process, which is to run what waits.
    MOVE = "move"


class Hold:
    """One holder's claim on the queue, from `QueueHolds.take` until `release`."""

    def __init__(self, holds: QueueHolds, kind: HoldKind) -> None:
        self._holds = holds
        self.kind = kind

    def release(self) -> None:
        """Let go. A second time does nothing."""
        self._holds._release(self)

    def __enter__(self) -> Hold:
        return self

    def __exit__(self, *_error: object) -> None:
        self.release()


class QueueHolds:
    """The holds taken on the queue, and those waiting for them to go."""

    def __init__(self) -> None:
        self._taken: list[Hold] = []
        self._changed = asyncio.Event()

    def take(self, kind: HoldKind) -> Hold:
        hold = Hold(self, kind)
        self._taken.append(hold)
        return hold

    def _release(self, hold: Hold) -> None:
        if hold in self._taken:
            self._taken.remove(hold)
            self.wake()

    def held(self, *kinds: HoldKind) -> bool:
        """Whether anyone has a hold of one of `kinds`, or any hold at all."""
        return any(not kinds or hold.kind in kinds for hold in self._taken)

    def wake(self) -> None:
        """Have those in `until` look again: something they wait for changed."""
        self._changed.set()

    async def until(self, ready: Callable[[], bool]) -> None:
        """Wait until `ready`, looked at again after each change."""
        while not ready():
            # Cleared by whoever looks first; the rest have been woken all the same.
            self._changed.clear()
            await self._changed.wait()

    async def until_free(self, *kinds: HoldKind) -> None:
        """Wait until nobody has a hold of one of `kinds`, or any hold at all."""
        await self.until(lambda: not self.held(*kinds))

    def describe(self) -> str:
        """Every kind and whether it is held, for a log."""
        return ", ".join(
            f"{kind.value}={'held' if self.held(kind) else 'open'}" for kind in HoldKind
        )
