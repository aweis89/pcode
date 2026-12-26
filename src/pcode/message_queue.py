"""What waits its turn in a session: messages for the model, and slash commands.

`MessageQueue` is a collaborator of `SessionController`, which holds one as
`controller.queue`. It keeps both in the order they were sent and says which may
go next; running them is the controller's (`consume`, `consume_commands`). What
holds the queue up is `pcode.queue_holds`, and the message being answered is
`pcode.running_turn`.

A message is in one of two states while it is here:

    waiting -> (gone)             taken for a turn of its own, joined the running
                                  one, dropped, or moved to another process
    waiting -> sent -> (gone)     a provider took it mid-step (`take_steering`);
                                  it stays on the panel until the step ends and it
                                  is shown (`steering_shown`), or the queue is dropped

A command waits, runs, and is finished; one dropped meanwhile still reaches the
command loop, which reports it to whoever sent it without running it.

Everything here has an `id`, rising in the order things were sent, so nothing is
ever looked up by its words: the same message sent twice is two messages.
"""

from __future__ import annotations

import itertools
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Protocol, runtime_checkable

from pcode.queue_holds import Hold, HoldKind, QueueHolds

# Commands that make a model request or change the toolset. Each holds the
# session busy from Enter until its handler starts, so a Ctrl+C in the same
# input batch cancels it instead of clearing the draft.
MODEL_COMMANDS = frozenset({"/compact", "/continue", "/retry"})

# Commands that only change the display. They run even before the runtime is
# ready and are never dropped by a Ctrl+C clearing the queue.
FRONTEND_COMMANDS = frozenset(
    {
        "/quit",
        "/exit",
        "/help",
        "/commands",
        "/theme",
        "/theme-preview",
        "/syntax",
        "/show-activity",
        "/show-tasks",
        "/autohide-tasks",
        "/show-thinking",
        "/show-edits",
        "/show-commands",
        "/group-tools",
        "/expand-command",
        "/redraw",
        "/config",
        "/sandbox",
        "/bind",
        "/unbind",
        # Only fills the draft; pasting while the agent starts must work too.
        "/paste-image",
    }
)

# The tag of the `/detach` a terminal queues to move its session into a host
# once idle: the move carries typed commands to the host, never that one.
HANDOFF_TAG = object()
# How a message someone wrote is sent, as opposed to pcode's own wake-ups.
TYPED_MODES = frozenset({"steering", "queue", "interrupt", "shell"})
# The mode `take_typed` gives a slash command among the messages it returns.
COMMAND_MODE = "command"


def mcp_enable(text: str) -> bool:
    """An /mcp command that may sign in, which prompts queued behind it wait for."""
    words = text.split()
    return words[:1] == ["/mcp"] and words[1:2] in (["enable"], ["enable-all"])


def model_command(text: str) -> bool:
    return text.split(maxsplit=1)[0] in MODEL_COMMANDS


def starts_work(text: str) -> bool:
    """Whether a slash command holds the session busy while it waits."""
    return model_command(text) or mcp_enable(text)


def tell_dropped(texts: list[str], *, warning, note) -> None:
    """Say which slash commands were dropped before they ran, each one once."""
    if any(mcp_enable(text) for text in texts):
        warning("Pending MCP enable command cancelled.")
    if any(model_command(text) for text in texts):
        warning("Pending model command cancelled.")
    if others := [text.split(maxsplit=1)[0] for text in texts if not starts_work(text)]:
        note("Not run: " + ", ".join(others))


class MessageOwner(Protocol):
    """Whoever waits on one queued message (a headless caller): told when its turn
    starts, or that it never will. Either is said exactly once. A steering message
    joining a running turn "starts" there: the rest of that turn is its turn."""

    def started(self) -> None: ...
    def dropped(self) -> None: ...


@runtime_checkable
class GuardedMessageOwner(MessageOwner, Protocol):
    """A host-local request: never replay it without its guard on a successor."""

    def can_start(self) -> bool: ...
    def finished(self, outcome: str) -> None: ...


@dataclass(eq=False)
class Message:
    """One message for the model."""

    text: str
    # How it was sent: "steering", "queue", "interrupt", "shell", "continue",
    # "wake" or "provider_wake".
    mode: str
    owner: MessageOwner | None = None
    source: str = ""
    # ISO 8601, UTC.
    sent_at: str = ""
    id: int = 0
    # A provider has it, and the conversation does not show it yet.
    sent: bool = False


@dataclass(eq=False)
class QueuedCommand:
    """One slash command, and the hold it has on messages until it is finished."""

    text: str
    # Whether the session was idle when it was sent.
    idle: bool
    # The popup stamp its terminal put on it.
    tag: object
    sent_at: str
    id: int
    hold: Hold
    dropped: bool = False

    @property
    def name(self) -> str:
        return self.text.split(maxsplit=1)[0]


@dataclass(eq=False)
class McpWork:
    """MCP servers being changed: when that was asked for, and its hold on messages."""

    id: int
    hold: Hold


class Steer(str):
    """A steering message's text, carrying when the user sent it and its origin.

    The journal's `steering` record is written when the message is delivered,
    after the tools ahead of it finish; `sent_at` lets it say how long that
    took. A `str` so `take_steering` hooks keep returning plain text.
    """

    sent_at: str
    source: str
    id: int

    def __new__(cls, text: str, sent_at: str, source: str = "", id: int = 0) -> Steer:
        steer = super().__new__(cls, text)
        steer.sent_at = sent_at
        steer.source = source
        steer.id = id
        return steer

    def __getnewargs__(self) -> tuple[str, str, str, int]:
        # A guard: `copy` and `pickle` rebuild through `__new__`, which needs
        # all fields. The view is handed plain text, so nothing copies one today.
        return str(self), self.sent_at, self.source, self.id


_last_sent = datetime.min.replace(tzinfo=timezone.utc)


def _now() -> str:
    """When something is sent: strictly later than the last one, so messages and
    commands sent in one input batch still sort in the order they were typed."""
    global _last_sent
    now = datetime.now(timezone.utc)
    _last_sent = now if now > _last_sent else _last_sent + timedelta(microseconds=1)
    return _last_sent.isoformat()


class MessageQueue:
    """The messages and slash commands a session has yet to get to.

    The live panel lists the messages from `activity.queued_prompts` and
    `queued_modes`, which only this writes.
    """

    def __init__(self, activity, holds: QueueHolds) -> None:
        self.activity = activity
        self._holds = holds
        self._ids = itertools.count(1)
        self._messages: list[Message] = []
        self._commands: list[QueuedCommand] = []
        # The command the command loop is running.
        self._running: QueuedCommand | None = None
        # The MCP work under way: one piece, or two as one follows on another.
        self._mcp: list[McpWork] = []
        # How many times the waiting commands were dropped.
        self.drops = 0

    # --- What waits ---

    @property
    def waiting(self) -> list[Message]:
        """The messages no model has yet, oldest first."""
        return [message for message in self._messages if not message.sent]

    @property
    def waiting_commands(self) -> list[QueuedCommand]:
        """The slash commands still to run, oldest first."""
        return [command for command in self._commands if not command.dropped]

    @property
    def busy(self) -> bool:
        """Whether what is here makes the session busy: any message, or a command
        that starts work, or MCP work under way."""
        return bool(self._messages or self._mcp) or any(
            starts_work(command.text) for command in self.waiting_commands
        )

    # --- Messages ---

    def put(
        self,
        text: str,
        mode: str,
        *,
        first: bool = False,
        owner: MessageOwner | None = None,
        source: str = "",
    ) -> None:
        """Queue `text`; `first` puts it ahead of everything already waiting."""
        self._add(Message(text, mode, owner, source, id=next(self._ids)), first=first)

    def put_back(self, message: Message, *, owner: MessageOwner | None = None) -> None:
        """A message taken for a turn goes first again, answering to `owner` now."""
        message.owner = owner
        self._add(message, first=True)

    def _add(self, message: Message, *, first: bool) -> None:
        # No later than those it goes ahead of: a move keeps the order sent in.
        waiting = self.waiting if first else []
        message.sent_at = waiting[0].sent_at if waiting else _now()
        self._messages.insert(0 if first else len(self._messages), message)
        self._show()
        self._holds.wake()

    async def message_ready(self) -> None:
        """Wait until a message waits and nothing holds it back."""
        await self._holds.until(lambda: not self._holds.held() and bool(self.waiting))

    def take(self) -> Message:
        """The next message, for a turn of its own. In one step with `message_ready`,
        so whatever stops the turn loop before this leaves the message waiting."""
        message = self.waiting[0]
        self._messages.remove(message)
        self._show()
        return message

    def take_back(self, text: str) -> Message | None:
        """Withdraw the newest waiting message that says `text`, telling its owner.
        None once a model has it, or if pcode rather than a person sent it."""
        for message in reversed(self.waiting):
            typed = message.mode in TYPED_MODES and not message.source
            if typed and message.text.strip() == text.strip():
                self._messages.remove(message)
                self._show()
                if message.owner is not None:
                    message.owner.dropped()
                return message
        return None

    def _show(self) -> None:
        # In place, then the count: a host sends its terminals all three at once.
        self.activity.queued_prompts[:] = [message.text for message in self._messages]
        self.activity.queued_modes[:] = [message.mode for message in self._messages]
        self.activity.queued = len(self._messages)

    # --- Steering: messages that join the running turn ---

    def steering(self) -> list[Message]:
        """The waiting steering messages the running turn may have.

        One sent after MCP work waits for that work, as a queued message does, so
        "/mcp enable x" then "use x" reaches the model with x's tools.
        """
        barrier = self._mcp_asked_at()
        return [
            message
            for message in self.waiting
            if message.mode == "steering" and (barrier is None or message.id < barrier)
        ]

    def take_steering(self, *, keep_visible: bool = False) -> list[Steer]:
        """Take what `steering` lists; the rest keep their places. Their owners are told
        they started, so a headless sender follows the turn it joined.

        With `keep_visible` they stay on the panel until `steering_shown` (so a
        provider that accepts steering mid-step can keep showing the pending
        bubble until the model reaches the step boundary).
        """
        taken = self.steering()
        for message in taken:
            message.sent = True
            if message.owner is not None:
                message.owner.started()
        if not keep_visible:
            self._messages = [message for message in self._messages if message not in taken]
        self._show()
        return [Steer(m.text, m.sent_at, m.source, m.id) for m in taken]

    def steering_shown(self, steer: Steer) -> None:
        """The conversation shows a message `take_steering` kept visible: off the panel."""
        self._messages = [m for m in self._messages if not (m.sent and m.id == steer.id)]
        self._show()

    def _mcp_asked_at(self) -> int | None:
        """When the earliest MCP work still waiting or running was asked for."""
        commands = self.waiting_commands
        if self._running is not None:
            commands.append(self._running)
        asked = [command.id for command in commands if mcp_enable(command.text)]
        return min([*asked, *(work.id for work in self._mcp)], default=None)

    def mcp_started(self) -> McpWork:
        """MCP work holds messages back, and steering sent after it was asked for."""
        command = self._running
        asked_for = command is not None and mcp_enable(command.text)
        since = command.id if asked_for else next(self._ids)
        work = McpWork(since, self._holds.take(HoldKind.MCP))
        self._mcp.append(work)
        return work

    def mcp_ended(self, work: McpWork) -> None:
        self._mcp.remove(work)
        work.hold.release()

    # --- Slash commands ---

    def put_command(self, text: str, *, idle: bool, tag: object = None) -> None:
        """Queue a slash command. Messages wait until it is finished."""
        hold = self._holds.take(HoldKind.COMMAND)
        self._commands.append(QueuedCommand(text, idle, tag, _now(), next(self._ids), hold))
        self._holds.wake()

    def _next_command(self) -> QueuedCommand | None:
        moving = self._holds.held(HoldKind.MOVE)  # It goes along, or runs once the session stays.
        display_only = self._holds.held(HoldKind.STARTUP, HoldKind.BRANCH)
        for command in self._commands:
            may_run = not moving and (not display_only or command.name in FRONTEND_COMMANDS)
            if command.dropped or may_run:
                return command
        return None

    async def next_command(self) -> QueuedCommand:
        """The next command to run (or, dropped, to report), once one may go.

        Until the agent is built, and while the conversation changes branch, only
        commands for the display go, ahead of the rest, which keep their order.
        """
        await self._holds.until(lambda: self._next_command() is not None)
        command = self._next_command()
        self._commands.remove(command)
        self._running = command
        return command

    def command_finished(self, command: QueuedCommand) -> None:
        command.hold.release()
        self._running = None

    # --- Letting go of what waits ---

    def drop_messages(self) -> int:
        """Drop every message, telling their owners. Returns how many no model had."""
        dropped = self.waiting
        self._messages = []
        self._show()
        for message in dropped:
            if message.owner is not None:
                message.owner.dropped()
        return len(dropped)

    def drop_commands(self) -> list[QueuedCommand]:
        """Drop the waiting commands, bar those for the display, and return them.

        Messages sent from now on do not wait for the one running either: it is
        being given up on, and may be stuck.
        """
        self.drops += 1
        dropped = [c for c in self.waiting_commands if c.name not in FRONTEND_COMMANDS]
        for command in dropped:
            command.dropped = True
            command.hold.release()
        if self._running is not None:
            self._running.hold.release()
        self._holds.wake()  # The loop reports the dropped ones.
        return dropped

    def take_typed(self) -> list[tuple[str, str]]:
        """The messages and slash commands the user left waiting, in the order they
        were sent, for the host this session moves into: `(text, mode)`, with
        `COMMAND_MODE` for a command. A `/continue` yet to start is the command
        again. Job wake-ups stay behind: the host makes its own. The panel is
        left alone: by then it shows the host's queue."""
        commands, self._commands = self._commands, []
        messages, self._messages = self.waiting, []
        for command in commands:
            command.hold.release()
        typed = [
            (command.sent_at, command.text, COMMAND_MODE)
            for command in commands
            if not command.dropped and command.tag is not HANDOFF_TAG
        ]
        for message in messages:
            if isinstance(message.owner, GuardedMessageOwner):
                message.owner.dropped()
            elif message.mode == "continue":
                typed.append((message.sent_at, "/continue", COMMAND_MODE))
            elif message.mode not in ("wake", "provider_wake"):
                typed.append((message.sent_at, message.text, message.mode))
        # Stable: commands and messages each keep their own order.
        typed.sort(key=lambda item: datetime.fromisoformat(item[0]))
        return [(text, mode) for _sent_at, text, mode in typed]
