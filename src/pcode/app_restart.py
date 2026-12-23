"""SIGUSR2: leave the session running in a host on the pcode installed now, then exit.

For restarting the terminal app around pcode (dev/app-restart.md): once this
process has gone, `pcode -c <id>` attaches to that host. `AppRestart` is held by
the terminal (`PreviewApp`) as `app_restart`; the moves themselves are the
connection's (`pcode.session_connection`).
"""

from __future__ import annotations

import asyncio
import time
from collections.abc import Callable
from typing import TYPE_CHECKING

from pcode.controller import SessionController
from pcode.error_report import error_message
from pcode.session_connection import Exit

if TYPE_CHECKING:
    from pcode.session_connection import SessionConnection
    from pcode.session_hosts import SessionHosts

# How long the signal waits for a first prompt's turn to save the session
# (`_first_prompt_saved`); something else holding the queue, it gives up.
FIRST_SAVE_TIMEOUT = 10.0


class AppRestart:
    """Acts on the signal, once, as soon as there is an editor to exit."""

    def __init__(
        self,
        connection: SessionConnection,
        hosts: SessionHosts,
        *,
        prompt: Callable[[], object],
    ) -> None:
        self.connection = connection
        self.hosts = hosts
        self.transcript = connection.transcript
        self.activity = connection.activity
        self._prompt = prompt
        self._task: asyncio.Task | None = None

    def request(self) -> None:
        """The signal arrived."""
        if self.connection.exit is not None:
            return  # Asked already, or on the way out for another reason.
        self.connection.exit = Exit.APP_RESTART
        session = self._prompt()
        future = session.app.future if session is not None else None
        if future is not None and not future.done():
            self._schedule(session.app)
        # Else `editor_started` schedules it once the editor runs, or the editor
        # has exited already and its cleanup is under way: nothing to start then.

    def editor_started(self) -> None:
        """Act on a signal from before the editor ran (once: the editor's future
        exists a moment before this)."""
        if self.connection.exit is Exit.APP_RESTART and self._task is None:
            self._schedule(self._prompt().app)

    def _schedule(self, app) -> None:
        self._task = app.create_background_task(self.run())

    async def run(self) -> None:
        """Always ends by exiting, whatever the move did."""
        from pcode.host_protocol import code_fingerprint, list_hosts

        connection = self.connection
        try:
            # A host still starting has nothing to move or restart yet.
            await connection.started.wait()
            connection.call_off_switch()
            async with connection.lock:
                if not connection.hosted:
                    await self._first_prompt_saved()
                    controller = connection.controller
                    saved = getattr(controller.runtime, "session", None)
                    if controller.model and saved is not None:
                        # A session not saved yet has nothing to carry on.
                        await connection.move_under_lock(resume_on_failure=False)
                    elif self.activity.queued_prompts:
                        self.transcript.warning(
                            "Not sent, as the session had not started saving yet: "
                            + " · ".join(self.activity.queued_prompts)
                        )
                elif not connection.runtime.lost:
                    code = await asyncio.to_thread(code_fingerprint)
                    entries = await asyncio.to_thread(list_hosts)
                    entry = next((e for e in entries if e.id == connection.runtime.id), None)
                    if entry is not None and entry.stale(code):
                        await self.hosts.replace_host()
        except Exception as error:
            self.transcript.error(error_message(error, unexpected="Moving for the restart failed"))
        finally:
            self._exit()

    async def _first_prompt_saved(self, timeout: float = FIRST_SAVE_TIMEOUT) -> None:
        """Give a first prompt sent just before the signal the moment it takes to
        start its turn, which saves the session, so it moves too."""
        controller = self.connection.controller
        runtime = controller.runtime
        if not controller.model or getattr(runtime, "session_factory", None) is None:
            return  # Never saved: nothing would move however long this waited.
        deadline = time.monotonic() + timeout
        while (
            getattr(runtime, "session", None) is None
            and (self.activity.queued_prompts or controller.turn_running())
            and time.monotonic() < deadline
        ):
            await asyncio.sleep(0.05)

    def _exit(self) -> None:
        """Exit, leaving any host running, past any popup or nested prompt that is open."""
        connection = self.connection
        controller = connection.controller
        if connection.hosted:
            if connection.exit is Exit.APP_RESTART:
                connection.exit = Exit.DETACH  # Not `stop_host_on_exit`'s stop.
        elif isinstance(controller, SessionController):
            # A move that failed holds the queue: it must not start a turn on the way out.
            controller.handoff_idle.clear()
        controller.running = False
        session = self._prompt()
        future = session.app.future if session is not None else None
        if future is None or future.done():
            return
        # The exit cancels the editor's background tasks (popups and nested
        # prompts run in them) only after waiting for any terminal handoff to
        # end, and an open full-screen popup holds one until it closes: stop
        # them first. Exiting would cancel every one of them anyway.
        current = asyncio.current_task()
        for task in list(getattr(session.app, "_background_tasks", ())):
            if task is not current and not task.done():
                task.cancel()
        session.app.exit()
