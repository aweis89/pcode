"""Smooth scrolling in kitty: pcode slides new rows in itself, a few pixels at a time.

kitty's smooth scrolling protocol (OSC 2254) scrolls a rectangle of the screen
by pixels, but only when told to, so unlike Glide (`pcode.smooth_scroll`) the
animation has to run here. `Conveyor` does that on its own thread: the event
loop stops for tens of milliseconds to render Markdown, which would freeze the
motion each time.

The transcript rows above the editor are one region that starts at the top of
the screen, so rows leaving it go to scrollback as usual, and the editor below
is never erased or repainted for them. Everything the thread writes is one
synchronized frame that puts the cursor back, and `CursorSafeOutput` makes each
of prompt_toolkit's repaints one write under the same lock, so neither can land
inside the other.
"""

import fcntl
import math
import os
import re
import select
import struct
import sys
import termios
import threading
from collections import deque
from collections.abc import Callable
from time import monotonic, sleep

from prompt_toolkit.application import Application

from pcode import smooth_scroll
from pcode.pacing import QueuedRow

# Asks whether regions can be scrolled to absolute positions, which is all
# pcode uses. A terminal without the protocol answers nothing.
QUERY = b"\x1b]2254;a=q:e=s:P=0\x1b\\"
REPLY = re.compile(rb"\x1b\]2254;([^\x07\x1b]{0,64})(?:\x07|\x1b\\)")

STEPS_PER_SECOND = 120
# Rows that may wait to slide in. Past it the oldest land at once: a screenful
# of diff is not read as it arrives, and the answer after it should not wait.
MAX_BACKLOG = 60
# Too few transcript rows to be worth animating.
MIN_HEIGHT = 3
# Restarted this soon after a stop (the editor grew a row), the rows keep the
# speed they had instead of starting from rest.
RESUME_SECONDS = 0.25
# How long another Python thread may keep this one waiting. The default 5 ms is
# most of a frame, and shows as wobble while the event loop renders.
SWITCH_SECONDS = 0.0005

_REGION = 1
_BEGIN = "\x1b[?2026h\x1b7\x1b[?7l"
_END = "\x1b8\x1b[?2026l"


def supports(reply: bytes) -> bool:
    """Whether a `REPLY` says the terminal scrolls regions to absolute positions."""
    match = REPLY.search(reply)
    return match is not None and {b"e=s", b"P=0"} <= set(match[1].split(b":"))


def maybe_kitty(env=None) -> bool:
    """Whether to ask: only kitty, and not through a multiplexer, which would not relay it."""
    env = os.environ if env is None else env
    return env.get("TERM") == "xterm-kitty" and not (env.get("TMUX") or env.get("STY"))


def window_size(fd: int) -> tuple[int, int, int, int]:
    """The terminal's rows, columns, width and height in pixels; zeros if unknown."""
    try:
        return struct.unpack("HHHH", fcntl.ioctl(fd, termios.TIOCGWINSZ, b"\0" * 8))
    except OSError:
        return 0, 0, 0, 0


def cell_height(fd: int, rows: int) -> int | None:
    """The height of a cell in pixels, or None if the terminal does not say."""
    lines, _, _, height = window_size(fd)
    # A region is ignored unless it starts on an exact row, so a height that
    # is not whole cells (or is from before a resize) is no use.
    if lines != rows or not height or height % rows:
        return None
    return height // rows


class Belt:
    """How far rows still have to slide, and how fast: the motion Glide uses.

    The speed follows the backlog, easing between speeds and braking into
    place, so text that arrives in bursts still moves evenly.
    """

    RAMP, BRAKE, CRUISE = 0.14, 0.035, 0.35
    BRAKE_GAIN, SUBSTEP = 7.0, 0.01

    def __init__(self) -> None:
        self.rows = self.speed = self.rate = self.cruise = 0.0

    def add(self, count: int) -> None:
        self.rows = min(self.rows + count, float(MAX_BACKLOG))
        self.rate = smooth_scroll.batch_rate(self.rows)
        self.cruise = self.cruise or self.rate

    def step(self, dt: float) -> None:
        while dt > 0 and self.rows > 0:
            h = min(dt, self.SUBSTEP)
            dt -= h
            self.cruise += (self.rate - self.cruise) * (1 - math.exp(-h / self.CRUISE))
            wanted = min(self.cruise, self.BRAKE_GAIN * self.rows)
            before = self.speed
            tau = self.RAMP if wanted >= before else self.BRAKE
            self.speed = before + (wanted - before) * (1 - math.exp(-h / tau))
            self.rows -= 0.5 * (before + self.speed) * h
            if self.rows <= 0.001:
                self.__init__()


class Conveyor:
    """Slides rows into the top `height` rows of the screen from its own thread.

    ``write`` sends text to the terminal at once. ``lock`` is held for every
    write and state change here, and by whoever else writes to the terminal.
    ``size`` is the terminal's, in any form: kitty drops its regions when that
    changes, and the rows then have to be drawn some other way.
    """

    def __init__(self, write, lock, size=lambda: None) -> None:
        self._write = write
        self._lock = lock
        self._size = size
        self._made_at: object = None
        self._lost = False
        self._belt = Belt()
        self._thread: threading.Thread | None = None
        self._at = 0.0
        # The region's rows and cell height in pixels, while there is one.
        self._height = self._cell = 0
        # Rows not on screen yet, how many have been given and drawn since the
        # region was made, and its position in pixels.
        self._waiting: deque[str] = deque()
        self._given = self._shown = self._position = 0
        # Rows drawn since `take_drawn` was last asked.
        self._drawn = 0
        # The speed and cruising speed at the last stop, and when that was.
        self._stopped = (0.0, 0.0, -RESUME_SECONDS)

    @property
    def height(self) -> int:
        """The transcript rows being animated, or 0 when nothing is moving."""
        return self._height

    @property
    def lost(self) -> bool:
        """Whether the terminal was resized under the rows still moving."""
        with self._lock:
            if self._height and not self._lost:
                self._lost = self._size() != self._made_at
            return self._lost

    def add(self, rows: list[str], height: int, cell: int) -> None:
        """Slide ``rows`` in under those still moving, in a region of ``height`` rows.

        `halt` first if the region is to change, or what it holds is lost.
        """
        with self._lock:
            assert self._height in (0, height)
            if not self._height:
                self._height, self._cell = height, cell
                self._made_at = self._size()
                self._at = monotonic()
                speed, cruise, at = self._stopped
                if self._at - at < RESUME_SECONDS:
                    self._belt.speed, self._belt.cruise = speed, cruise
                self._write(f"\x1b]2254;a=d:i={_REGION}:y=1:h={height}\x1b\\")
            self._waiting.extend(rows)
            self._given += len(rows)
            self._belt.add(len(rows))
            if self._thread is None:
                self._thread = threading.Thread(target=self._run, name="conveyor", daemon=True)
                self._thread.start()

    def take_drawn(self) -> int:
        """How many rows reached the screen since this was last called."""
        with self._lock:
            drawn, self._drawn = self._drawn, 0
        return drawn

    def halt(self) -> None:
        """Land the row that is part way in and stop, leaving the rest undrawn.

        The screen is then an ordinary one again, with the cursor where it
        was. `take_drawn` tells which rows made it.
        """
        with self._lock:
            self._stop()

    def step(self, now: float) -> bool:
        """Move to where the rows should be at ``now``; False once they are in place."""
        with self._lock:
            if not self._height:
                return False
            if self.lost:
                return True  # Draw nothing more, and wait to be halted.
            self._belt.step(now - self._at)
            self._at = now
            self._move(round((self._given - self._belt.rows) * self._cell))
            if self._belt.rows:
                return True
            self._stop()
            return False

    def _stop(self) -> None:
        """`halt`, with the lock held."""
        if not self._height:
            return
        try:
            if not self.lost:
                self._move(-(-self._position // self._cell) * self._cell)
            self._write(f"\x1b]2254;a=r:i={_REGION}\x1b\\")
        finally:
            self._height = self._cell = 0
            self._lost = False
            self._given = self._shown = self._position = 0
            self._waiting.clear()
            self._stopped = (self._belt.speed, self._belt.cruise, monotonic())
            self._belt = Belt()

    def _move(self, position: int) -> None:
        """Scroll the region to ``position`` pixels, drawing the rows that move in."""
        if position <= self._position:
            return
        out, shown = [], -(-position // self._cell)
        while True:
            # A scroll longer than the region would pass rows by undrawn.
            upto = min(shown, self._shown + self._height)
            at = position if upto == shown else upto * self._cell
            out.append(f"\x1b]2254;a=s:i={_REGION}:P={at}\x1b\\")
            for row in range(self._height - (upto - self._shown) + 1, self._height + 1):
                out.append(f"\x1b[{row};1H\x1b[0m\x1b[2K{self._waiting.popleft()}")
            self._drawn += upto - self._shown
            self._shown = upto
            if upto == shown:
                break
        self._position = position
        self._write(_BEGIN + "".join(out) + _END)

    def _run(self) -> None:
        with self._lock:
            interval = sys.getswitchinterval()
            sys.setswitchinterval(min(interval, SWITCH_SECONDS))
        due = monotonic()
        while True:
            due = max(due + 1 / STEPS_PER_SECOND, monotonic())
            sleep(max(0.0, due - monotonic()))
            with self._lock:
                try:
                    moving = self.step(monotonic())
                except OSError, ValueError:
                    # The terminal is gone; the editor finds out for itself.
                    moving = False
                if not moving:
                    # With the lock held, so the next thread starts from the
                    # interval this one found, not the one it set.
                    sys.setswitchinterval(interval)
                    self._thread = None
                    return


def write_all(fd: int, text: str) -> None:
    """Write all of ``text`` to ``fd``, waiting while a non-blocking terminal is full."""
    data = memoryview(text.encode("utf-8", "replace"))
    while data:
        try:
            data = data[os.write(fd, data) :]
        except BlockingIOError:
            select.select([], [fd], [], 1.0)


class ConveyorOutput:
    """`TerminalOutput`'s side of the conveyor, inert unless ``conveying``.

    Rows stay queued in ``rows`` until they are drawn, so whatever interrupts
    the motion (a popup, a resize, the editor growing) finds the rest there and
    writes them the ordinary way.
    """

    app: Application
    rows: list[QueuedRow]
    resize_replay: Callable[[], list] | None

    def _init_conveyor(self) -> None:
        self.conveying = False
        self._conveyor: Conveyor | None = None
        # How many of ``rows``, from the front, the conveyor has.
        self._riding = 0

    def _start_conveyor(self) -> None:
        """Set up once the app runs: its output is what the conveyor writes to."""
        output = self.app.output
        fd = output.fileno()
        self._conveyor = Conveyor(
            lambda text: write_all(fd, text), output.write_lock, lambda: window_size(fd)
        )
        output.before_handoff = self._halt_conveyor
        renderer = self.app.renderer
        render = renderer.render

        def released_render(*args, **kwargs) -> None:
            # `after_render` never comes for a render that failed.
            try:
                render(*args, **kwargs)
            except BaseException:
                output.release()
                raise

        renderer.render = released_render

    def _halt_conveyor(self) -> None:
        """Stop the motion so something else can use the screen."""
        if self._conveyor is not None:
            self._conveyor.halt()
            self._drop_drawn()
            self._riding = 0

    def _drop_drawn(self) -> None:
        if drawn := self._conveyor.take_drawn():
            self._riding -= drawn
            self._written(drawn)

    def _convey(self) -> bool:
        """Hand queued rows to the conveyor; False if they must be written as usual.

        It needs the editor at the bottom of the screen. Before the screen has
        filled, rows land in the space above it without scrolling anything.
        """
        if self._conveyor is None:
            return False
        self._drop_drawn()
        if self._conveyor.lost:
            # Rows drawn as it changed may have landed on others: a new cell
            # size need not change the rows and columns a resize replay is for.
            self._halt_conveyor()
            if self.resize_replay is not None:
                self.regenerate(self.resize_replay, same_content=True)
            return False
        if not self.rows:
            return True
        room = self._conveyor_room()
        if room is None:
            self._halt_conveyor()
            return False
        if self._conveyor.height not in (0, room[0]):
            self._halt_conveyor()
        fresh = []
        for row in self.rows[self._riding :]:
            if not row.text.endswith("\n"):
                break  # Still open: the next write finishes it.
            fresh.append(row.text[:-1])
        if fresh:
            self._riding += len(fresh)
            self._conveyor.add(fresh, *room)
        return self._riding > 0

    def _conveyor_room(self) -> tuple[int, int] | None:
        """The rows above the editor and a cell's height, if rows can slide in now."""
        app = self.app
        handoff = app._running_in_terminal_f
        if handoff is not None and not handoff.done():
            return None  # Something else has the screen, or is about to.
        if not self._layout_placed() or not self._editor_pinned():
            return None
        rows = app.output.get_size().rows
        height = rows - app.renderer._last_screen.height
        if height < MIN_HEIGHT:
            return None
        cell = cell_height(app.output.fileno(), rows)
        return (height, cell) if cell else None

    def _conveyor_rendered(self) -> None:
        """The editor was drawn but not sent: stop first if it takes other rows now."""
        height = self._conveyor.height if self._conveyor is not None else 0
        if not height:
            return
        screen = self.app.renderer._last_screen
        if screen is None or self.app.output.get_size().rows - screen.height != height:
            self._halt_conveyor()
