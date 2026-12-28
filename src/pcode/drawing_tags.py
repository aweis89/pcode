"""An `svg` block of layout tags (`<row>`, `<box>`, `<arrow>`), as words for the terminal.

The apps lay the same block out; `LayoutTags.swift` in `app/shared/Figures` holds the full
rules. A block with anything the apps can't place stays code in both.
"""

import re
from dataclasses import dataclass, field
from html.parser import HTMLParser

MAX_BYTES = 30_000
MAX_NODES = 60
MAX_ARROWS = 40
MAX_DEPTH = 12
_INLINE = {"b", "strong", "i", "em", "tspan", "code"}
_NAMES = ("title", "label", "name", "text")
_DETAILS = ("subtitle", "sub", "detail", "details", "description")
# Any other attribute may hold words nobody would see. These are places and looks.
_KNOWN = {
    *_NAMES, *_DETAILS,
    "id", "color", "from", "to", "dash", "dashed", "both", "bidirectional", "dir",
    "x", "y", "x1", "x2", "y1", "y2", "w", "h", "width", "height", "rx", "ry", "gap", "padding",
    "align", "justify", "class", "fill", "stroke", "stroke-width", "stroke-dasharray",
    "fill-opacity", "opacity", "style", "line", "font-size", "font-family", "font-weight",
    "text-anchor", "viewbox", "xmlns", "version", "role", "preserveaspectratio", "marker-end",
    "marker-start",
}  # fmt: skip


@dataclass(eq=False)
class _Node:
    kind: str
    id: str = ""
    name: str = ""
    details: list[str] = field(default_factory=list)
    children: list[_Node] = field(default_factory=list)
    parent: _Node | None = None

    def all(self) -> list[_Node]:
        return [self, *(node for child in self.children for node in child.all())]


@dataclass
class _Arrow:
    ends: tuple[list[str], list[str]]
    label: str
    both: bool


@dataclass(frozen=True)
class Tags:
    title: str
    words: list[str]
    links: list[str]


def is_used(text: str) -> bool:
    """Whether this is written in layout tags, well or badly."""
    # A comment may well talk about "the <row> of boxes".
    uncommented = re.sub(r"<!--.*?-->", "", text, flags=re.DOTALL)
    return re.search(r"<(?:row|col|group|box|arrow)[\s>/]", uncommented) is not None


def _clean(text: str | None) -> str:
    return " ".join((text or "").split())


class _UnreadableError(Exception):
    pass


class _Reader(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.root = self.node = _Node("col")
        self.arrows: list[_Arrow] = []
        self.title = ""
        self.open: list[str] = []
        self.said: str | None = None
        self.is_closed = False

    def handle_data(self, data: str) -> None:
        if self.said is not None:
            self.said += data
        elif data.strip():  # Shown nowhere, so it would be lost.
            raise _UnreadableError

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self.handle_starttag(tag, attrs)
        if tag != "br" and self.open and self.open[-1] == tag:
            self.handle_endtag(tag)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if self.is_closed or len(self.open) >= MAX_DEPTH or (tag == "svg") == bool(self.open):
            raise _UnreadableError
        if self.said is not None:
            if tag == "br":
                self.said += "|" if self.open[-1] == "box" else " "
            elif tag in _INLINE:
                self.open.append(tag)
            else:
                raise _UnreadableError
            return
        values = dict(attrs)
        if any(name not in _KNOWN and not name.startswith("xmlns:") for name in values):
            raise _UnreadableError
        names = [said for name in _NAMES if (said := _clean(values.get(name)))]
        details = [said for name in _DETAILS if (said := _clean(values.get(name)))]
        if tag == "title":
            is_free = not (self.title if self.node is self.root else self.node.name)
            if not is_free or self.node is not self.root and self.node.kind != "group":
                raise _UnreadableError
        elif tag in {"row", "col"} and names + details:  # No frame to write them on.
            raise _UnreadableError
        if tag in {"row", "col", "group", "box", "text"}:
            node = _Node(tag, id=_clean(values.get("id")), parent=self.node)
            if tag == "group":
                node.name = ": ".join(names + details)
            else:
                node.name, node.details = (names or [""])[0], names[1:] + details
            self.node.children.append(node)
            self.node = node
        elif tag == "arrow":
            ends = [
                re.split(r"[\s,]+", (values.get(end) or "").strip(" ,")) for end in ("from", "to")
            ]
            both = values.get("dir") == "both" or any(
                name in values and values[name] not in {"false", "0"}
                for name in ("both", "bidirectional")
            )
            self.arrows.append(_Arrow((ends[0], ends[1]), ", ".join(names + details), both))
        elif tag not in {"svg", "title"}:
            raise _UnreadableError
        if tag in {"box", "text", "arrow", "title"}:
            self.said = ""
        self.open.append(tag)

    def handle_endtag(self, tag: str) -> None:
        if not self.open or self.open.pop() != tag:
            raise _UnreadableError
        if tag in _INLINE:
            return
        said, self.said = _clean(self.said), None
        if tag == "svg":
            self.is_closed = True
        elif tag == "title":
            if self.node is self.root:
                self.title = said
            else:
                self.node.name = said
        elif tag == "arrow":
            self.arrows[-1].label = ", ".join(filter(None, [self.arrows[-1].label, said]))
        else:
            if tag == "box":
                parts = map(_clean, said.split("|"))
            else:
                parts = iter([said])
            if tag in {"box", "text"}:
                words = [part for part in [self.node.name, *parts, *self.node.details] if part]
                self.node.name, self.node.details = (words or [""])[0], words[1:]
            if tag in {"box", "text"} and not self.node.name:
                raise _UnreadableError
            self.node = self.node.parent or self.root


def _shown(nodes: list[_Node]) -> list[_Node]:
    """A row stands for its boxes, and every box of a frame is the frame."""
    nodes = [
        shown
        for node in nodes
        for shown in (
            [box for box in node.all() if box.kind == "box"]
            if node.kind in {"row", "col"}
            else [node]
        )
    ]
    if not nodes:
        raise _UnreadableError
    group = nodes[0].parent
    while group and group.kind != "group":
        group = group.parent
    if len(nodes) < 2 or not group:
        return nodes
    boxes = [node for node in group.all() if node.kind == "box"]
    return [group] if len(boxes) == len(nodes) and set(boxes) == set(nodes) else nodes


def _holds(outer: _Node, inner: _Node) -> bool:
    return outer is not inner and inner in outer.all()


def read(text: str) -> Tags | None:
    try:
        return _read(text)
    except _UnreadableError:
        return None


def _read(text: str) -> Tags | None:
    if len(text.encode()) > MAX_BYTES:
        return None
    reader = _Reader()
    reader.feed(text)
    reader.close()
    nodes = reader.root.all()
    named = {node.id: node for node in nodes if node.id}
    if (
        not reader.is_closed
        or len(nodes) > MAX_NODES
        or not any(node.kind == "box" for node in nodes)
        or len(named) < sum(1 for node in nodes if node.id)
        or not all(name in named for arrow in reader.arrows for end in arrow.ends for name in end)
    ):
        return None
    links = []
    for arrow in reader.arrows:
        starts, ends = (_shown([named[name] for name in end]) for end in arrow.ends)
        label = f": {arrow.label}" if arrow.label else ""
        for start in starts:
            for end in ends:
                if _holds(start, end) or _holds(end, start):
                    return None
                sign = "↔" if arrow.both else "→"
                links.append(f"{start.name or start.id} {sign} {end.name or end.id}{label}")
                label = ""
    if len(links) > MAX_ARROWS:
        return None
    words = [", ".join(filter(None, [node.name, *node.details])) for node in nodes]
    return Tags(reader.title, [said for said in words if said], links)
