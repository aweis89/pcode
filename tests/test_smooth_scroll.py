"""The experimental glide (`pcode.smooth_scroll`) and how pcode decides to use it."""

import os
import pty
import select
import sys
import threading

import pytest
from prompt_toolkit.application import Application
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode import drawer, smooth_scroll, theme
from pcode.smooth_scroll import MAX_GLIDE, Glide
from pcode.startup_input import TerminalReplyParser
from pcode.ui import TerminalOutput, Transcript

REPLY = b"\x1b_smooth;ok;%d\x1b\\" % smooth_scroll.PROTOCOL
BACKGROUND = b"\x1b]11;rgb:0000/0000/0000\x1b\\"
DA1 = b"\x1b[?62;22c"


def test_glide_settles_and_never_exceeds_its_cap():
    glide = Glide()
    assert glide.remaining(0.0) == 0.0
    glide.advance(1, 0.0)
    assert glide.remaining(0.0) == pytest.approx(1.0)
    assert 0 < glide.remaining(0.05) < 1
    assert glide.remaining(1.0) < 0.01
    for step in range(10):
        glide.advance(2, step * 0.001)
    assert glide.remaining(0.01) <= MAX_GLIDE


def test_glide_adds_an_advance_to_what_is_left_not_to_the_start():
    glide = Glide()
    glide.advance(1, 0.0)
    left = glide.remaining(0.1)
    glide.advance(1, 0.1)
    assert glide.remaining(0.1) == pytest.approx(left + 1)


def test_sequences():
    assert smooth_scroll.declaration(9, 80) == "\x1b_smooth;7;0;9;0;79;0;0\x1b\\"
    assert (
        smooth_scroll.visible_declaration(8, 20, 23, 80) == "\x1b_smooth;8;20;23;0;79;0;0;1\x1b\\"
    )
    assert smooth_scroll.advance(2) == "\x1b_smooth;advance;7;2\x1b\\"
    assert smooth_scroll.advance(1, smooth_scroll.PANEL_ID) == "\x1b_smooth;advance;8;1\x1b\\"
    assert (
        smooth_scroll.advance(12, flags=smooth_scroll.ADVANCE_BATCH | smooth_scroll.ADVANCE_FADE)
        == "\x1b_smooth;advance;7;12;0;3\x1b\\"
    )
    assert smooth_scroll.reveal(10, 4) == "\x1b_smooth;reveal;7;10;4;0\x1b\\"
    assert (
        smooth_scroll.reveal(10, 4, rate=300, flags=smooth_scroll.REVEAL_CURTAIN)
        == "\x1b_smooth;reveal;7;10;4;300;1\x1b\\"
    )
    assert smooth_scroll.OFF == "".join(f"\x1b_smooth;off;{i}\x1b\\" for i in (7, 8))


@pytest.mark.parametrize(
    "env, asked",
    [
        ({"TERM": "xterm-ghostty"}, True),
        ({"TERM": "xterm-256color", "TERM_PROGRAM": "ghostty"}, True),
        # Inherited by terminals started from a Ghostty shell: not enough.
        ({"TERM": "xterm-256color", "GHOSTTY_RESOURCES_DIR": "/x"}, False),
        ({"TERM": "xterm-ghostty", "TMUX": "/tmp/tmux,1,0"}, False),
        ({"TERM": "xterm-256color"}, False),
        ({"TERM": "xterm-kitty"}, False),
    ],
)
def test_only_ghostty_outside_tmux_is_asked(env, asked):
    assert drawer.maybe_ghostty(env) is asked


def _probe(
    monkeypatch,
    *,
    term="xterm-ghostty",
    answer=b"",
    probe_glide=True,
    probe_drawer=False,
    background=True,
    late=b"",
):
    """Run the startup query on a pty; return what was sent and the leftover input."""
    master, slave = pty.openpty()
    monkeypatch.setenv("TERM", term)
    monkeypatch.delenv("TMUX", raising=False)
    monkeypatch.delenv("TERM_PROGRAM", raising=False)
    monkeypatch.setattr(theme, "_glide_protocol", None)
    monkeypatch.setattr(theme, "_drawer_protocol", None)
    monkeypatch.setattr(theme, "_pending_input", bytearray())
    received = []

    def terminal():
        if select.select([master], [], [], 2)[0]:
            received.append(os.read(master, 1024))
            # The device attributes reply answers the probe's fence.
            os.write(master, answer + (BACKGROUND if background else b"") + late + DA1)

    worker = threading.Thread(target=terminal)
    try:
        with os.fdopen(os.dup(slave), "r") as stdin, os.fdopen(os.dup(slave), "w") as stdout:
            monkeypatch.setattr(sys, "stdin", stdin)
            monkeypatch.setattr(sys, "stdout", stdout)
            worker.start()
            timeout = 1.0 if background else 0.3
            detected = theme._query_background(
                timeout, probe_glide=probe_glide, probe_drawer=probe_drawer
            )
            assert detected == ("dark" if background else None)
            worker.join(2)
    finally:
        worker.join(2)
        os.close(master)
        os.close(slave)
    return b"".join(received), bytes(theme._pending_input)


def test_probe_waits_for_a_reply_that_follows_the_background_one(monkeypatch):
    # The fence, not the background reply, ends the wait once a capability
    # was asked, so a terminal that answers out of order is still heard.
    sent, left = _probe(monkeypatch, late=REPLY)
    assert sent.endswith(b"\x1b[c")
    assert theme.glide_supported()
    assert left == b""


def test_no_fence_without_a_capability_query(monkeypatch):
    sent, _ = _probe(monkeypatch, term="xterm-256color")
    assert b"\x1b[c" not in sent


def test_probe_finds_a_terminal_that_glides(monkeypatch):
    sent, left = _probe(monkeypatch, answer=REPLY)
    assert sent.startswith(smooth_scroll.QUERY)  # Ahead of OSC 11, which ends the wait.
    assert theme.glide_supported()
    assert left == b""


@pytest.mark.parametrize(
    "reply",
    [
        b"\x1b_smooth;ok;7\x1b\\",
        b"\x1b_smooth;ok;8\x1b\\",
        b"\x1b_smooth;ok;11\x1b\\",
        b"\x1b_smooth;ok;9;x\x1b\\",
    ],
)
def test_probe_needs_a_known_protocol(monkeypatch, reply):
    _, left = _probe(monkeypatch, answer=reply)
    assert not theme.glide_supported() and not theme.marks_supported()
    assert left == b""  # Taken out of typing all the same.


def test_a_reply_without_a_background_one_still_counts(monkeypatch):
    _, left = _probe(monkeypatch, answer=REPLY, background=False)
    assert theme.glide_supported()
    assert left == b""


def test_no_reply_means_no_glide(monkeypatch):
    _probe(monkeypatch)
    assert not theme.glide_supported()


@pytest.mark.parametrize("term, probe_glide", [("xterm-256color", True), ("xterm-ghostty", False)])
def test_query_is_not_sent_unasked(monkeypatch, term, probe_glide):
    sent, _ = _probe(monkeypatch, term=term, probe_glide=probe_glide)
    assert b"smooth" not in sent
    assert not theme.glide_supported()


def test_probe_finds_a_terminal_with_a_drawer_beside_the_glide(monkeypatch):
    sent, left = _probe(monkeypatch, answer=REPLY + b"\x1b_pcode;ok;1\x1b\\", probe_drawer=True)
    assert sent.startswith(smooth_scroll.QUERY + b"\x1b_pcode;?\x1b\\")
    assert theme.glide_supported() and theme.drawer_supported()
    assert left == b""


def test_the_drawer_is_not_asked_after_unless_wanted(monkeypatch):
    sent, _ = _probe(monkeypatch, answer=REPLY)
    assert b"pcode;" not in sent and not theme.drawer_supported()


@pytest.mark.parametrize(
    "reply",
    [REPLY.decode(), "\x1b_smooth;error;7\x1b\\", "\x1b_pcode;ok;1\x1b\\", "\x1b[?62;22;52c"],
)
def test_a_late_reply_is_kept_out_of_typing(reply):
    text = "ab" + reply + "c\x1b[A"
    for split in range(len(text) + 1):
        keys = []
        parser = TerminalReplyParser(keys.append)
        parser.feed(text[:split])
        parser.feed(text[split:])
        parser.flush()
        typed = [key.data for key in keys]
        assert "".join(typed) == "abc\x1b[A", split
        assert "\x1b[A" in typed, split


@pytest.mark.parametrize(
    "setting, supported, gliding",
    [
        ("auto", True, True),
        ("off", True, False),
        ("auto", False, False),
    ],
)
def test_setting_and_probe_both_gate_the_glide(monkeypatch, setting, supported, gliding):
    monkeypatch.setattr("pcode.ui.glide_supported", lambda: supported)
    console = Console(force_terminal=True, width=80)
    transcript = Transcript(console, detected_theme="dark", preferences={"smooth_scroll": setting})
    with create_pipe_input() as pipe:
        app = Application(input=pipe, output=DummyOutput())
        output = TerminalOutput(console, app)
        transcript.output = output
    assert output.gliding is gliding


@pytest.mark.parametrize(
    "supported, terminal, park, marks, parked",
    [
        (True, True, "on", True, True),
        (True, True, "off", True, False),
        (False, True, "on", False, False),
        (True, False, "on", False, False),
    ],
)
def test_marks_need_protocol_10_and_a_terminal(
    monkeypatch, supported, terminal, park, marks, parked
):
    monkeypatch.setattr("pcode.ui.marks_supported", lambda: supported)
    console = Console(force_terminal=terminal, width=80)
    transcript = Transcript(console, detected_theme="dark", preferences={"reader_park": park})
    with create_pipe_input() as pipe:
        app = Application(input=pipe, output=DummyOutput())
        output = TerminalOutput(console, app)
        transcript.output = output
    assert (output.marks, output.park) == (marks, parked)


def test_mark_sequences():
    assert smooth_scroll.mark(smooth_scroll.MARK_TURN) == "\x1b_smooth;mark;1\x1b\\"
    assert smooth_scroll.mark(smooth_scroll.MARK_BLOCK) == "\x1b_smooth;mark;2\x1b\\"
    assert smooth_scroll.PARK == "\x1b_smooth;park\x1b\\"


def test_glide_runs_downward_too_and_never_past_rest():
    glide = Glide()
    glide.advance(-1, 0.0)
    assert glide.remaining(0.0) == pytest.approx(-1.0)
    assert -1 < glide.remaining(0.05) < 0
    glide.advance(-10, 0.05)
    assert glide.remaining(0.05) == -MAX_GLIDE
    assert glide.remaining(2.0) == 0.0
    # Drawn higher, then lower: the new advance lands on what is left.
    glide = Glide()
    glide.advance(-1, 0.0)
    left = glide.remaining(0.1)
    glide.advance(2, 0.1)
    assert glide.remaining(0.1) == pytest.approx(left + 2)


def test_a_row_leaving_drops_the_rows_above_it():
    from pcode.glide import _block_move

    # Counted up from the bottom: status 1, commands 3 to 5, the middle one leaves.
    before = {1: "status", 3: "$ make", 4: "$ ls", 5: "$ cd /tmp"}
    after = {1: "status", 3: "$ make", 4: "$ cd /tmp"}
    assert _block_move(after, before) == (-1, 4, 4)


def test_a_row_arriving_lifts_the_rows_above_it():
    from pcode.glide import _block_move

    before = {1: "status", 3: "$ ls", 4: "$ cd /tmp"}
    after = {1: "status", 3: "$ make", 4: "$ ls", 5: "$ cd /tmp"}
    assert _block_move(after, before) == (1, 4, 5)


@pytest.mark.parametrize(
    "after",
    [
        # A row between the movers changed: not one block.
        {1: "status", 3: "$ make", 4: "$ ls", 5: "$ cd /tmp && ls", 6: "$ pwd"},
        # Too far to glide.
        {1: "status", 9: "$ ls", 10: "$ cd /tmp"},
    ],
)
def test_no_glide_when_it_is_not_one_block_moving(after):
    from pcode.glide import _block_move

    before = {1: "status", 3: "$ ls", 4: "$ cd /tmp", 5: "$ pwd"}
    assert _block_move(after, before) is None
    assert _block_move(before, before) is None


def test_row_keys_ignore_spinners_and_marks():
    from prompt_toolkit.layout.screen import Char, Screen

    from pcode.glide import _row_keys

    def screen(mark):
        s = Screen()
        for x, char in enumerate(f" {mark} $ ls"):
            s.data_buffer[3][x] = Char(char)
        s.height = 5
        return s

    # pcode's done mark `√` is a math symbol, not `So`: stripped as a leading mark.
    assert _row_keys(screen("◜")) == _row_keys(screen("√")) == _row_keys(screen("-")) == {2: "$ ls"}


class _RecordingOutput:
    """Just enough of prompt_toolkit's output for the glide's region bookkeeping."""

    def __init__(self, rows=30, columns=80):
        from prompt_toolkit.data_structures import Size

        self.size = Size(rows=rows, columns=columns)
        self.written: list[str] = []

    def get_size(self):
        return self.size

    def write_raw(self, text):
        self.written.append(text)

    def flush(self):
        pass


def _glide_output(monkeypatch, clock):
    from types import SimpleNamespace

    monkeypatch.setattr("pcode.glide.monotonic", lambda: clock[0])
    out = _RecordingOutput()
    app = SimpleNamespace(output=out, invalidate=lambda: None)
    return TerminalOutput(Console(force_terminal=True, width=80), app), out


def test_a_settled_panel_region_is_cleared_and_a_moving_one_kept(monkeypatch):
    clock = [5.0]
    output, out = _glide_output(monkeypatch, clock)
    output._glide_panel_region(output.app, 24, 26, -1)
    assert out.written[-1].endswith("\x1b_smooth;advance;8;-1\x1b\\")
    out.written.clear()
    clock[0] += 0.05
    output._drop_settled_regions(output.app)
    assert out.written == []
    clock[0] += 2.0
    output._drop_settled_regions(output.app)
    assert out.written == ["\x1b_smooth;off;8\x1b\\"]


def test_repeated_rows_follow_the_block_but_do_not_vote():
    from pcode.glide import _block_move

    # The same command twice: it moves with the block, never decides it.
    before = {1: "status", 3: "$ cd /tmp", 4: "$ cd /tmp", 5: "$ ls"}
    after = {1: "status", 3: "$ make", 4: "$ cd /tmp", 5: "$ cd /tmp", 6: "$ ls"}
    # Row 4 reads the same as before, so it counts as staying; it is under
    # the block, inside what the glide lifts into view, so it rises in.
    assert _block_move(after, before) == (1, 5, 6)
    # Nothing unique moved: nothing to go on.
    assert _block_move({1: "a", 3: "b", 4: "b"}, {1: "a", 2: "b", 3: "b"}) is None


@pytest.mark.parametrize("version, marks", [(9, False), (10, True)])
def test_probe_glides_from_protocol_9_and_marks_from_10(monkeypatch, version, marks):
    _, left = _probe(monkeypatch, answer=b"\x1b_smooth;ok;%d\x1b\\" % version)
    assert theme.glide_supported()
    assert theme.marks_supported() is marks
    assert left == b""


def _batch_output(monkeypatch, clock, *, rows=50, bottom=40, pinned=True):
    output, out = _glide_output(monkeypatch, clock)
    output.gliding = True
    output._declared = ((bottom, 80), clock[0])
    output.app.output.size = output.app.output.size._replace(rows=rows)
    monkeypatch.setattr(output, "_editor_pinned", lambda: pinned)
    return output, out


def test_native_batch_hands_off_mixed_rows_and_waits_on_the_glide(monkeypatch):
    from pcode.ui import QueuedRow

    clock = [10.0]
    output, _ = _batch_output(monkeypatch, clock)
    # Prose, code and prose again go in one handoff: reveals queue terminal-side.
    output.rows = [
        QueuedRow("prose 1\n", typed=True),
        QueuedRow("prose 2\n", typed=True),
        QueuedRow("\n", typed=False),
        QueuedRow("code 1\n", typed=False),
        QueuedRow("code 2\n", typed=False),
        QueuedRow("prose 3\n", typed=True),
    ]
    assert output._native_batch() == 6
    assert output._native_runs(output.rows) == [(0, 3, True), (3, 2, False), (5, 1, True)]

    # A burst past the glide's reach goes up to MAX_BATCH_GLIDE rows, then waits
    # for enough room rather than trickling a row at a time.
    output.rows = [QueuedRow(f"row {i}\n", typed=False) for i in range(200)]
    assert output._native_batch() == smooth_scroll.MAX_BATCH_GLIDE
    output._native_backlog = float(smooth_scroll.MAX_BATCH_GLIDE)
    output._native_rate = 20.0
    output._native_at = clock[0]
    assert output._native_batch() == 0
    clock[0] += 0.5  # 10 rows drained: under the 16-row minimum for a big burst
    assert output._native_batch() == 0
    clock[0] += 0.5  # 20 rows drained
    assert output._native_batch() == 20

    # Before the screen fills, rows land in place: no more than can be seen.
    output._reset_native_state()
    output._declared = ((16, 80), clock[0])
    output.app.output.size = output.app.output.size._replace(rows=24)
    monkeypatch.setattr(output, "_editor_pinned", lambda: False)
    assert output._native_batch() == 15


def test_emit_native_commit_sends_batch_glide_and_queued_reveals(monkeypatch):
    clock = [10.0]
    output, out = _batch_output(monkeypatch, clock, rows=25, bottom=21)
    output.typed = True  # Prose rows exist only in `typed` mode.

    def emit(commit):
        out.written.clear()
        output._reset_native_state()
        output._native_commit = commit
        output._emit_native_commit(output.app)
        return "".join(out.written)

    # One batch advance, then sweep -> curtain -> sweep reveals.
    assert emit((6, 6, [(0, 3, True), (3, 2, False), (5, 1, True)])) == (
        "\x1b_smooth;advance;7;6;0;3\x1b\\"
        "\x1b_smooth;reveal;7;14;3;0\x1b\\"
        "\x1b_smooth;reveal;7;17;2;0;1\x1b\\"
        "\x1b_smooth;reveal;7;19;1;0\x1b\\"
    )
    assert output._native_backlog == 6.0

    # A 40-row burst on a 20-row transcript reveals rows already scrolled
    # above the region with negative tops.
    assert emit((40, 40, [(0, 15, True), (15, 15, False), (30, 10, True)])) == (
        "\x1b_smooth;advance;7;40;0;3\x1b\\"
        "\x1b_smooth;reveal;7;-20;15;0\x1b\\"
        "\x1b_smooth;reveal;7;-5;15;0;1\x1b\\"
        "\x1b_smooth;reveal;7;10;10;0\x1b\\"
    )

    # `rows` mode, no prose: batch glide only.
    output.typed = False
    assert emit((10, 10, [(0, 10, False)])) == "\x1b_smooth;advance;7;10;0;3\x1b\\"
    # ...plus a curtain over the rows that filled the space above the editor.
    assert emit((6, 2, [(0, 6, False)])) == (
        "\x1b_smooth;advance;7;2;0;3\x1b\\\x1b_smooth;reveal;7;14;4;0;1\x1b\\"
    )

    # `typed` mode curtains non-prose too, so it chains with the sweeps, and a
    # trailing unfinished row never spills past the transcript's last row.
    output.typed = True
    assert emit((5, 5, [(0, 6, False)])) == (
        "\x1b_smooth;advance;7;5;0;3\x1b\\\x1b_smooth;reveal;7;15;5;0;1\x1b\\"
    )

    # In place (nothing scrolled): rows above the region are clipped off.
    assert emit((25, 0, [(0, 10, True), (10, 15, False)])) == (
        "\x1b_smooth;reveal;7;0;5;0\x1b\\\x1b_smooth;reveal;7;5;15;0;1\x1b\\"
    )
    assert emit((4, 0, [(0, 4, False)])) == "\x1b_smooth;reveal;7;16;4;0;1\x1b\\"


def test_shaded_rows_marks_surface_fills_and_ignores_default_backgrounds():
    from prompt_toolkit.layout.screen import Char, Screen
    from prompt_toolkit.styles import Style

    from pcode.glide import _shaded_rows

    style = Style.from_dict(
        {
            "shaded": "bg:#f1f1f1",
            "shaded.top": "bg:#e6e6e6",
            "bottom-toolbar": "bg:default fg:default",
        }
    )
    screen = Screen()
    screen.height = 7
    # y=0, 1: typing and hidden overscan rows (excluded even if styled).
    screen.data_buffer[0][0] = Char(" ", "class:shaded")
    screen.data_buffer[1][0] = Char(" ", "class:shaded")
    screen.data_buffer[2][0] = Char(" ", "")  # activity panel row on default bg
    screen.data_buffer[3][0] = Char("┌", "class:shaded class:shaded.top")
    screen.data_buffer[4][0] = Char("│", "class:shaded")
    screen.data_buffer[5][0] = Char("└", "class:shaded")
    screen.data_buffer[6][0] = Char(" ", "class:bottom-toolbar")
    assert _shaded_rows(screen, style) == {4, 3, 2}
    assert _shaded_rows(screen, Style.from_dict({})) == set()
    assert _shaded_rows(screen, None) == set()


def test_collapsing_inside_a_shaded_box_skips_glide_and_clears_stale_region(monkeypatch):
    clock = [5.0]
    output, out = _glide_output(monkeypatch, clock)
    # Seed an in-flight panel glide from a prior expand.
    output._glide_panel_region(output.app, 23, 26, 1)
    out.written.clear()

    # Shaded editor occupies rows 2..6 from bottom (row 2 is the unkeyed bottom border,
    # row 1 is the unshaded bottom toolbar). Deleting a line drops rows 4..6 by 1.
    before = {1: "toolbar", 3: "line 3", 4: "line 2", 5: "> line 1", 6: "title"}
    after = {1: "toolbar", 3: "line 2", 4: "> line 1", 5: "title"}
    shaded = {2, 3, 4, 5}
    output._glide_moves(output.app, height=8, keys=after, last_keys=before, shaded=shaded, grown=-1)
    assert out.written == ["\x1b_smooth;off;8\x1b\\"]
    assert not output._panel_declared

    # Without shading (`frame_style borders`), the same collapse still glides.
    out.written.clear()
    output._glide_moves(output.app, height=8, keys=after, last_keys=before, shaded=set(), grown=-1)
    assert out.written == ["\x1b_smooth;8;24;27;0;79;0;0;1\x1b\\\x1b_smooth;advance;8;-1\x1b\\"]

    # A height shrink with no matching block move still clears a stale panel region.
    out.written.clear()
    output._glide_moves(output.app, height=8, keys=after, last_keys=after, shaded=shaded, grown=-1)
    assert out.written == ["\x1b_smooth;off;8\x1b\\"]
    assert not output._panel_declared


def test_unshaded_rows_dropping_above_a_shaded_editor_still_glide(monkeypatch):
    clock = [5.0]
    output, out = _glide_output(monkeypatch, clock)
    # Activity rows 6..7 sit above a shaded editor (rows 2..5); row 6 leaves.
    before = {1: "toolbar", 3: "> hi", 5: "title", 6: "$ ls", 7: "$ make"}
    after = {1: "toolbar", 3: "> hi", 5: "title", 6: "$ make"}
    shaded = {2, 3, 4, 5}
    output._glide_moves(
        output.app, height=10, keys=after, last_keys=before, shaded=shaded, grown=-1
    )
    assert out.written == ["\x1b_smooth;8;23;24;0;79;0;0;1\x1b\\\x1b_smooth;advance;8;-1\x1b\\"]


def test_expanding_an_untitled_shaded_editor_includes_its_top_border(monkeypatch):
    clock = [5.0]
    output, out = _glide_output(monkeypatch, clock)
    # Untitled shaded editor: row 5 (after) is the unkeyed shaded top border,
    # row 4 is `> line 1` (moved up from 3), row 3 is `line 2`, row 2 is bottom border.
    before = {1: "toolbar", 3: "> line 1"}
    after = {1: "toolbar", 3: "line 2", 4: "> line 1"}
    shaded = {2, 3, 4, 5}
    output._glide_moves(output.app, height=10, keys=after, last_keys=before, shaded=shaded, grown=1)
    # Region starts at row 25 (5 from bottom: the top border), not 26, so the
    # uncovered top strip opens above the shaded box instead of inside it.
    assert out.written == ["\x1b_smooth;8;25;27;0;79;0;0;1\x1b\\\x1b_smooth;advance;8;1\x1b\\"]

    # If a keyed shaded header stayed put above the moved row (e.g. timer ticked
    # in the same frame), refuse to split the box under the header.
    out.written.clear()
    after_with_header = {1: "toolbar", 3: "line 2", 4: "> line 1", 5: "Working 2s"}
    before_with_header = {1: "toolbar", 3: "> line 1", 5: "Working 1s"}
    output._glide_moves(
        output.app,
        height=10,
        keys=after_with_header,
        last_keys=before_with_header,
        shaded=shaded,
        grown=1,
    )
    assert out.written == ["\x1b_smooth;off;8\x1b\\"]
