"""An `svg` block that names its colours (`{{text}}`), in the terminal: the words in it.

Pcode.app and the iPhone app draw the same block; `ThemedDrawing.swift` in `app/shared/Figures`
holds the full rules. An SVG that names no colours is source to read, and stays a code block,
unless it is large and has several labels.
One written in layout tags is read by `drawing_tags.py`.
"""

import re
from dataclasses import dataclass, field
from xml.etree import ElementTree

from rich import box
from rich.panel import Panel
from rich.text import Text

from pcode import drawing_tags

COLOR_NAMES = {
    "text", "muted", "line", "card", "accent", "info", "success", "warning", "danger",
}  # fmt: skip
MAX_BYTES = 200_000


@dataclass(frozen=True)
class Drawing:
    title: str
    words: list[str]
    links: list[str] = field(default_factory=list)
    """What leads where, one to a line."""


def _name(element: ElementTree.Element) -> str:
    return element.tag.rpartition("}")[2]


def _said(element: ElementTree.Element) -> str:
    """A label's words. Each `tspan` is a word or a line of its own; a tooltip isn't in it."""
    parts = [element.text or ""]
    for child in element:
        if _name(child) not in {"title", "desc"}:
            parts.append(_said(child))
        parts.append(child.tail or "")
    return " ".join(" ".join(parts).split())


def _labels(element: ElementTree.Element) -> list[str]:
    if _name(element) == "text":
        return [_said(element)]
    if _name(element) in {"title", "desc"}:
        return []
    return [said for child in element for said in _labels(child)]


def _without_comments(text: str) -> str | None:
    """None if one is never closed."""
    first, *rest = text.split("<!--")
    kept = [first]
    for comment in rest:
        # A second `<!--` inside a comment is part of it, but nobody writes that.
        _, end, after = comment.partition("-->")
        if not end:
            return None
        kept.append(after)
    return "".join(kept).strip()


def _size(root: ElementTree.Element) -> list[float]:
    """Width and height, empty if it doesn't say: an app must know them before it draws."""
    try:
        view_box = [
            float(number) for number in re.split(r"[\s,]+", root.get("viewBox", "").strip())
        ]
        if len(view_box) == 4:
            return view_box[2:]
    except ValueError:
        pass
    try:
        return [float(root.get(name, "").removesuffix("px")) for name in ("width", "height")]
    except ValueError:
        return []


def parse(text: str) -> Drawing | None:
    if len(text.encode()) > MAX_BYTES:
        return None
    if drawing_tags.is_used(text):
        tags = drawing_tags.read(text)
        return tags and Drawing(tags.title, tags.words, tags.links)
    svg = _without_comments(text)
    if svg is None or "<!DOCTYPE" in svg or "<!ENTITY" in svg:
        return None
    names = set(re.findall(r"\{\{(\w{1,16})\}\}", svg))
    if not names <= COLOR_NAMES or "{{" in re.sub(r"\{\{\w{1,16}\}\}", "", svg):
        return None
    if "xlink:" in svg and "xmlns:xlink" not in svg:
        svg = svg.replace("<svg", '<svg xmlns:xlink="http://www.w3.org/1999/xlink"', 1)
    try:
        root = ElementTree.fromstring(svg)
        size = _size(root)
        if root.tag not in {"svg", "{http://www.w3.org/2000/svg}svg"} or not size:
            return None
        if not all(20 <= n <= 4000 for n in size):
            return None
        titles = [_said(child) for child in root if _name(child) == "title"]
        words = [said for said in _labels(root) if said]
        if not names and not (size[0] >= 300 and size[1] >= 100 and len(words) >= 3):
            return None
        return Drawing(next(filter(None, titles), ""), words)
    except ElementTree.ParseError, RecursionError:
        return None


def render(drawing: Drawing) -> Panel:
    words = Text(" · ").join(Text(word) for word in drawing.words)
    for link in drawing.links:
        words.append(f"\n{link}")
    return Panel(
        words if drawing.words else Text("No words in this drawing", style="dim"),
        title=Text(drawing.title or "Drawing", style="bold"),
        title_align="left",
        subtitle=Text("drawn in Pcode.app", style="dim"),
        subtitle_align="right",
        box=box.ROUNDED,
        border_style="dim",
    )
