"""The terminal's popups: one at a time, and only the ones still wanted.

`Popups` decides where a popup opens (`pcode.popup_surface`: an overlay, a
native list, or the full screen) and holds the lock it opens under. The terminal
(`PreviewApp.popups`) and whatever shows a popup in it open one with `open`.

It also decides *whether* a popup opens. Every popup shown starts a new
generation, and a command is sent with `stamp()`, the generation it was typed in.
While that command runs (`command_started` to `command_finished`) a popup it asks
for opens only if none was shown since, so Ctrl+L pressed twice, or `/links` typed
behind a popup that was slow to appear, does not open another once that one closes.
A command's own popups never supersede it: `/todo` shows its list, then a task's
actions. A popup no command asked for (a sandbox confirmation), or one sent with
no stamp, always opens.
"""

from __future__ import annotations

import asyncio
import logging
import os
import subprocess
from collections.abc import Callable
from contextlib import AsyncExitStack, ExitStack, asynccontextmanager, nullcontext
from typing import TYPE_CHECKING

from pcode import theme
from pcode.preferences import overlay_popups
from pcode.startup_input import StartupInput
from pcode.ui import suspended_editor

if TYPE_CHECKING:
    from pcode.appearance import AppearanceWatch
    from pcode.ui import TerminalOutput, Transcript


class PopupSuperseded(Exception):
    """Another popup opened after this command was queued."""


class Popups:
    """Opens this terminal's popups. `output`, `prompt` (the editor's session) and
    `appearance` are asked for when needed: they exist only while the editor runs.
    """

    def __init__(
        self,
        transcript: Transcript,
        *,
        output: Callable[[], TerminalOutput | None],
        prompt: Callable[[], object],
        appearance: Callable[[], AppearanceWatch | None],
        follow_appearance: Callable[[str], None],
    ) -> None:
        self.transcript = transcript
        self._output = output
        self._prompt = prompt
        self._appearance = appearance
        self._follow_appearance = follow_appearance
        # Popups open one at a time, overlay or full screen.
        self._lock = asyncio.Lock()
        # How many were shown, and the running command's stamp, if it has one.
        self._generation = 0
        self._command: object = None
        # Overlays stop being tried once two running failed to open.
        self._overlay_failures = 0
        # A native pick list failed once: the terminal and pcode disagree on it.
        self._native_pick_off = False

    # --- Which command a popup is for ---

    def stamp(self) -> int:
        """What to send a command with now: it is superseded once another popup shows."""
        return self._generation

    def command_started(self, stamp: object) -> None:
        """A command sent with `stamp` runs; popups opened until it finishes are its own."""
        self._command = stamp

    def command_finished(self) -> None:
        self._command = None

    def running_command_sent_at(self, stamp: object) -> bool:
        """Whether a command is running, and it was sent with `stamp`."""
        return self._command is not None and self._command == stamp

    def _superseded(self) -> bool:
        return self._command is not None and self._command != self._generation

    def _claim(self) -> None:
        """Count a popup as shown, so requests queued before it are superseded."""
        # Include requests queued during preparation and terminal
        # handoff, not just those waiting when this command began.
        self._generation += 1
        if self._command is not None:
            self._command = self._generation

    # --- Opening one ---

    def overlays_available(self) -> bool:
        """Whether popups open in an overlay beside the conversation (unless `popup_view popup`).

        Only in a terminal that answered the overlay probe, on this machine
        (it finds pcode's socket by path), and until two in a row failed to open.
        """
        # Twice running: once may be a cold start (a fresh install compiling).
        if self._overlay_failures >= 2 or not theme.popup_supported():
            return False
        if not self.transcript.console.is_terminal:
            return False
        if os.environ.get("SSH_CONNECTION") or os.environ.get("SSH_TTY"):
            return False
        return overlay_popups()

    @asynccontextmanager
    async def open(
        self,
        *,
        layout: str = "wide",
        overlay: bool = True,
        title: str = "",
        pick: bool = False,
    ):
        """Give a modal a terminal of its own, superseding pending popups.

        Yields a `PopupSurface`: pass its `input` and `output` to the popup.
        That is an overlay when `overlays_available()` (`layout` is its shape,
        `sheet` for short lists and prompts, `wide` for browsers), else pcode's
        own terminal, given to the popup whole. `overlay=False` always takes the
        full screen: a secret is typed where nothing else can take keys.
        `title` heads an overlay's panel until a dialog sets its own.
        `pick` asks for a surface only used to `pick`: the terminal's native
        picker where it has one (it has no terminal), else as above.
        One popup at a time, wherever it opens. Raises `PopupSuperseded` for a
        command another popup was shown since.
        """
        from pcode import popup_surface

        if self._superseded():
            raise PopupSuperseded
        async with self._lock:
            # Shown meanwhile, another popup may have superseded this one.
            if self._superseded():
                raise PopupSuperseded
            native = (
                pick and overlay and theme.native_pick_supported() and not self._native_pick_off
            )
            if overlay and self.overlays_available():
                editor = self._prompt().app
                opening = (
                    popup_surface.pick_overlay(editor.output, editor.input, layout=layout)
                    if native
                    else popup_surface.overlay(
                        editor.output, editor.input, layout=layout, title=title
                    )
                )
                async with AsyncExitStack() as stack:
                    try:
                        surface = await stack.enter_async_context(opening)
                    except popup_surface.OverlayUnavailable:
                        self._overlay_failed()
                    else:
                        self._overlay_failures = 0
                        self._claim()
                        if native:
                            surface.full_screen = self._full_screen
                            surface.native_failed = self._native_pick_failed
                        yield surface
                        return
            async with self._full_screen() as surface:
                yield surface

    def _native_pick_failed(self, reason: str) -> None:
        """The terminal's native picker took the socket but showed no list (a version skew).

        That pick takes the full screen; later ones open in a terminal overlay.
        """
        logging.getLogger(__name__).warning("Native pick list failed: %s", reason)
        self._native_pick_off = True
        self._overlay_failed()
        self.transcript.warning(
            f"The terminal could not show a native list ({reason}); "
            "lists open in a terminal popup for the rest of this session."
        )

    def _overlay_failed(self) -> None:
        """An overlay did not open; this one takes the full screen, and after two all do."""
        self._overlay_failures += 1
        if not self.overlays_available():
            self.transcript.warning(
                "The terminal did not open the popup overlay; "
                "popups take the full screen for the rest of this session."
            )

    @asynccontextmanager
    async def _full_screen(self):
        """The popup takes pcode's terminal: the editor waits, the conversation is redrawn after."""
        from pcode import drawer
        from pcode.popup_surface import PopupSurface

        output, session = self._output(), self._prompt()
        await output.flush(drain=True)
        # The /btw drawer would cover the popup: out of the way until it is done.
        thread_view = getattr(session, "btw_view", None)
        hide = bool(getattr(thread_view, "drawer_open", False))
        try:
            async with output.lock:
                async with suspended_editor(session.app):
                    output.release_screen()
                    # A separate parser prevents the editor's escape-flush timer
                    # from stealing the modal's first Escape key.
                    stdin = getattr(session.app.input, "stdin", None)
                    # It also filters appearance replies, which arrive at any time.
                    modal_input = (
                        StartupInput(stdin, b"", self._follow_appearance)
                        if stdin is not None
                        else session.app.input
                    )
                    if hide:
                        session.app.output.write_raw(drawer.HIDE)
                    try:
                        self._claim()
                        yield PopupSurface(modal_input, session.app.output)
                    finally:
                        if modal_input is not session.app.input:
                            modal_input.close()
        finally:
            if hide:
                session.app.output.write_raw(drawer.SHOW)
                session.app.output.flush()
            # Reuse resize's transcript replay, even when resize replay is off.
            # Flush only after releasing the writer lock and restoring the
            # normal screen, including dismissal, cancellation, and failures.
            self.transcript.regenerate()
            await output.flush()

    # --- Another program in a popup's terminal ---

    def appearance_paused(self):
        """Hold back the terminal's appearance reports while another program has it."""
        appearance = self._appearance()
        return appearance.paused() if appearance else nullcontext()

    async def run_editor(self, command: list[str], stack: ExitStack) -> str | None:
        """Open a file in $EDITOR in the open popup's terminal; an error, or None.

        `stack` keeps appearance reports paused; close it after the popup.
        """
        from pcode.popup_surface import terminal_fds

        stack.enter_context(self.appearance_paused())
        try:
            await asyncio.to_thread(subprocess.run, command, check=False, **terminal_fds())
        except OSError as error:
            return f"Could not start {command[0]}: {error}"
        return None
