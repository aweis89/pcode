"""Smooth scrolling in kitty (`pcode.conveyor`): the motion, the rows, and when it applies."""

import fcntl
import os
import pty
import re
import struct
import sys
import termios
import threading
import time
from types import SimpleNamespace

import pytest
from prompt_toolkit.application import Application
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode import conveyor
from pcode.conveyor import Belt, Conveyor, ConveyorOutput
from pcode.cursor_output import CursorSafeOutput
from pcode.pacing import QueuedRow
from pcode.startup_input import TerminalReplyParser
from pcode.ui import TerminalOutput, Transcript

CELL = 20
COMMAND = re.compile(
    r"\x1b\]2254;(?P<keys>[^\x1b]*)\x1b\\|\x1b\[(?P<row>\d+);1H\x1b\[0m\x1b\[2K(?P<text>[^\x1b]*)"
)


class Screen:
    """The part of kitty the conveyor uses: one region, and rows leaving its top."""

    def __init__(self, height: int) -> None:
        self.rows = [""] * height
        self.history: list[str] = []
        self.region = False
        self.position = 0
        self.positions: list[int] = []

    def write(self, text: str) -> None:
        for match in COMMAND.finditer(text):
            if match["row"]:
                self.rows[int(match["row"]) - 1] = match["text"]
                continue
            keys = dict(key.split("=") for key in match["keys"].split(":"))
            if keys["a"] == "d":
                assert int(keys["h"]) == len(self.rows)
                self.region, self.position = True, 0
            elif keys["a"] == "r":
                self.region = False
            else:
                assert self.region
                position = int(keys["P"])
                for _ in range(-(-position // CELL) - -(-self.position // CELL)):
                    self.history.append(self.rows.pop(0))
                    self.rows.append("")
                self.position = position
                self.positions.append(position)

    @property
    def text(self) -> list[str]:
        return [row for row in self.history + self.rows if row]


def make(height: int = 6):
    """A conveyor over a `Screen`, stepped by the test instead of its own thread."""
    screen = Screen(height)
    belt = Conveyor(screen.write, threading.RLock())
    belt._thread = threading.current_thread()
    return belt, screen


def run(belt: Conveyor, seconds: float = 60.0) -> None:
    now = belt._at
    for _ in range(int(seconds * 60)):
        now += 1 / 60
        if not belt.step(now):
            return
    raise AssertionError("never settled")


def test_belt_eases_in_and_settles_without_passing_its_place():
    belt = Belt()
    belt.add(10)
    left, steps = [belt.rows], []
    for _ in range(600):
        belt.step(1 / 60)
        steps.append(left[-1] - belt.rows)
        left.append(belt.rows)
    assert belt.rows == belt.speed == 0
    assert all(step >= 0 for step in steps)
    assert steps[0] < max(steps) / 2


def test_belt_lands_what_is_past_the_backlog_at_once():
    belt = Belt()
    belt.add(conveyor.MAX_BACKLOG * 3)
    assert belt.rows == conveyor.MAX_BACKLOG


def test_rows_slide_in_by_pixels_each_drawn_once_in_order():
    belt, screen = make()
    rows = [f"row {n}" for n in range(25)]
    belt.add(rows[:3], 6, CELL)
    belt.step(belt._at + 0.2)
    belt.add(rows[3:], 6, CELL)
    run(belt)
    assert screen.text == rows
    assert not screen.region and belt.height == 0
    assert belt.take_drawn() == 25 and belt.take_drawn() == 0
    assert any(position % CELL for position in screen.positions)
    assert screen.positions == sorted(screen.positions)


def test_a_jump_longer_than_the_region_still_draws_every_row():
    belt, screen = make(height=4)
    rows = [f"row {n}" for n in range(conveyor.MAX_BACKLOG + 30)]
    belt.add(rows, 4, CELL)
    run(belt)
    assert screen.text == rows


def test_halt_lands_the_row_part_way_in_and_leaves_the_rest():
    belt, screen = make()
    rows = [f"row {n}" for n in range(10)]
    belt.add(rows, 6, CELL)
    while not screen.position % CELL:
        belt.step(belt._at + 1 / 60)
    belt.halt()
    drawn = belt.take_drawn()
    assert 0 < drawn < 10
    assert screen.text == rows[:drawn]
    assert screen.position == drawn * CELL and not screen.region
    belt.halt()  # Nothing to stop: writes nothing.
    assert screen.position == drawn * CELL


def test_motion_picks_up_where_a_stop_left_it_but_not_long_after():
    belt, _ = make()
    belt.add(["x"] * 20, 6, CELL)
    for _ in range(30):
        belt.step(belt._at + 1 / 60)
    speed = belt._belt.speed
    assert speed > 0
    belt.halt()
    belt.add(["x"] * 10, 6, CELL)
    assert belt._belt.speed == speed
    belt.halt()
    belt._stopped = (speed, speed, belt._stopped[2] - 1)
    belt.add(["x"], 6, CELL)
    assert belt._belt.speed == 0


def test_its_thread_ends_with_the_motion_and_restores_the_switch_interval():
    interval = sys.getswitchinterval()
    screen = Screen(6)
    belt = Conveyor(screen.write, threading.RLock())
    for turn in range(2):
        belt.add([f"row {turn}"], 6, CELL)
        deadline = time.monotonic() + 10
        while belt._thread is not None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert belt._thread is None
        assert sys.getswitchinterval() == interval
    assert screen.text == ["row 0", "row 1"]


def test_a_terminal_that_goes_away_ends_the_thread():
    def write(text: str) -> None:
        if "a=s" in text:
            raise OSError

    belt = Conveyor(write, threading.RLock())
    belt.add(["row"], 6, CELL)
    thread = belt._thread
    if thread is not None:
        thread.join(5)
        assert not thread.is_alive()


@pytest.mark.parametrize(
    "reply, supported",
    [
        (b"\x1b]2254;a=q:e=s:P=0\x1b\\", True),
        (b"typed\x1b]2254;P=0:a=q:e=s\x07", True),
        (b"\x1b]2254;a=q:e=s\x1b\\", False),
        (b"\x1b]2254;a=q:n=4\x1b\\", False),
        (b"", False),
    ],
)
def test_only_absolute_positions_count_as_support(reply, supported):
    assert conveyor.supports(reply) is supported


@pytest.mark.parametrize(
    "env, asked",
    [
        ({"TERM": "xterm-kitty"}, True),
        ({"TERM": "xterm-kitty", "TMUX": "x"}, False),
        ({"TERM": "tmux-256color", "KITTY_WINDOW_ID": "1"}, False),
        ({"TERM": "xterm-ghostty"}, False),
    ],
)
def test_only_kitty_outside_a_multiplexer_is_asked(env, asked):
    assert conveyor.maybe_kitty(env) is asked


@pytest.mark.parametrize("split", range(1, 24))
def test_a_late_reply_is_kept_out_of_typing(split):
    keys = []
    parser = TerminalReplyParser(lambda key: keys.append(key.data))
    text = "a\x1b]2254;a=q:e=s:P=0\x1b\\b"
    parser.feed(text[:split])
    parser.feed(text[split:])
    assert "".join(keys) == "ab"


def test_cell_height_needs_whole_cells_at_the_current_size():
    master, slave = pty.openpty()
    try:
        for size, height in (
            ((24, 80, 800, 480), 20),
            ((24, 80, 0, 0), None),
            ((24, 80, 800, 481), None),
            ((30, 80, 800, 480), None),
        ):
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", *size))
            assert conveyor.cell_height(slave, 24) == height
    finally:
        os.close(master)
        os.close(slave)


@pytest.mark.parametrize(
    "setting, kitty, glide, conveying",
    [
        ("auto", True, False, True),
        ("off", True, False, False),
        ("auto", False, False, False),
        ("auto", True, True, False),
    ],
)
def test_setting_and_probe_both_gate_it(monkeypatch, setting, kitty, glide, conveying):
    monkeypatch.setattr("pcode.ui.conveyor_supported", lambda: kitty)
    monkeypatch.setattr("pcode.ui.glide_supported", lambda: glide)
    console = Console(force_terminal=True, width=80)
    transcript = Transcript(
        console,
        detected_theme="dark",
        preferences={"smooth_scroll": setting, "paced_scrollback": "typed"},
    )
    with create_pipe_input() as pipe:
        output = TerminalOutput(console, Application(input=pipe, output=DummyOutput()))
        transcript.output = output
    assert output.conveying is conveying
    # Prose slides in whole here; typing it out as well would do it twice.
    assert output.typed is not conveying


class Rows(ConveyorOutput):
    """`TerminalOutput`'s queue, over a conveyor the test steps."""

    def __init__(self, texts: list[str]) -> None:
        self._init_conveyor()
        self.rows = [QueuedRow(text) for text in texts]
        self._conveyor, self.screen = make()
        self.room: tuple[int, int] | None = (6, CELL)

    resize_replay = staticmethod(lambda: ["replayed"])

    def regenerate(self, replay, *, same_content: bool = False) -> None:
        self.replayed = (replay(), same_content)

    def _conveyor_room(self):
        return self.room

    def _written(self, count: int) -> None:
        self.rows = self.rows[count:]


def test_rows_stay_queued_until_drawn_and_an_open_one_waits():
    output = Rows(["a\n", "b\n", "c\n", "open"])
    assert output._convey()
    assert len(output.rows) == 4 and output._riding == 3
    run(output._conveyor)
    # All drawn: the open row is left to be written the ordinary way.
    assert not output._convey()
    assert [row.text for row in output.rows] == ["open"]
    assert output.screen.text == ["a", "b", "c"]


def test_an_interruption_leaves_undrawn_rows_for_an_ordinary_write():
    texts = [f"{n}\n" for n in range(10)]
    output = Rows(texts)
    output._convey()
    output._conveyor.step(output._conveyor._at + 0.3)
    output.room = None
    assert not output._convey()
    drawn = len(output.screen.text)
    assert 0 < drawn < 10 and output._riding == 0
    assert [row.text for row in output.rows] == texts[drawn:]


def test_a_new_cell_size_stops_drawing_and_replays_the_transcript():
    texts = [f"{n}\n" for n in range(10)]
    output = Rows(texts)
    size = [(24, 80, 800, 480)]
    output._conveyor._size = lambda: size[0]
    output._convey()
    output._conveyor.step(output._conveyor._at + 0.3)
    drawn = len(output.screen.text)
    # The same rows and columns: nothing else notices this resize.
    size[0] = (24, 80, 1600, 960)
    assert output._conveyor.step(output._conveyor._at + 0.3)
    size[0] = (24, 80, 800, 480)  # Changing back does not bring the region back.
    assert output._conveyor.step(output._conveyor._at + 0.3)
    assert len(output.screen.text) == drawn
    assert not output._convey()
    assert output.replayed == (["replayed"], True)
    assert output._riding == 0 and output._conveyor.height == 0
    assert [row.text for row in output.rows] == texts[drawn:]


def test_a_failed_render_does_not_leave_the_terminal_held():
    def render(*_args) -> None:
        raise RuntimeError

    output = Rows([])
    held = SimpleNamespace(
        fileno=lambda: 1, write_lock=threading.RLock(), release=lambda: released.append(1)
    )
    released: list[int] = []
    output.app = SimpleNamespace(output=held, renderer=SimpleNamespace(render=render))
    output._start_conveyor()
    with pytest.raises(RuntimeError):
        output.app.renderer.render()
    assert released == [1]


def test_the_editor_growing_moves_the_rest_to_a_smaller_region():
    output = Rows([f"{n}\n" for n in range(10)])
    output._convey()
    output._conveyor.step(output._conveyor._at + 0.3)
    renderer = SimpleNamespace(_last_screen=SimpleNamespace(height=5))
    size = SimpleNamespace(rows=10)
    output.app = SimpleNamespace(renderer=renderer, output=SimpleNamespace(get_size=lambda: size))
    output._conveyor_rendered()
    assert output._conveyor.height == 0
    drawn = len(output.screen.text)
    output.screen.rows.pop(0)
    output.room = (5, CELL)
    assert output._convey()
    assert output._conveyor.height == 5 and output._riding == 10 - drawn


def test_a_held_frame_goes_out_in_one_write():
    class Terminal(DummyOutput):
        flushes = 0

        def flush(self) -> None:
            self.flushes += 1

    terminal = Terminal()
    output = CursorSafeOutput(terminal)
    output.hold()
    output.flush()
    assert terminal.flushes == 0
    output.release()
    output.flush()
    assert terminal.flushes == 1
