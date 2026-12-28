"""An `svg` block that names its colours (`{{text}}`), in the terminal: the words in it.

Pcode.app and the iPhone app draw the same block; `ThemedDrawing.swift` in `app/shared/Figures`
holds the full rules. An SVG that names no colours is source to read, and stays a code block.
"""

import re
from dataclasses import dataclass
from xml.etree import ElementTree

from rich import box
from rich.panel import Panel
from rich.text import Text

COLOR_NAMES = {
    "text", "muted", "line", "card", "accent", "info", "success", "warning", "danger",
}  # fmt: skip
MAX_BYTES = 200_000


@dataclass(frozen=True)
class Drawing:
    title: str
    words: list[str]


def _said(element: ElementTree.Element) -> str:
    # Each `tspan` is a line of the same label.
    return " ".join(" ".join(element.itertext()).split())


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
    svg = re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL).strip()
    names = set(re.findall(r"\{\{(.*?)\}\}", svg))
    if not names or not names <= COLOR_NAMES or "<!DOCTYPE" in svg or "<!ENTITY" in svg:
        return None
    try:
        root = ElementTree.fromstring(svg)
    except ElementTree.ParseError:
        return None
    size = _size(root)
    if root.tag.rpartition("}")[2] != "svg" or not size or not all(20 <= n <= 4000 for n in size):
        return None
    title, words = "", []
    for element in root.iter():
        name = element.tag.rpartition("}")[2]
        if name == "text" and (said := _said(element)):
            words.append(said)
        elif name == "title" and not title and element in list(root):
            title = _said(element)
    return Drawing(title, words)


def render(drawing: Drawing) -> Panel:
    words = Text(" · ").join(Text(word) for word in drawing.words)
    return Panel(
        words if drawing.words else Text("No words in this drawing", style="dim"),
        title=Text(drawing.title or "Drawing", style="bold"),
        title_align="left",
        subtitle=Text("drawn in Pcode.app", style="dim"),
        subtitle_align="right",
        box=box.ROUNDED,
        border_style="dim",
    )
