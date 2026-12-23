"""What Enter, Ctrl+C and Ctrl+D do with the session shown.

`TypedInput` is held by the terminal (`PreviewApp`) as `typed`, and the editor's
callbacks are its methods. It decides what a line is (a reply to the open /btw
thread, a command, a `!command` or a prompt) and how a prompt is sent; who takes it,
and when, is `SessionConnection`'s to say, as the session may be changing process.
"""

from __future__ import annotations

from collections.abc import Callable
from typing import TYPE_CHECKING

from pcode.preferences import load_preferences
from pcode.session_connection import SessionConnection, State
from pcode.shell_mode import shell_command

if TYPE_CHECKING:
    from pcode.popups import Popups
    from pcode.side_threads import SideThreads
    from pcode.ui import Transcript


class TypedInput:
    """Sends what is typed. `prompt` gives the editor's session, which starts after this."""

    def __init__(
        self,
        transcript: Transcript,
        popups: Popups,
        connection: SessionConnection,
        side_threads: SideThreads,
        *,
        prompt: Callable[[], object],
        cancel: Callable[[], None],
    ) -> None:
        self.transcript = transcript
        self.popups = popups
        self.connection = connection
        self.side_threads = side_threads
        self._prompt = prompt
        self._cancel = cancel
        self.send_mode = load_preferences().get("send_mode", "steering")
        # Ctrl+S picks a mode for the next prompt only; the saved default stands.
        self.send_mode_once: str | None = None
        # The unanswered cancel the "has not stopped" warning was shown for.
        self._warned_cancel: float | None = None

    @property
    def next_send_mode(self) -> str:
        """The mode the next prompt sends with: a send-mode shortcut pick, else the default."""
        return self.send_mode_once or self.send_mode

    def cycle_send_mode(self) -> None:
        """Cycle the mode for the next send only; the saved default is untouched."""
        from pcode.preferences import SEND_MODES

        mode = SEND_MODES[(SEND_MODES.index(self.next_send_mode) + 1) % len(SEND_MODES)]
        self.send_mode_once = None if mode == self.send_mode else mode

    def submit(self, text: str) -> bool | None:
        """Enter. True keeps the draft: a /btw thread refused it."""
        text = text.strip()
        if text and (kept := self.side_threads.submit(text)) is not None:
            return kept
        self._send(text)
        return None

    def interrupt(self, text: str) -> None:
        """Ctrl+Enter interrupts the conversation's turn: never a thread's reply."""
        text = text.strip()
        if text:
            self.side_threads.close()
        self._send(text, mode="interrupt")

    def _send(self, text: str, *, mode: str | None = None) -> None:
        connection = self.connection
        ready = getattr(connection.controller, "ready", None)
        starting = connection.state is State.CONNECTING or (ready and not ready.is_set())
        if starting and text in {"/quit", "/exit"}:
            # Do not strand exit behind a command waiting for initialization.
            connection.controller.running = False
            self._prompt().app.exit()
        elif text.startswith("/"):
            connection.command(text, self.popups.stamp())
        elif shell_command(text) is not None:
            connection.submit(text, "shell")
        elif text:
            mode = mode or self.next_send_mode
            # One send consumes a Ctrl+S pick; the saved default returns.
            self.send_mode_once = None
            connection.submit(text, mode)

    def cancel(self) -> None:
        """Ctrl+C. Before the host answers, it drops what was typed ahead for it."""
        connection = self.connection
        if not connection.typed_ahead and connection.host_unresponsive():
            sent = connection.controller.cancel_sent
            if sent is not None and sent != self._warned_cancel:
                self._warned_cancel = sent
                self.transcript.warning(
                    f"The session host {connection.runtime.id} has not stopped. "
                    "Ctrl+D detaches this terminal and leaves it running."
                )
        self._cancel()

    def busy_exit(self) -> None:
        """Ctrl+D while busy: cancels, or leaves a host that ignored the last cancel."""
        if self.connection.typed_ahead or not self.connection.host_unresponsive():
            self.cancel()
            return
        self.connection.detach("")
        self._prompt().app.exit()
