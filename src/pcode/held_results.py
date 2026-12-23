"""Just after a mid-turn message, stop a long wait from holding other results back.

A model sees none of a step's results until every call in it has returned:
Pydantic AI builds the next request only then, and the model APIs want a result
for every call. So "load the tools you asked for" beside a four-minute
`wait_for_job` takes four minutes, even though the tools loaded at once.

Usually that is what the model wants: an edit beside a test run needs only the
test's result, and another request would just wait again. After the user has
said something mid-turn, a request is cheap next to leaving them waiting. So for
the next few steps, waits that are all a step has left hand back a handle, as
they do when a message arrives. A wait on its own holds nothing back and is left
alone.
"""

from dataclasses import dataclass, field
from time import monotonic

from pydantic_ai.messages import FunctionToolCallEvent, FunctionToolResultEvent

# Enough to load a tool, look something up and act on it.
STEPS_AFTER_MESSAGE = 3
# Long enough for a command that was about to finish anyway.
GRACE_SECONDS = 5.0
# Calls whose result tells the model nothing it is waiting to read.
_NOTHING_TO_READ = frozenset(
    {"message_user", "write_plan", "add_task", "update_task_statuses", "remove_task"}
)


@dataclass
class HeldResults:
    """Which calls of the running step are out, and whether its waits should end.

    One per turn, not per run: a request retried from a checkpoint starts a new
    run that already carries the message.
    """

    steps_left: int = 0
    # This step's calls without a result yet, and those of them that are waits.
    _open: set[str] = field(default_factory=set)
    _waiting: set[str] = field(default_factory=set)
    _has_result: bool = False
    _held_since: float | None = None
    _release: bool = False

    def message_delivered(self) -> None:
        self.steps_left = STEPS_AFTER_MESSAGE

    def reset(self) -> None:
        self.steps_left = 0
        self._clear_step()

    def _clear_step(self) -> None:
        self._open.clear()
        self._waiting.clear()
        self._has_result = False
        self._held_since = None
        self._release = False

    async def watch(self, stream):
        """Pass one node's events through, following the calls of its step.

        Result events rather than tool hooks: a call refused for bad arguments
        never reaches the hooks, and a detached delegation is still inside them
        after its receipt went out. Every call is announced before any runs.

        So a file edit called after a wait counts as open though it has not
        started (edits run alone, in order), and the wait is left to finish:
        ending it would start the edit under a command that may read the file.
        """
        counted = False
        try:
            async for event in stream:
                if isinstance(event, FunctionToolCallEvent):
                    if not counted:
                        counted = True
                        self._clear_step()
                    self._open.add(event.part.tool_call_id)
                elif isinstance(event, FunctionToolResultEvent):
                    self._open.discard(event.part.tool_call_id)
                    if event.part.tool_name not in _NOTHING_TO_READ:
                        self._has_result = True
                yield event
        finally:
            if counted:
                self._clear_step()
                self.steps_left = max(0, self.steps_left - 1)

    def wait_should_end(self, call_id: str | None) -> bool:
        """Polled by a wait: whether to hand back a handle now.

        Once true it holds for the whole step, so several waits end together.
        """
        if not self.steps_left or call_id is None:
            return False
        self._waiting.add(call_id)
        if self._release:
            return True
        if not self._has_result or not self._open <= self._waiting:
            return False
        if self._held_since is None:
            self._held_since = monotonic()
        self._release = monotonic() - self._held_since >= GRACE_SECONDS
        return self._release
