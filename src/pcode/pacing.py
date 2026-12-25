"""How rendered rows roll out to scrollback: queued rows and the pacer that times them."""

import re
from dataclasses import dataclass
from functools import cached_property

from rich.markdown import Markdown as RichMarkdown

from pcode.markdown import Markdown
from pcode.thinking_markdown import ThinkingMarkdown

# Frames a paced backlog takes to drain, so a settled block rolls out row by
# row when small and lands within about a second however big it is.
PACED_DRAIN_FRAMES = 30
# Typed prose advances every TYPED_STEP_FRAMES frames (every frame: 30 a
# second). A step reveals TYPED_CHARS_PER_STEP characters (about 270 a second,
# a little under a model's own pace, so each line reads as it lands), sped up
# so a backlog types out within TYPED_DRAIN_STEPS steps (about two seconds).
TYPED_STEP_FRAMES = 1
TYPED_CHARS_PER_STEP = 9
TYPED_DRAIN_STEPS = 60

# Rich writes only SGR styles and OSC 8 hyperlinks. prompt_toolkit's ANSI parser
# knows SGR but would print an OSC's payload as text, so the live row drops them.
OSC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
ESCAPES = re.compile(OSC.pattern + r"|\x1b\[[0-?]*[ -/]*[@-~]")
# Blocks whose rows only make sense whole: typing them out character by
# character would show a half-drawn rule, table border, or code line.
UNTYPED_TOKENS = frozenset({"fence", "code_block", "table_open", "html_block", "hr"})


def typed_prose(objects: tuple) -> bool:
    """Whether a write is prose that reads well typed out rather than rolled in."""
    if not objects:
        return False
    for obj in objects:
        if isinstance(obj, RichMarkdown):
            tokens = obj.parsed
        elif isinstance(obj, ThinkingMarkdown):
            tokens = Markdown(obj.source).parsed
        else:
            return False
        if any(token.type in UNTYPED_TOKENS for token in tokens):
            return False
    return True


@dataclass
class QueuedRow:
    """One rendered row waiting for scrollback.

    ``visible`` counts what a reader sees, without escapes or the trailing
    padding Rich adds, so a blank row costs nothing to reveal. ``lead`` is its
    leading indentation, shown at once so a centred heading or indented list
    item does not spend frames typing spaces. Both are computed on first use:
    a replay queues every row but writes them all without asking.
    """

    text: str
    typed: bool = False
    # The reader-mode mark on this row (`smooth_scroll.MARK_*`), if any, and
    # whether to arm a park before it: the prompt of a turn just submitted.
    mark: int | None = None
    park: bool = False

    @cached_property
    def _plain(self) -> str:
        return ESCAPES.sub("", self.text).rstrip()

    @property
    def visible(self) -> int:
        return len(self._plain)

    @property
    def lead(self) -> int:
        return len(self._plain) - len(self._plain.lstrip())


@dataclass
class Pacer:
    """How fast queued rows come out, frame by frame; see ``advance``.

    The rates are fixed when rows arrive rather than recomputed as they
    leave, or the tail of a backlog would crawl. ``reset`` once it drains.
    """

    reveal_rate: int = 0
    type_rate: int = 0
    # Frames skipped since the last typing step; see TYPED_STEP_FRAMES.
    skipped: int = 0

    def reset(self) -> None:
        self.reveal_rate = self.type_rate = self.skipped = 0

    def advance(self, rows: list[QueuedRow], typed: int) -> tuple[int, int]:
        """One paced frame: whole rows now due, and characters shown of the next.

        ``typed`` is how much of ``rows[0]`` is already shown. Rows roll in one
        at a time and prose types out a few characters a step; both speed up so
        a backlog never falls far behind. Blank rows are free, so the gap
        between paragraphs does not stall the reveal, and so is a typed row's
        indentation.
        """
        self.reveal_rate = max(self.reveal_rate, -(-len(rows) // PACED_DRAIN_FRAMES))
        if typed and rows[0].typed and self.skipped < TYPED_STEP_FRAMES - 1:
            # Mid-row and between steps: nothing moves this frame.
            self.skipped += 1
            return 0, typed
        self.skipped = 0
        backlog = sum(row.visible for row in rows if row.typed) - typed
        self.type_rate = max(
            self.type_rate,
            TYPED_CHARS_PER_STEP,
            -(-backlog // TYPED_DRAIN_STEPS),
        )
        reveal, chars = self.reveal_rate, self.type_rate
        due = 0
        for row in rows:
            if row.typed:
                typed = max(typed, row.lead)
                if row.visible - typed > chars:
                    return due, typed + chars
                chars -= row.visible - typed
                typed = 0
            elif row.visible:
                if not reveal:
                    break
                reveal -= 1
            due += 1
        return due, 0


def split_rows(text: str) -> list[str]:
    """Split rendered output into rows, each keeping its newline.

    Only ``\\n`` ends a row; ``str.splitlines`` would also split on control
    characters that escape sequences never contain but text could.
    """
    rows = text.split("\n")
    last = rows.pop()
    result = [row + "\n" for row in rows]
    if last:
        result.append(last)
    return result
