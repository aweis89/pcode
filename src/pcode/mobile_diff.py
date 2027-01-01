"""One file's diff as a phone shows it: its lines, and the colors of the code in them.

A diff only has parts of a file, and one that begins inside a long string or comment can't be
told from code. So each line gets the colors it has in the whole file, in the version it is of:
a removed line in the old one, any other in the new one. Without that version (the edits a tool
made outside Git have none), they come from the lines around it.
"""

from __future__ import annotations

import re
import threading
import time
from collections import OrderedDict
from collections.abc import Callable
from dataclasses import dataclass
from typing import NamedTuple

from pcode import code_colors
from pcode.code_colors import Span
from pcode.edits import edit_text

# A minified line would make the whole of it as wide.
MAX_LINES = 1000
MAX_LINE = 400
MAX_PATCH = 128 * 1024
# The phone waits for the colors, so after this long no other whole file is read, and after
# that the rest stays plain.
_WHOLE_SECONDS = 0.8
_ALL_SECONDS = 2.0

_HUNK = re.compile(r"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")
_INDEX = re.compile(r"index ([0-9a-f]+)\.\.([0-9a-f]+)")
_SAID = ("Binary files ", "rename from ", "rename to ", "old mode ", "new mode ")


class Part(NamedTuple):
    """Git's output for some of it, or an edit's patch."""

    patch: str
    # A version of the whole file by what the patch calls it, if there is one to have.
    version: Callable[[str], str | None] | None = None


class Diff(NamedTuple):
    patch: str
    # Whether some was left out.
    cut: bool
    # Of each line of `patch`, as `code_colors.packed` has them.
    colors: list[list[int]]


@dataclass
class _Line:
    """A line of code in a hunk, without its `+`, `-` or space."""

    text: str
    mark: str
    hunk: int
    # The version it is in, and which line of that it is.
    part: Part
    blob: str
    number: int


def shown(name: str, parts: list[Part], cut: bool) -> Diff:
    """The hunks of `parts`, and what Git says of a file with none."""
    lines: list[str] = []
    code: dict[int, _Line] = {}
    size = old = new = old_at = new_at = hunk = 0
    blobs = "", ""
    # Each on its own: one can end in the middle of a hunk.
    for part, line in ((part, line) for part in parts for line in (None, *part.patch.split("\n"))):
        if line is None:
            old, new, blobs = 0, 0, ("", "")
            continue
        line = line.removesuffix("\r")
        source = None
        if old > 0 or new > 0:
            # By the hunk's own counts, so a removed `-- x` is not taken for a file's header.
            in_old, in_new = line[:1] in ("-", " ", ""), line[:1] in ("+", " ", "")
            old -= in_old
            new -= in_new
            if line.startswith("\\"):
                continue
            blob, number = (blobs[1], new_at) if in_new else (blobs[0], old_at)
            source = _Line(line[1:], line[:1] or " ", hunk, part, blob, number)
            old_at += in_old
            new_at += in_new
        elif header := _HUNK.match(line):
            old_at, old, new_at, new = (int(count or 1) for count in header.groups())
            hunk += 1
        elif line.startswith("Binary files "):
            line = "Binary file"
        elif index := _INDEX.match(line):
            blobs = index[1], index[2]
            continue
        elif not line.startswith(_SAID):
            continue
        line = edit_text(line)
        if len(line) > MAX_LINE:
            line = line[: MAX_LINE - 1] + "…"
        size += len(line.encode("utf-8", "replace")) + 1
        if len(lines) == MAX_LINES or size > MAX_PATCH:
            cut = True
            break
        if source is not None:
            code[len(lines)] = source
        lines.append(line)
    found = _colors(name, code)
    return Diff(
        "\n".join(lines), cut, [_packed(line, code.get(n), found) for n, line in enumerate(lines)]
    )


def _packed(shown_line: str, line: _Line | None, found: dict[int, list[Span]]) -> list[int]:
    """The colors of a line as it is shown: after its mark, with tabs expanded, and cut short."""
    if line is None or not (spans := found.get(id(line))):
        return []
    end = len(shown_line) - shown_line.endswith("…")
    # Where each character that shows is: the first is the mark, whose width a tab counts.
    places, text = [0], ""
    for character in line.mark + line.text[: 4 * MAX_LINE]:
        if len(text) >= end:
            break
        text += " " * (4 - len(text) % 4) if character == "\t" else edit_text(character)
        places.append(len(text))
    if text[:end] != shown_line[:end]:
        return []  # It had more taken out of it than single characters.
    placed: list[Span] = []
    for start, length, kind in spans:
        if start + 1 >= len(places):
            break
        first = places[start + 1]
        last = min(places[min(start + 1 + length, len(places) - 1)], end)
        if last > first:
            placed.append((first, last - first, kind))
    return code_colors.packed(shown_line, placed)


def _colors(name: str, code: dict[int, _Line]) -> dict[int, list[Span]]:
    """The spans of each line that has any, by the `id` of that line."""
    found: dict[int, list[Span]] = {}
    began = time.monotonic()

    def left() -> float:
        return began + _ALL_SECONDS - time.monotonic()

    versions: dict[str, _Version | None] = {}
    alone: dict[int, list[_Line]] = {}
    for line in code.values():
        if line.part.version is not None and line.blob.strip("0"):
            if line.blob not in versions:
                is_early = time.monotonic() < began + _WHOLE_SECONDS
                text = line.part.version(line.blob) if is_early else None
                versions[line.blob] = _read(name, text, left()) if text else None
            # The file can have changed since Git looked at it.
            if (whole := versions[line.blob]) and whole.has(line):
                found[id(line)] = whole.colors[line.number - 1]
                continue
        alone.setdefault(line.hunk, [])
    for line in code.values():
        if line.hunk in alone:
            alone[line.hunk].append(line)
    for lines in alone.values():
        # What was there and what is there now are read apart: together they are no code.
        for mark in "-", "+":
            side = [line for line in lines if line.mark in (mark, " ")]
            if not any(line.mark == mark or mark == "+" for line in side):
                continue
            # With less, a healthy process would be stopped for being slow.
            if left() < 0.1:
                return found
            colors = code_colors.lines(name, "\n".join(line.text for line in side), left())
            for line, spans in zip(side, colors, strict=False):
                if line.mark == mark or mark == "+":
                    found.setdefault(id(line), spans)
    return found


class _Version(NamedTuple):
    lines: list[str]
    colors: list[list[Span]]
    size: int

    def has(self, line: _Line) -> bool:
        at = line.number - 1
        return at < min(len(self.lines), len(self.colors)) and self.lines[at] == line.text


# Versions read lately: the next edit's diff has all but one of them again.
_read_lately: OrderedDict[tuple[str, int], _Version] = OrderedDict()
_reading = threading.Lock()
_KEPT = 24
# In characters. Their colors take several times as much.
_KEPT_TEXT = 2_000_000


def _read(name: str, text: str, timeout: float) -> _Version | None:
    key = name, hash(text)
    with _reading:
        if known := _read_lately.get(key):
            _read_lately.move_to_end(key)
            return known
    colors = code_colors.lines(name, text, timeout)
    if not any(colors):
        return None
    version = _Version([line.removesuffix("\r") for line in text.split("\n")], colors, len(text))
    with _reading:
        _read_lately[key] = version
        while len(_read_lately) > _KEPT or (
            len(_read_lately) > 1 and sum(v.size for v in _read_lately.values()) > _KEPT_TEXT
        ):
            _read_lately.popitem(last=False)
    return version
