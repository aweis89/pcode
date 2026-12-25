"""Notice when a running turn has shown nothing new for a while.

A spinner turns whether or not anything arrives, so lists of sessions could not
tell a turn that streams from one that has been silent for minutes. The host
publishes `HostEntry.quiet_since` when a turn falls silent and clears it on the
next update: two writes per silence, never one per token.

Quiet is not stuck: it only says that nothing arrived.
"""

import asyncio
import time
from collections.abc import Callable

from pcode.tool_display import is_tool_phase

# How long each kind of work may stay silent before that is worth saying. Prose
# streams steadily, but a long tool call can be written out after it unseen; a
# model may think for a while; a build may print nothing for minutes.
RESPONDING_SECONDS = 60.0
MODEL_SECONDS = 90.0
TOOL_SECONDS = 120.0

# Phases that already say what is being waited for, where silence is expected.
_WAITS = ("Waiting for", "Waiting on", "Delegating", "Retrying")


def quiet_after(status: str) -> float | None:
    """Seconds of silence `status` allows, or None when silence says nothing."""
    phase = status.split(" · ", 1)[0].rstrip("…")
    # The one "Waiting for" that names no other work: the turn is on the model.
    if phase == "Waiting for model":
        return MODEL_SECONDS
    if phase.startswith(_WAITS):
        return None
    if phase == "Responding":
        return RESPONDING_SECONDS
    return TOOL_SECONDS if is_tool_phase(phase) else MODEL_SECONDS


class QuietWatch:
    """One deadline for the turn, checked against the latest update when it fires.

    `limit` returns the silence allowed right now (see `quiet_after`), and
    `publish` gets the wall-clock time of the last update when the turn falls
    quiet, then 0 when it no longer is.
    """

    def __init__(
        self,
        limit: Callable[[], float | None],
        publish: Callable[[float], None],
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._limit = limit
        self._publish = publish
        self._clock = clock
        self._running = False
        self._quiet = False
        self._last = 0.0
        self._timer: asyncio.TimerHandle | None = None

    def begin(self) -> None:
        self._running = True
        self.restart()

    def end(self) -> None:
        self._running = False
        self._disarm()
        self._clear()

    def updated(self) -> None:
        """Something new arrived. Called per streamed token, so it only notes the time."""
        self._last = self._clock()
        if self._quiet:
            self.restart()

    def restart(self) -> None:
        """The turn moved on to other work, which has its own limit."""
        if not self._running:
            return
        self._last = self._clock()
        self._clear()
        self._disarm()
        if (limit := self._limit()) is not None:
            self._arm(limit)

    def _arm(self, seconds: float) -> None:
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return  # Driven without a loop, in tests: nothing to time.
        self._timer = loop.call_later(seconds, self._check)

    def _disarm(self) -> None:
        if self._timer is not None:
            self._timer.cancel()
            self._timer = None

    def _clear(self) -> None:
        if self._quiet:
            self._quiet = False
            self._publish(0.0)

    def _check(self) -> None:
        self._timer = None
        limit = self._limit()
        if not self._running or limit is None:
            return
        silent = self._clock() - self._last
        if silent < limit:
            self._arm(limit - silent)
            return
        self._quiet = True
        self._publish(time.time() - silent)
