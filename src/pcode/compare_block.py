"""A fenced `compare` block in the terminal: what each picture, clip or page shows, and where
it is.

The apps show the pictures themselves; `ComparisonSpec.swift` in `app/shared/Figures` holds the
full rules. Anything not in the format stays a code block.
"""

import os
from dataclasses import dataclass
from pathlib import Path

from rich.style import Style
from rich.table import Table
from rich.text import Text

PICTURES = {
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".avif", ".tiff", ".tif", ".bmp",
    ".svg",
}  # fmt: skip
CLIPS = {".mp4", ".m4v", ".mov"}
PAGES = {".html", ".htm"}
MAX_LABEL = 40


@dataclass(frozen=True)
class Side:
    label: str
    path: str
    description: str = ""


def _kind(path: str) -> str:
    suffix = os.path.splitext(path)[1].lower()
    kinds = {"clip": CLIPS, "picture": PICTURES, "page": PAGES}
    return next((kind for kind, suffixes in kinds.items() if suffix in suffixes), "")


def _path(text: str) -> str:
    """The file `text` names, if it is one a comparison can show."""
    path = text.strip().strip('<>" \t')
    return path if path.startswith(("/", "~/")) and "\0" not in path and _kind(path) else ""


def _side(line: str) -> Side | None:
    # A name may hold a colon too: `Option A: Cards: /tmp/a.html`.
    for colon, character in enumerate(line):
        label = line[:colon].strip()
        if len(label) > MAX_LABEL:
            return None
        if character == ":" and label and (side := _named(label, line[colon + 1 :])):
            return side
    return None


def _named(label: str, rest: str) -> Side | None:
    # A bar may also be in the file's own name.
    for index, character in enumerate(rest):
        if character == "|" and (path := _path(rest[:index])):
            return Side(label, path, rest[index + 1 :].strip())
    return Side(label, path) if (path := _path(rest)) else None


def parse(text: str) -> list[Side] | None:
    """`Label: /path | what it shows`, two lines or more. `view:` only matters to the apps."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    sides = [(line, _side(line)) for line in lines]
    views = [line for line, side in sides if side is None and line.lower().startswith("view:")]
    found = [side for _, side in sides if side is not None]
    if len(found) < 2 or len(views) > 1 or len(found) + len(views) != len(lines):
        return None
    return found if len({_kind(side.path) for side in found}) == 1 else None


def render(sides: list[Side], *, hyperlinks: bool = True) -> Table:
    table = Table.grid(padding=(0, 2))
    table.add_column(style="bold", no_wrap=True)
    table.add_column(overflow="fold")
    for side in sides:
        uri = Path(side.path).expanduser().as_uri() if hyperlinks else None
        file = Text(side.path, style=Style(dim=True, link=uri))
        told = Text(f"{side.description}\n") if side.description else Text()
        table.add_row(side.label, told + file)
    return table
