"""The terminal half of the glide: what `TerminalOutput` declares and animates.

`pcode.smooth_scroll` builds the escape sequences; this decides when to send
them, from the layout each render drew.
"""

import re
import unicodedata
from collections import Counter
from time import monotonic

from prompt_toolkit.application import Application
from prompt_toolkit.layout import HSplit

from pcode import smooth_scroll
from pcode.pacing import QueuedRow


class MeasuredSplit(HSplit):
    """The layout root, remembering the height it was measured at for its last frame.

    The renderer measures the root and then draws it. Code that runs right
    after a render (`TerminalOutput._track_layout`, on every frame while
    gliding) reads that measurement from `drawn` instead of walking the whole
    layout again, uncached once the redraw is over.
    """

    _measured: tuple[int, int, int] | None = None
    # (width, max height, preferred height) the last drawn frame was measured at.
    drawn: tuple[int, int, int] | None = None

    def begin_frame(self) -> None:
        """Forget measurements taken between redraws; called before each one."""
        self._measured = None

    def preferred_height(self, width: int, max_available_height: int):
        dimension = super().preferred_height(width, max_available_height)
        self._measured = (width, max_available_height, dimension.preferred)
        return dimension

    def write_to_screen(self, *args, **kwargs) -> None:
        self.drawn, self._measured = self._measured, None
        super().write_to_screen(*args, **kwargs)


# A row's leading mark: one or two symbol characters before a space, such as
# `√` (a math symbol, not stripped as `So`) or an ASCII spinner's frame.
_LEADING_MARK = re.compile(r"^[^\w\s$]{1,2}\s+")


def _row_keys(screen) -> dict[int, str]:
    """The live layout's rows under the typing and hidden rows, by their text.

    Keyed by row counted up from the bottom (the last row is 1), the edge the
    layout always reaches. Symbols are left out, and so is a leading mark,
    so a spinner's frame or a call's mark turning `√` does not make a row
    look like a different one. Blank rows are left out.
    """
    keys = {}
    for y in range(2, screen.height):
        cells = screen.data_buffer.get(y)
        if not cells:
            continue
        text = "".join(
            cell.char
            for _, cell in sorted(cells.items())
            if unicodedata.category(cell.char[:1] or " ") not in ("So", "Co")
        ).strip()
        text = _LEADING_MARK.sub("", text)
        if text:
            keys[screen.height - y] = text
    return keys


def _shaded_rows(screen, style) -> set[int]:
    """Live layout rows (counted up from the bottom) painted with a surface shade.

    Matches `_row_keys`'s coordinate system (`screen.height - y`). Rows on the
    terminal's default background (or `bottom-toolbar`, which sets `bg:default`)
    are omitted.
    """
    if style is None:
        return set()
    shaded = set()
    for y in range(2, screen.height):
        cells = screen.data_buffer.get(y)
        if not cells:
            continue
        cell = cells.get(0)
        if cell is None or not cell.style:
            continue
        bg = style.get_attrs_for_style_str(cell.style).bgcolor
        if bg and bg != "default":
            shaded.add(screen.height - y)
    return shaded


def _block_move(keys: dict[int, str], last_keys: dict[int, str]) -> tuple[int, int, int] | None:
    """Rows that moved together since `last_keys`: (distance up, lowest, highest).

    Rows count up from the bottom; a negative distance moved them down. The
    distance is the one most moved rows agree on, and every row between the
    lowest and highest of them must have moved by it, so a block that only
    partly moved, or a row in it that changed, does not glide. At most
    `smooth_scroll.MAX_GLIDE` rows: the terminal jumps the rest anyway.
    Only rows whose text is unique in both frames vote on the distance; a
    repeated row (the same command twice) counts as moved if it fits it.
    """
    where: dict[str, list[int]] = {}
    for row, key in last_keys.items():
        where.setdefault(key, []).append(row)
    counts = Counter(keys.values())
    candidates = {
        row: {row - old for old in where.get(key, ())}
        for row, key in keys.items()
        if last_keys.get(row) != key
    }
    votes = Counter(
        d
        for row, distances in candidates.items()
        if counts[keys[row]] == 1 and len(where.get(keys[row], ())) == 1
        for d in distances
    )
    if not votes:
        return None
    distance = votes.most_common(1)[0][0]
    moved = [row for row, distances in candidates.items() if distance in distances]
    low, high = min(moved), max(moved)
    if abs(distance) > smooth_scroll.MAX_GLIDE or len(moved) != sum(
        low <= row <= high for row in keys
    ):
        return None
    return distance, low, high


def layout_top_row(app: Application) -> int | None:
    """The terminal row the editor starts on, if the renderer still knows it."""
    renderer = app.renderer
    if (
        renderer._in_alternate_screen
        or renderer._min_available_height <= 0
        or renderer._last_size != app.output.get_size()
    ):
        return None
    return renderer.rows_above_layout + 1


class GlidingOutput:
    """`TerminalOutput`'s glide state and region tracking, inert unless ``gliding``."""

    app: Application
    rows: list
    typed: bool

    def _init_glide(self) -> None:
        # Experimental glide (`pcode.smooth_scroll`). The typing row is then
        # always reserved, the glide region's last visible row, with a blank
        # reserved row below it as the region's hidden bottom row. Settled
        # rows go to the terminal in batches (`_native_batch`), which paces
        # them itself. ``_declared`` is the region last sent and when (None:
        # cleared).
        self.gliding = False
        # The batch just written, `(rows, rows scrolled, runs)`, for
        # `_track_layout` to announce in the same frame; see `_native_runs`.
        self._native_commit: tuple[int, int, list[tuple[int, int, bool]]] | None = None
        # pcode's estimate of the terminal's batch glide still to run.
        self._native_backlog = 0.0
        self._native_rate = smooth_scroll.BATCH_MIN_RATE
        self._native_at = 0.0
        # The layout's drawn height and whether it was pinned (no filler rows),
        # after the last render; and whether that render was a handoff's, whose
        # scroll `flush` already sent.
        self._last_layout: tuple[int, bool] | None = None
        # Each drawn window's top and bottom row, counted up from the screen's
        # bottom edge (its last row is 1), after the last render.
        self._last_spans: dict[int, tuple[int, int]] = {}
        # The live panel's rows as `_row_keys` reads them, after the last render.
        self._last_keys: dict[int, str] = {}
        self._handoff_render = False
        self._declared: tuple[tuple[int, int], float] | None = None
        # The live panel's rows moving (`_glide_moves`, `_glide_panel`): pcode's
        # copy of that glide, and whether its region is declared.
        self._panel_glide = smooth_scroll.Glide()
        self._panel_declared = False

    def _drop_settled_regions(self, app) -> None:
        """Clear the panel region once its glide has settled.

        Left declared, a region outlives the rows it was for: the layout
        moves on, and where it then covers the typing row or the transcript
        region's hidden row it wins there (the innermost region does), so
        those rows stop gliding with the transcript and the hidden row shows.
        """
        now = monotonic()
        if self._panel_declared and not self._panel_glide.remaining(now):
            self._end_panel()

    def _end_panel(self) -> None:
        """Drop the panel region: its glide settled, or the transcript scrolls."""
        if self._panel_declared:
            self._panel_declared = False
            self._panel_glide = smooth_scroll.Glide()
            self.app.output.write_raw(smooth_scroll.region_off(smooth_scroll.PANEL_ID))

    def _glide_panel_region(self, app, top: int, bottom: int, distance: int) -> None:
        """Declare the panel region over rows ``top`` to ``bottom`` and glide it ``distance``."""
        columns = app.output.get_size().columns
        app.output.write_raw(
            smooth_scroll.visible_declaration(smooth_scroll.PANEL_ID, top, bottom, columns)
            + smooth_scroll.advance(distance, smooth_scroll.PANEL_ID)
        )
        self._panel_glide.advance(distance, monotonic())
        self._panel_declared = True

    def _declare(self, bottom: int | None) -> None:
        """Declare the glide region down to row ``bottom`` (0-based), or clear it.

        Re-sent at least every second, since switching to the alternate
        screen (a popup) clears it on the terminal's side.
        """
        columns = self.app.output.get_size().columns
        key = None if bottom is None or bottom < 1 else (bottom, columns)
        now = monotonic()
        if key is None:
            if self._declared is None:
                return
            self._declared = None
            self._reset_native_state()
            self._panel_declared = False
            self._panel_glide = smooth_scroll.Glide()
            self.app.output.write_raw(smooth_scroll.OFF)
        else:
            if self._declared is not None and self._declared[0] == key:
                if now - self._declared[1] < 1.0:
                    return
            self._declared = (key, now)
            self.app.output.write_raw(smooth_scroll.declaration(bottom, columns))
        self.app.output.flush()

    def release_screen(self) -> None:
        """Clear the glide regions before a popup or program takes the screen.

        A region hides its bottom row; whatever draws there next must show.
        The next render declares it again.
        """
        if self.gliding and isinstance(self.app, Application):
            self._declare(None)

    def _layout_placed(self) -> bool:
        """Whether the renderer knows where on the screen the layout is."""
        return layout_top_row(self.app) is not None

    def _editor_pinned(self, *, just_drawn: bool = False) -> bool:
        """Whether the editor sits at the bottom, so written rows scroll the screen.

        The layout's filler takes any rows left below scrollback; none are
        left once the drawn height is no more than the layout needs.
        ``just_drawn``, right after a render, reuses the height that render
        measured (`MeasuredSplit`) rather than measuring the layout again.
        """
        renderer = self.app.renderer
        screen = renderer._last_screen
        if screen is None or renderer._in_alternate_screen or not self.app._is_running:
            return False
        size = self.app.output.get_size()
        root = self.app.layout.container
        drawn = getattr(root, "drawn", None) if just_drawn else None
        if drawn is not None and drawn[:2] == (size.columns, size.rows):
            needed = drawn[2]
        else:
            needed = root.preferred_height(size.columns, size.rows).preferred
        return screen.height <= needed

    def _drawn_height(self) -> int | None:
        """Rows the layout was last drawn over, from the bottom of the screen."""
        renderer = self.app.renderer
        screen = renderer._last_screen
        if screen is None or renderer._in_alternate_screen or not self.app._is_running:
            return None
        return screen.height

    def _scrolled(self, drawn: int | None, written: int) -> int:
        """How far writing ``written`` rows scrolls the screen, by this frame's end.

        The layout always reaches the bottom row, so scrollback ends where it
        was drawn from. The rows and the layout's new height scroll whatever
        does not fit. Not every row written scrolls: one written as the live
        panel shrinks (a finished command's row leaving it) fills the space
        the panel gave up, and gliding it would draw it below its place.
        """
        if drawn is None or not written:
            return 0
        size = self.app.output.get_size()
        needed = self.app.layout.container.preferred_height(size.columns, size.rows).preferred
        # Rows written, plus any the live panel grew by in the same frame.
        scrolled = max(0, min(size.rows, written + min(needed, size.rows) - drawn))
        return scrolled

    def _reset_native_state(self) -> None:
        self._native_commit = None
        self._native_backlog = 0.0

    def _drain_native_backlog(self, now: float) -> float:
        """pcode's estimate of the batch glide the terminal still has to run at ``now``."""
        elapsed = max(0.0, now - self._native_at)
        self._native_backlog = max(0.0, self._native_backlog - elapsed * self._native_rate)
        self._native_at = now
        return self._native_backlog

    @staticmethod
    def _native_runs(chunk: list[QueuedRow]) -> list[tuple[int, int, bool]]:
        """Group committed rows into contiguous `(offset, count, is_prose)` runs.

        Blank rows join the run they sit in, so the gap between paragraphs
        does not split a sweep.
        """
        runs: list[tuple[int, int, bool]] = []
        if not chunk:
            return runs
        first_vis = next((r for r in chunk if r.visible), None)
        cur_prose = bool(first_vis.typed) if first_vis is not None else False
        cur_start = 0
        for idx, row in enumerate(chunk):
            if row.visible and bool(row.typed) != cur_prose:
                if idx > cur_start:
                    runs.append((cur_start, idx - cur_start, cur_prose))
                cur_prose = bool(row.typed)
                cur_start = idx
        if len(chunk) > cur_start:
            runs.append((cur_start, len(chunk) - cur_start, cur_prose))
        return runs

    def _native_batch_cap(self) -> int:
        """Most rows one handoff may write.

        Pinned, every row scrolls into the batch glide, which reaches back
        `MAX_BATCH_GLIDE` rows. Before the screen fills, rows land in place
        instead, so no more than the transcript rows that can be seen.
        """
        if self._editor_pinned():
            return smooth_scroll.MAX_BATCH_GLIDE
        size_rows = max(1, self.app.output.get_size().rows)
        if self._declared is not None:
            vis_cap = max(1, self._declared[0][0] - 1)
        else:
            vis_cap = max(1, size_rows - 4)
        return min(smooth_scroll.MAX_BATCH_GLIDE, vis_cap, size_rows)

    def _native_batch(self) -> int:
        """Queued rows to hand to the terminal now, mixed prose and code alike.

        Waits while the terminal's glide is too far behind to take a useful
        batch, rather than trickling a row or two at a time.
        """
        if not self.rows:
            return 0
        backlog = self._drain_native_backlog(monotonic())
        cap = self._native_batch_cap()
        room = min(cap, int(smooth_scroll.MAX_BATCH_GLIDE - backlog))
        if room <= 0:
            return 0
        total = len(self.rows)
        if total > room and room < min(16, max(1, cap // 2)):
            return 0
        return min(total, room)

    def _emit_native_commit(self, app) -> None:
        """Send the batch glide and reveals for the rows just committed.

        The rows end on the transcript's last row (`end_row`). Scrolled rows
        glide in on the terminal's conveyor; reveals may start above the
        region (negative rows) as far back as the glide reaches. In `rows`
        mode, scrolled rows get no reveal beyond a curtain over the rows that
        filled the space above the editor.
        """
        commit, self._native_commit = self._native_commit, None
        if commit is None or self._declared is None:
            return
        written, scrolled, runs = commit
        end_row = self._declared[0][0] - 2
        if end_row < 0:
            return
        reach = smooth_scroll.MAX_BATCH_GLIDE
        base_row = end_row - written + 1
        floor = 0
        if scrolled > 0:
            self._end_panel()
            backlog = min(self._drain_native_backlog(monotonic()) + scrolled, float(reach))
            self._native_backlog = backlog
            self._native_rate = smooth_scroll.batch_rate(backlog)
            flags = smooth_scroll.ADVANCE_BATCH | smooth_scroll.ADVANCE_FADE
            app.output.write_raw(smooth_scroll.advance(scrolled, flags=flags))
            floor = -reach
            if not self.typed:
                # `rows` mode: the glide and fade are the reveal, except for
                # rows that filled the space above the editor.
                in_place = written - scrolled
                runs = [(0, in_place, False)] if in_place > 0 else []
        for offset, length, prose in runs:
            start = base_row + offset
            end = min(start + length, end_row + 1)
            if end <= floor:
                continue
            start = max(floor, start)
            count = min(end - start, reach)
            if count > 0:
                flags = smooth_scroll.REVEAL_SWEEP if prose else smooth_scroll.REVEAL_CURTAIN
                app.output.write_raw(smooth_scroll.reveal(start, count, flags=flags))

    def _track_layout(self, app) -> None:
        top = layout_top_row(app)
        screen = app.renderer._last_screen
        pinned = self._editor_pinned(just_drawn=True)
        if top is not None and screen is not None and pinned:
            # Pinned, the layout fills the bottom ``screen.height`` rows. Not
            # `layout_top_row`: after a write that scrolled, it rests on the
            # handoff's guess, one row off until the cursor report lands, and
            # a bottom flipping in and out under the typing row jolts it.
            top = app.output.get_size().rows - screen.height + 1
        if top is not None and not app._running_in_terminal:
            self._drop_settled_regions(app)
            self._declare(top)
            self._emit_native_commit(app)
        else:
            self._native_commit = None
        self._glide_growth(app, pinned)

    def _glide_growth(self, app, pinned: bool) -> None:
        """Glide the transcript up when the live panel grows while pinned.

        A pinned layout has no filler rows to grow into, so a command or task
        row appearing scrolls the transcript up, which the terminal would show
        as a jump. Only growth from pinned to pinned counts: a layout with
        filler rows (or a height that only reflects a corrected cursor report)
        moves nothing on screen.
        """
        screen = app.renderer._last_screen
        handoff, self._handoff_render = self._handoff_render, False
        if screen is None or app.renderer._in_alternate_screen:
            self._last_layout = None
            self._last_spans = {}
            self._last_keys = {}
            return
        last, self._last_layout = self._last_layout, (screen.height, pinned)
        spans = {
            id(window): (screen.height - pos.ypos, screen.height - pos.ypos - pos.height + 1)
            for window, pos in screen.visible_windows_to_write_positions.items()
            if pos.height > 0
        }
        last_spans, self._last_spans = self._last_spans, spans
        keys = _row_keys(screen)
        last_keys, self._last_keys = self._last_keys, keys
        if handoff or last is None or self._declared is None:
            return
        grown = screen.height - last[0]
        if not (pinned and last[1] and grown > 0):
            # Nothing scrolled: rows may still have moved within the panel.
            self._glide_moves(app, screen.height, keys, last_keys, grown=grown)
            return
        app.output.write_raw(smooth_scroll.advance(grown))
        self._glide_panel(app, screen.height, grown, spans, last_spans)

    def _glide_moves(
        self,
        app,
        height: int,
        keys,
        last_keys,
        shaded: set[int] | frozenset[int] | None = None,
        grown: int = 0,
    ) -> None:
        """Glide live panel rows that moved up or down since the last render.

        ``shaded`` defaults to the last screen's `_shaded_rows`, worked out only
        once rows did move: it resolves a style per row, and this runs after
        nearly every render.

        A row leaving the panel drops the rows above it into its place, and
        one arriving while the screen has room lifts them. Rows are matched by
        text (`_row_keys`), counted up from the bottom, which the layout always
        reaches. The rows that moved by the most common distance glide by it,
        unless something between them changed or stayed: then it is not one
        block moving, and the rows land at once as before.
        """
        move = _block_move(keys, last_keys)
        if move is None:
            if grown:
                self._end_panel()
            return
        distance, low, high = move
        if shaded is None:
            shaded = _shaded_rows(app.renderer._last_screen, getattr(app, "_merged_style", None))
        rows = app.output.get_size().rows
        top, bottom = rows - high, rows - low  # 0-based screen rows, where they are now
        floor = rows - height + 2
        if distance > 0:
            bottom += distance  # what lifted them: rows that rise in below
            # Pull unkeyed shaded rows (blank top border, top gap) into an
            # upward glide so the uncovered top edge opens above the box.
            while (
                top > floor
                and (rows - top) in shaded
                and (rows - (top - 1)) in shaded
                and (rows - (top - 1)) not in keys
            ):
                top -= 1
        else:
            top += distance  # the rows they left, now empty
        # Never over the typing and hidden rows: what starts there comes in
        # from the region's top edge instead.
        top = max(top, floor)
        if bottom >= rows or bottom < top:
            if grown:
                self._end_panel()
            return
        # Ghostty fills the edge a glide uncovers (top when rising, bottom when
        # dropping) with the terminal's default background. If that edge lies
        # inside a shaded box, gliding paints a scrollback-colored stripe across
        # the box and splits it in two; snap instead.
        if (distance > 0 and (rows - top) in shaded and (rows - (top - 1)) in shaded) or (
            distance < 0 and (rows - bottom) in shaded and (rows - (bottom + 1)) in shaded
        ):
            self._end_panel()
            return
        self._glide_panel_region(app, top, bottom, distance)

    def _glide_panel(self, app, height: int, grown: int, spans, last_spans) -> None:
        """Glide the live panel's rows above the ones just added, and those rows in.

        Everything above the new rows moved up ``grown``; everything below
        them (the status line, the editor) stayed. The new rows end at the
        lowest window that is new or whose top rose by ``grown``. The panel
        region runs from under the transcript region's hidden row to there.
        """
        risen = [
            bottom
            for window, (top, bottom) in spans.items()
            if window not in last_spans or last_spans[window][0] + grown == top
        ]
        if not risen:
            return
        rows = app.output.get_size().rows
        last_row = rows - min(risen)
        first_row = rows - height + 2  # below the typing row and the hidden row
        if last_row < first_row:
            return
        self._glide_panel_region(app, first_row, last_row, grown)
