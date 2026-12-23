"""What the terminal emulator shows around the editor, kept in step with the session.

The tab's progress bar and title, the pane's session marker (Pcode.app), the watch
on the terminal's light or dark background, and smooth spinners. `TerminalChrome`
is held by the terminal (`PreviewApp`) as `chrome`: `open` once the editor exists,
`run` as it starts, `close` on the way out. Before that, after it, and with an
output that has no file, everything here is quiet and safe to call.
"""

from __future__ import annotations

import os
from typing import TYPE_CHECKING

from pcode.appearance import AppearanceWatch
from pcode.kitty_spinner import KittySpinners
from pcode.preferences import SETTINGS, load_preferences
from pcode.terminal_notify import Reconcilable, Reconciler, TabProgress, TabTitle
from pcode.theme import kitty_graphics_supported

if TYPE_CHECKING:
    from pcode.session_connection import SessionConnection
    from pcode.ui import Activity, Transcript


class TerminalChrome:
    def __init__(
        self, transcript: Transcript, activity: Activity, connection: SessionConnection
    ) -> None:
        self.transcript = transcript
        self.activity = activity
        self.connection = connection
        # What stands in while there is no terminal: both say nothing.
        self._quiet = TabProgress(activity, None, "off"), Reconciler(())
        # The tab's progress bar, and the title and pane's session, which are
        # brought in line every few seconds.
        self.progress, self.reconciler = self._quiet
        self.appearance: AppearanceWatch | None = None
        self._spinners: KittySpinners | None = None

    def load_spinners(self) -> KittySpinners:
        """The editor's spinners, which it is built with and `close` takes back."""
        self._spinners = KittySpinners.from_preferences(
            load_preferences(),
            supported=self.transcript.console.is_terminal and kitty_graphics_supported(),
        )
        return self._spinners

    def open(self, app) -> None:
        """Take on the terminal the editor's `app` writes to, if it is one."""
        try:
            terminal = app.output.fileno()
        except NotImplementedError, OSError, ValueError:
            return
        mode = load_preferences().get("terminal_progress", "auto")
        self.progress = TabProgress(self.activity, terminal, mode)
        # Any key here means the failed turn's red bar has been seen.
        app.key_processor.before_key_press += self.progress.key_pressed
        self.reconciler = Reconciler(self._reconciled(terminal))
        self.appearance = AppearanceWatch(terminal, active=lambda: self.transcript.theme == "auto")

    def _reconciled(self, terminal: int) -> list[Reconcilable]:
        from pcode import drawer, theme

        items: list[Reconcilable] = []
        title = TabTitle(
            # Whichever controller is on screen: /attach replaces it.
            lambda: self.connection.controller.session_title(),
            terminal,
            load_preferences().get("terminal_title", SETTINGS["terminal_title"].default),
        )
        if title.enabled:
            items.append(title)
        # Over ssh the session is the remote machine's: a restored local pane can't reopen it.
        if theme.drawer_supported() and not os.environ.get("SSH_CONNECTION"):
            items.append(drawer.PaneSession(self.connection.active_session_id, terminal))
            items.append(drawer.PaneHost(self.connection.active_host_id, terminal))
        return items

    def run(self, app) -> None:
        """Start following the session, in the editor's background tasks."""
        if self.appearance is None:  # No terminal to show it on.
            return
        app.create_background_task(self.progress.run())
        app.create_background_task(self.reconciler.run())
        app.create_background_task(self.appearance.run())

    def close(self, app) -> None:
        """Take all of it down: a dead pcode must not look busy, or hold the title."""
        self.progress.close()
        self.reconciler.close()
        self.progress, self.reconciler = self._quiet
        if self.appearance is not None:
            self.appearance.close()
            self.appearance = None
        if self._spinners is not None:
            self._spinners.close(app.output.write_raw, app.output.flush)
            self._spinners = None
