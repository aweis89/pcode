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
    return re.search(r"<(?:row|col|group|box|arrow)[\s>/]", text) is not None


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
        if tag in {"row", "col", "group", "box", "text"}:
            node = _Node(tag, id=_clean(values.get("id")), parent=self.node)
            if tag not in {"row", "col"}:  # A box is named inside it, but some write it here.
                names = (values.get(name) for name in ("title", "label", "name"))
                node.name = _clean(next((name for name in names if name is not None), ""))
            self.node.children.append(node)
            self.node = node
        elif tag == "arrow":
            ends = [
                re.split(r"[\s,]+", (values.get(end) or "").strip(" ,")) for end in ("from", "to")
            ]
            both = "both" in values and values["both"] not in {"false", "0"}
            self.arrows.append(_Arrow((ends[0], ends[1]), _clean(values.get("label")), both))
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
            self.title = said
        elif tag == "arrow":
            self.arrows[-1].label = said or self.arrows[-1].label
        else:
            if tag == "box":
                parts = [part for part in map(_clean, said.split("|")) if part]
                self.node.name, self.node.details = (parts or [self.node.name])[0], parts[1:]
            elif tag == "text":
                self.node.name = said or self.node.name
            if tag in {"box", "text"} and not self.node.name:
                raise _UnreadableError
            self.node = self.node.parent or self.root


def _whole(nodes: list[_Node]) -> list[_Node]:
    """Every box of a frame is the frame."""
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
    if len(text.encode()) > MAX_BYTES:
        return None
    reader = _Reader()
    try:
        reader.feed(text)
        reader.close()
    except _UnreadableError:
        return None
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
        starts, ends = (_whole([named[name] for name in end]) for end in arrow.ends)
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
