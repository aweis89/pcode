"""Slow slash commands, run off the event loop under a system row (`/usage`, `/worktree`).

`CommandJobs` is a collaborator of `SessionController`, which holds one as
`controller.command_jobs`. A command only records its job with `defer`; the
controller's command loop runs it with `perform` once the handler returns.
"""

from __future__ import annotations

import asyncio
from collections.abc import Callable
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pcode.controller import SessionController


class CommandJobs:
    """Runs the slow part of a command in a thread, showing that it is working."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # The job a command asked for: its label, its detail, and the work.
        self.requested: tuple[str, str, Callable[[], list[str]]] | None = None
        # Whether one holds the session busy: until it ends, or Ctrl+C.
        self.running = False

    @property
    def view(self):
        return self.controller.view

    @property
    def activity(self):
        return self.controller.activity

    def defer(self, label: str, detail: str, job: Callable[[], list[str]]) -> None:
        """Run a slow command's work under a system badge, or inline without a terminal.

        Handlers run on the terminal's event loop, so a job that takes seconds
        would freeze the screen with nothing to show for it. With a live
        terminal the work is picked up by the command loop, which paints a
        `◈ label ▸ detail` row (distinct from a model turn) and runs the job
        in a thread. The job returns lines for the transcript; a ValueError
        becomes the usual command error. A job started mid-turn leaves the
        turn's live row alone and says what it is doing in a notice instead.
        """
        if not self.controller.interactive:
            self._report(job())
            return
        self.requested = (label, detail, job)

    def _report(self, lines: list[str]) -> None:
        """Show a job's lines as one note, so its own indentation sets the hierarchy."""
        if lines:
            self.view.note("\n".join(lines))

    def stop_waiting(self) -> None:
        """Ctrl+C: its thread cannot be stopped, but the session goes on without it,
        and the live row is whatever starts next's. What it reports still shows."""
        if self.running:
            self.running = False
            self.activity.finish_prompt("cancelled")

    async def perform(self) -> None:
        assert self.requested is not None
        label, detail, job = self.requested
        self.requested = None
        if self.activity.prompt_state == "running":
            await self._perform_alongside(label, detail, job)
            return
        self.running = True
        self.controller.refresh_busy()
        self.activity.start_prompt(label, kind="system", detail=detail)
        self.view.redraw()
        state = "failed"
        try:
            lines = await asyncio.to_thread(job)
            state = "done"
        except ValueError as error:
            self.view.error(str(error))
        else:
            self._report(lines)
        finally:
            if self.running:
                self.activity.finish_prompt(state)
                self.running = False
            self.controller.refresh_busy()
            self.view.redraw()

    async def _perform_alongside(
        self, label: str, detail: str, job: Callable[[], list[str]]
    ) -> None:
        """Run a job beside a live turn without taking over or ending its row."""
        self.activity.flash(f"{label} \u25b8 {detail}\u2026" if detail else f"{label}\u2026")
        try:
            lines = await asyncio.to_thread(job)
        except ValueError as error:
            self.view.error(str(error))
        else:
            self._report(lines)
        finally:
            self.activity.notice = ""
            self.view.redraw()
