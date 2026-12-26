"""The editor's terminal output: safe erases, a hidden cursor, and whole frames."""

from collections.abc import Callable
from contextlib import contextmanager

from prompt_toolkit.output import Output

from pcode.keyboard_protocol import keyboard_output
from pcode.terminal_notify import TERMINAL_LOCK


@Output.register
class CursorSafeOutput:
    """Keep renderer erases out of history and hide the cursor during handoffs."""

    def __init__(self, output: Output):
        self.output = keyboard_output(output)
        self._hidden = 0
        self._visible = True
        # Shared with the conveyor's thread (`pcode.conveyor`), which writes
        # between frames: held, a frame's flushes wait to go out as one write.
        self.write_lock = TERMINAL_LOCK
        self._holding = False
        # Called before anything else takes the terminal.
        self.before_handoff: Callable[[], None] | None = None

    def __getattr__(self, name):
        return getattr(self.output, name)

    def flush(self) -> None:
        if not self._holding:
            with self.write_lock:
                self.output.flush()

    def hold(self) -> None:
        self._holding = True

    def release(self) -> None:
        self._holding = False

    def erase_down(self) -> None:
        # Avoid ED at column zero: terminals such as tmux preserve a full-screen
        # erase in scrollback, including the supposedly transient editor frame.
        # prompt_toolkit calls this at column zero. Split the erase into ED from
        # column one plus EL from column zero, keeping the final cursor unchanged.
        if self.output.get_size().columns < 2:
            self.output.erase_down()
            return
        self.output.cursor_forward(1)
        self.output.erase_down()
        self.output.cursor_backward(1)
        self.output.erase_end_of_line()

    def show_cursor(self) -> None:
        self._visible = True
        if not self._hidden:
            self.output.show_cursor()

    def hide_cursor(self) -> None:
        self._visible = False
        self.output.hide_cursor()

    @contextmanager
    def hidden_cursor(self):
        self._hidden += 1
        # Not flushed: the hide goes out inside the handoff's synchronized
        # frame (its erase flushes). Flushed on its own, it reached the
        # terminal ahead of the frame, possibly a cursor report round trip
        # early, and iTerm2 blinked the cursor out on every row written.
        self.output.hide_cursor()
        try:
            yield
        finally:
            self._hidden -= 1
            if not self._hidden:
                if self._visible:
                    self.output.show_cursor()
                self.flush()
