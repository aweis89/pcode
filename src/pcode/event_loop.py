"""The session host's event loop: asyncio's, polling for I/O less often while busy.

asyncio polls its selector on every loop iteration, with a zero timeout while
callbacks are ready. Streaming a response hops between tasks several times per
chunk, so each chunk pays for several polls, and on macOS a `kevent` call can
cost ~12 us (more than the rest of a chunk's handling put together). While
callbacks keep the loop busy, this polls at most once per `BUSY_POLL_SECONDS`.
A blocking poll, or the first one after a quiet spell, always goes to the
kernel, so an idle loop wakes exactly as before; a busy one notices I/O at
most that much later.
"""

from __future__ import annotations

import asyncio
import selectors
import time

BUSY_POLL_SECONDS = 0.001


class BusyPollSelector(selectors.DefaultSelector):
    _last_poll = float("-inf")

    def select(self, timeout=None):
        if (
            timeout is not None
            and timeout <= 0
            and time.monotonic() - self._last_poll < BUSY_POLL_SECONDS
        ):
            return []
        ready = super().select(timeout)
        self._last_poll = time.monotonic()
        return ready


def new_event_loop() -> asyncio.AbstractEventLoop:
    return asyncio.SelectorEventLoop(BusyPollSelector())
