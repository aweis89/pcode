"""Deliver pending steering between model requests; never skip tools."""

import asyncio
from contextlib import aclosing

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import ModelRequest, UserPromptPart

# Names a tool because asking for visible text did not work: newer Claude models
# return a longer note on the way into a tool call as thinking, so two thirds of
# mid-turn messages got no visible reply (`dev/mid-turn-text-visibility.md`).
STEERING_REMINDER = (
    "[pcode] The user sent the message(s) above while you were working. If they asked "
    "a question, answer it with message_user as soon as you have the answer, then "
    "continue the task. You can follow instructions directly. If they asked for something "
    "quick, do it before you wait on a command or job again, and don't call a wait beside "
    "a tool whose result you need for it: results of one step arrive together."
)
# A side question has no `message_user`: its own answer is the message.
SIDE_STEERING_REMINDER = (
    "[pcode] The user sent the message(s) above while you were working. If one asks "
    "something, answer it in visible text now, before resuming the task: thinking "
    "is not shown to the user, and an answer deferred to the end tends to get lost."
)

# How often a wait on another session looks for steering; `shell` polls as often.
_POLL_SECONDS = 0.05


def run_request(ctx, request_context) -> ModelRequest:
    """The step's request as the run's history holds it, for parts that must persist.

    The request being sent can end in a message only it carries (a capability
    such as Harness's `WarnNearLimits` appends one), and a before-hook's request is not written
    back to history, so a part added to that message would be sent once and lost.
    The history's own request is in the request list too, so it is still sent.
    """
    last = ctx.messages[-1] if ctx.messages else None
    return last if isinstance(last, ModelRequest) else request_context.messages[-1]


class Steering(AbstractCapability):
    def __init__(
        self,
        take_messages,
        has_messages=lambda: False,
        prepare=None,
        reminder=None,
        commit_messages=None,
        held_results=None,
    ):
        self.take_messages = take_messages
        # A peek that consumes nothing, for waits that should hand back early.
        self.has_messages = has_messages
        # Turns a message's text into what the model is sent (the text and the
        # images it names); awaited, since that reads files.
        self.prepare = prepare
        # Sent after a delivery's messages, never on its own and never journaled.
        self.reminder = reminder
        # Optional deferred commit hook: when provided, `take_deferred` takes
        # messages without displaying/journaling them yet, returning a callback
        # that commits them once the model actually reaches the step boundary.
        self.commit_messages = commit_messages
        # The turn's `HeldResults`, told of each delivery; None never cuts a wait short.
        self.held_results = held_results
        # How many times messages were taken; see `steering_mark`.
        self.deliveries = 0

    async def take(self, *, remind: bool = True) -> list:
        """The pending messages, consumed, each as the model is to be sent it.

        `remind=False` leaves out pcode's reminder, for an `antigravity:` turn
        the message steers natively (the reminder describes pcode's own loop).
        """
        messages = self.take_messages()
        self.deliveries += bool(messages)
        if messages and self.held_results is not None:
            self.held_results.message_delivered()
        if self.prepare is not None:
            messages = [await self.prepare(message) for message in messages]
        if messages and self.reminder and remind:
            messages = [*messages, self.reminder]
        return messages

    async def take_deferred(self, *, remind: bool = False) -> tuple[list, object]:
        """Consume pending messages now, deferring display/journal commit when supported.

        Returns `(prepared_messages, commit)` where `commit()` is idempotent and
        commits the taken messages to the view and journal.
        """
        if self.commit_messages is None:
            return await self.take(remind=remind), _noop
        try:
            raw = self.take_messages(defer_commit=True)
        except TypeError:
            # Fallback for callers whose `take_messages` does not support defer_commit:
            # `take()` already committed/journaled eagerly, so return a no-op commit.
            return await self.take(remind=remind), _noop
        self.deliveries += bool(raw)
        committed = False

        def commit() -> None:
            nonlocal committed
            if committed or not raw:
                return
            committed = True
            self.commit_messages(raw)

        messages = [str(m) for m in raw]
        if self.prepare is not None:
            try:
                messages = [await self.prepare(message) for message in messages]
            except BaseException:
                commit()
                raise
        if messages and self.reminder and remind:
            messages = [*messages, self.reminder]
        return messages, commit

    async def before_model_request(self, ctx, request_context):
        # Append to the framework's request so tool results remain ahead of the
        # new user input and the input is included in persisted message history.
        for content in await self.take():
            run_request(ctx, request_context).parts.append(UserPromptPart(content))
        return request_context

    @property
    def has_wrap_run_event_stream(self) -> bool:
        # Pydantic AI streams every request of a run that has this hook.
        return self.held_results is not None

    async def wrap_run_event_stream(self, ctx, *, stream):
        if self.held_results is None:
            async for event in stream:
                yield event
            return
        # Closed here, not whenever it is collected, so no step's state outlives it.
        async with aclosing(self.held_results.watch(stream)) as watched:
            async for event in watched:
                yield event


def _noop() -> None:
    pass


def _steering(ctx):
    """This run's own, never a parent's or a concurrent side question's input."""
    capabilities = getattr(ctx, "capabilities", None) or {}
    return [c for c in capabilities.values() if isinstance(c, Steering)]


def steering_pending(ctx) -> bool:
    return any(capability.has_messages() for capability in _steering(ctx))


def holding_back_results(ctx) -> bool:
    """Whether the wait running as this call should end to let other results through."""
    return any(
        capability.held_results.wait_should_end(ctx.tool_call_id)
        for capability in _steering(ctx)
        if capability.held_results is not None
    )


class WaitEnded(Exception):
    """A tool's wait gave way to the user's message; the message says so to the model."""


def steering_mark(ctx) -> int:
    """Taken as a tool starts, so its waits notice a message already gone from pending.

    An `antigravity:` turn takes messages itself while a tool runs, which can
    fall between two looks at what is pending.
    """
    return sum(capability.deliveries for capability in _steering(ctx))


_messages_sent = 0


def message_sent() -> None:
    """The user sent this process's session a message meant for the turn under way."""
    global _messages_sent
    _messages_sent += 1


def messages_sent() -> int:
    """For a sub-agent's waits: it has no steering of its own to see a message in."""
    return _messages_sent


async def wait_unless_steered(
    ctx,
    work,
    *,
    since: int,
    may_end=lambda: True,
    for_other_results: bool = True,
    messaged=lambda: False,
):
    """Await `work`, or cancel it and raise `WaitEnded` once the user's message needs the model.

    Only for work that is safe to stop watching: a wait on something that carries
    on without us. `may_end` holds the check off until that is so. `since` is
    the tool's `steering_mark`. `for_other_results` also ends it soon after a message when
    it keeps other tools' results from the model. `messaged` is another way for a message to
    have arrived.
    """
    task = asyncio.ensure_future(work)
    try:
        while not task.done():
            if may_end():
                if steering_pending(ctx) or steering_mark(ctx) != since or messaged():
                    raise WaitEnded("The user sent a follow-up, so the wait ended.")
                if for_other_results and holding_back_results(ctx):
                    raise WaitEnded(
                        "The user sent a message recently and this wait was holding back your "
                        "other results, so it ended. Finish what the user asked first."
                    )
            await asyncio.wait({task}, timeout=_POLL_SECONDS)
        return task.result()
    finally:
        if not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)


async def take_user_steering(ctx) -> list:
    """Consume this run's steering as the user wrote it: one item per message, no reminder."""
    return [
        message for capability in _steering(ctx) for message in await capability.take(remind=False)
    ]


async def take_user_steering_deferred(ctx) -> tuple[list, object]:
    """Consume this run's steering as the user wrote it, deferring transcript commit."""
    messages = []
    commits = []
    for capability in _steering(ctx):
        taken, commit = await capability.take_deferred(remind=False)
        messages.extend(taken)
        if commit is not _noop:
            commits.append(commit)

    def commit_all() -> None:
        for commit in commits:
            commit()

    return messages, commit_all


async def take_steering(ctx) -> list:
    """Consume this run's steering now, for a hook with no model request to append to.

    One flat list of user content, as `RunContext.enqueue` takes it: a message
    that brought images is its text followed by them.
    """
    return [
        item
        for capability in _steering(ctx)
        for message in await capability.take()
        for item in ([message] if isinstance(message, str) else message)
    ]
