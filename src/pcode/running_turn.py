"""The message a session is working on, from being taken off the queue until it has settled.

`Turns` is a collaborator of `SessionController`, which holds one as
`controller.turns`. There is at most one turn at a time, and it only goes forward:

    take -> (TAKEN) -> run -> (RUNNING) -> end -> (ENDED) -> settle -> none

TAKEN: off the queue, but something (an extension reload) comes before its work.
RUNNING: its task runs, or is unwinding after a stop. ENDED: the work is over, and
the view is being told. A `!command` is a turn like any other; a message nothing
is run for goes from TAKEN straight to ENDED.

A stop may be asked for until the turn has ended. The reason (`Stop`) is kept with
the turn: it says that the queue was seen to already, so a turn failing as it
unwinds takes nothing with it. Whether a turn stopped for a move is to be carried
on is `to_continue`, which outlives it, as a Ctrl+C can still come after.
"""

from __future__ import annotations

import asyncio
from collections.abc import Coroutine
from enum import Enum, auto

from pcode.message_queue import Message

# Queue modes of a message the user typed for the model: one a move stopped
# before its turn was journaled goes back in the queue rather than being lost.
RESENT_MODES = frozenset({"queue", "steering", "interrupt"})


class Stop(Enum):
    """Why a turn was asked to stop. The first reason stands, except that a Ctrl+C
    overrides any: what the user cancelled is not carried on."""

    CTRL_C = auto()
    # A message sent to be answered instead.
    INTERRUPT = auto()
    # It ran for longer than its host allows.
    TIMEOUT = auto()
    # The session is moving to another process, which continues it.
    MOVE = auto()


class RunningTurn:
    """One message being worked on, and what became of it so far."""

    def __init__(self, message: Message) -> None:
        self.message = message
        # The conversation's active node before it, so a move can tell a prompt
        # never journaled, which it puts back.
        self.node: str | None = None
        self.task: asyncio.Task | None = None
        self.stop: Stop | None = None
        # It failed on code a restart replaces: the next process tries it again.
        self.retry = False
        self.ended = False


class Turns:
    """The running turn, if there is one."""

    def __init__(self) -> None:
        self.current: RunningTurn | None = None
        # A turn stopped for a move is to be continued, there or, should the move
        # fail, here. A Ctrl+C meanwhile says otherwise.
        self.to_continue = False
        self._settled = asyncio.Event()
        self._settled.set()
        # Cleared while the turn compacts its context automatically.
        self._compacted = asyncio.Event()
        self._compacted.set()

    # --- What it is doing ---

    @property
    def task(self) -> asyncio.Task | None:
        """The turn's work, until it has ended."""
        turn = self.current
        return turn.task if turn is not None and not turn.ended else None

    @property
    def running(self) -> bool:
        return self.task is not None and not self.task.done()

    @property
    def starting(self) -> bool:
        """Whether a message was taken whose work has not begun."""
        return self.current is not None and self.current.task is None and not self.current.ended

    async def settled(self) -> None:
        """Wait until the turn loop is between messages, `after_turn` included."""
        await self._settled.wait()

    # --- Its life ---

    def take(self, message: Message) -> RunningTurn:
        self.current = RunningTurn(message)
        self._settled.clear()
        return self.current

    def run(self, work: Coroutine) -> asyncio.Task:
        self.current.task = asyncio.create_task(work)
        return self.current.task

    def end(self) -> None:
        """Its work is over, however it went."""
        if self.current is not None:
            self.current.ended = True

    def settle(self) -> None:
        self.current = None
        self._settled.set()

    # --- Stopping it ---

    def ask_to_stop(self, reason: Stop) -> bool:
        """Record why the turn is to stop; whether `reason` is the one that stands.

        `cancel` stops its task, once what an interrupted wait does is settled.
        """
        if reason is Stop.CTRL_C and self.current is not None:
            self.current.retry = False  # However far its hand-over has come.
        if not (self.running or self.starting):
            return False
        turn = self.current
        if turn.stop is None or reason is Stop.CTRL_C:
            turn.stop = reason
        return turn.stop is reason

    def cancel(self) -> None:
        # Only once: a second would interrupt saving what the first one stopped.
        if self.running and not self.task.cancelling():
            self.task.cancel()

    # --- Its automatic compaction, which a move waits for ---

    def compacting(self, under_way: bool) -> None:
        if under_way:
            self._compacted.clear()
        else:
            self._compacted.set()

    @property
    def is_compacting(self) -> bool:
        return self.running and not self._compacted.is_set()

    async def compacted(self) -> None:
        await self._compacted.wait()


def _last_turn_status(runtime) -> str:
    """How the conversation's last turn ended; "" when its last node is no turn."""
    tree = getattr(runtime, "tree", None)
    nodes = getattr(tree, "nodes", None)
    if not isinstance(nodes, dict) or not tree.active:
        return ""
    node = nodes.get(tree.active)
    return node.status if node is not None and node.kind == "turn" else ""


def interrupted_turn(runtime, *, failed: bool = False) -> bool:
    """Whether the conversation's last turn stopped short of completing (cancelled, or cut off).

    `failed` counts one that failed too.
    """
    statuses = ("cancelled", "interrupted", *(["failed"] if failed else []))
    return _last_turn_status(runtime) in statuses


def cancelled_turn(runtime) -> bool:
    """Whether the conversation's last turn was stopped, here or in an earlier process."""
    return _last_turn_status(runtime) == "cancelled"
