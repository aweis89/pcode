"""Copy a response, or one quote or code block out of it, to the clipboard.

The transcript draws a Markdown quote with a `▌` rail and hard-wraps it to the
terminal, so selecting it with the mouse picks up both. The source still has
the text as written: this pulls each top-level quote and fenced code block out
of it, for `/copy`'s rows (see `tree_ui.CopyBrowser`, which `SnippetMarkdown`
highlights them for) and for the small picker in `/tree`.
"""

import re
from collections.abc import Sequence
from dataclasses import dataclass, field, replace

from markdown_it import MarkdownIt
from prompt_toolkit.application import Application
from prompt_toolkit.document import Document
from prompt_toolkit.filters import Always
from prompt_toolkit.key_binding import KeyBindings
from prompt_toolkit.layout import HSplit, Layout
from prompt_toolkit.layout.dimension import Dimension
from rich.console import Group
from rich.markdown import CodeBlock

from pcode import svg_fence
from pcode.frame import Dialog, ScrollingTextArea
from pcode.markdown import BlockQuote, Markdown
from pcode.popup_hints import popup_bar
from pcode.popup_ui import (
    bind_list_paging,
    marked,
    popup_container,
    popup_mouse,
    popup_style,
)
from pcode.prefix_keys import PrefixKeys

_QUOTE_MARKER = re.compile(r"^[ \t]*> ?")
# The first line of a GitHub alert (`> [!NOTE]`), which names the callout and isn't its text.
# The app's `MarkdownCallout` drops it too.
_CALLOUT_MARKER = re.compile(
    r"\A {0,3}\[!(?:note|tip|important|warning|caution)\][ \t]*\n+", re.IGNORECASE
)
_ROW_WIDTH = 80
# Tables as the transcript renders them (`pcode.markdown`), so a table's rows
# are never mistaken for a paragraph's soft-wrapped lines.
_PARSER = MarkdownIt("commonmark").enable("table")
# The line breaks markdown-it counts in its token maps; `str.splitlines` also
# splits on form feeds and U+2028, which would shift every map after one.
_LINE_BREAK = re.compile(r"\r\n?|\n")


@dataclass(frozen=True)
class Answer:
    """A question and full answer, safe for display and copying."""

    prompt: str
    text: str
    # The turn's text blocks before `text`, whose quotes and code it also offers.
    earlier: tuple[str, ...] = ()
    # How many of `earlier` are progress notes (`TurnNode.notes`).
    notes: int = 0

    def __post_init__(self) -> None:
        from pcode.tool_display import literal

        object.__setattr__(self, "prompt", literal(self.prompt))
        object.__setattr__(self, "text", literal(self.text))
        object.__setattr__(self, "earlier", tuple(literal(block) for block in self.earlier))

    def snippets(self) -> "list[Snippet]":
        return turn_snippets(self.text, self.earlier, self.notes)


def answers(tree) -> list[Answer]:
    """Nonempty answers on the active branch, newest first, without compactions."""
    found = []
    for identity in reversed(tree.path(tree.active)):
        node = tree.nodes[identity]
        if node.kind != "compaction" and node.response.strip():
            answer = Answer(node.prompt, node.response, tuple(node.earlier), node.notes)
            if answer.text.strip():
                found.append(answer)
    return found


@dataclass(frozen=True)
class Snippet:
    kind: str  # "prompt", "response", "answer" (see `fuller_block`), "quote", or "code"
    text: str
    language: str = ""
    # Source lines [start, end) of a quote or code block, for `SnippetMarkdown`.
    lines: tuple[int, int] | None = field(default=None, compare=False)
    # Which of the turn's text blocks `lines` is in (see `turn_snippets`).
    block: int = field(default=0, compare=False)

    @property
    def label(self) -> str:
        if self.kind == "response":
            return "Whole response"
        if self.kind == "answer":
            return "Full answer"
        if self.language:
            return f"{self.kind.title()} ({self.language})"
        return self.kind.title()


def _unquote(lines: list[str]) -> str:
    # A lazy continuation line has no marker; it only loses its indentation.
    return "\n".join(
        _QUOTE_MARKER.sub("", line, count=1) if _QUOTE_MARKER.match(line) else line.lstrip()
        for line in lines
    ).strip("\n")


# Two trailing spaces, or a backslash that is not itself escaped.
_HARD_BREAK = re.compile(r"(  |(?<!\\)(?:\\\\)*\\)$")


def _unwrap(markdown: str) -> str:
    """``markdown`` with each paragraph's soft line breaks joined by spaces.

    Markdown draws a lone newline inside a paragraph as a space, so text
    copied as written would break where nothing on screen does: a model that
    wraps its prose at 80 columns would paste into Slack with those breaks.
    Hard breaks, blank lines, and code keep their lines. A paragraph inside a
    quote is joined too, its continuation lines losing their `>` markers.
    """
    lines = _LINE_BREAK.split(markdown.rstrip("\r\n"))
    depth = 0
    joined: dict[int, tuple[int, int]] = {}  # paragraph's first line -> its end, quote depth
    for token in _PARSER.parse(markdown):
        if token.type == "blockquote_open":
            depth += 1
        elif token.type == "blockquote_close":
            depth -= 1
        elif token.type == "paragraph_open" and token.map:
            joined[token.map[0]] = (token.map[1], depth)
    out: list[str] = []
    index = 0
    while index < len(lines):
        end, depth = joined.get(index, (index + 1, 0))
        markers = re.compile(rf"^(?:[ \t]*> ?){{0,{depth}}}")
        paragraph = lines[index:end]
        line = paragraph[0]
        for following in paragraph[1:]:
            if _HARD_BREAK.search(line):
                out.append(_HARD_BREAK.sub("", line).rstrip())
                line = following
            else:
                line = f"{line.rstrip()} {markers.sub('', following, count=1).lstrip()}"
        out.append(line)
        index = end
    return "\n".join(out)


def snippets(markdown: str) -> list[Snippet]:
    """The whole response, then each top-level quote and code block in order."""
    if not markdown.strip():
        return []
    found = [Snippet("response", _unwrap(markdown))]
    lines = _LINE_BREAK.split(markdown)
    depth = 0
    for token in svg_fence.final_tokens(_PARSER, markdown):
        if token.type == "blockquote_open":
            if depth == 0 and token.map:
                start, end = token.map
                # Its first line can open inside a list item, e.g. "2. > text":
                # with no enclosing quote, the first `>` is this quote's own.
                quoted = lines[start:end]
                if (marker := quoted[0].find(">")) > 0:
                    quoted[0] = quoted[0][marker:]
                if text := _unwrap(_CALLOUT_MARKER.sub("", _unquote(quoted), count=1)):
                    found.append(Snippet("quote", text, lines=(start, end)))
            depth += 1
        elif token.type == "blockquote_close":
            depth -= 1
        elif token.type == "fence" and depth == 0 and token.content.strip():
            language = token.info.split()[0] if token.info.strip() else ""
            # No trailing newline: pasted into a shell, it would run the command.
            text = token.content.rstrip("\n")
            found.append(Snippet("code", text, language, tuple(token.map) if token.map else None))
    return found


# Shorter than this, an earlier block is a progress note, not a write-up. The app
# applies the same rule (`SessionResults.isFuller`).
_FULLER_FLOOR = 600


def fuller_block(response: str, earlier: Sequence[str], notes: int = 0) -> int | None:
    """Index of the write-up in ``earlier`` that a short ``response`` only signs off.

    A late report from a job or a reviewer often ends a turn in "nothing else to
    change", under the answer it follows. The first ``notes`` blocks led into a
    tool call, so they are not candidates.
    """
    sizes = [
        len(block.encode(errors="replace")) if index >= notes else 0
        for index, block in enumerate(earlier)
    ]
    longest = max(sizes, default=0)
    if longest < _FULLER_FLOOR or longest <= 2 * len(response.encode(errors="replace")):
        return None
    return sizes.index(longest)


def turn_snippets(response: str, earlier: Sequence[str] = (), notes: int = 0) -> list[Snippet]:
    """A turn's last text block, then the quotes and code in all its blocks, oldest first.

    A turn that runs tools writes text between calls, and what the user wants
    to paste can sit in any of it (a draft answered mid-turn, say). The whole
    response stays the last block: that is the turn's answer. Each snippet's
    `block` indexes ``[*earlier, response]``.

    When that last block only signs off a longer answer above it, the answer is
    offered whole too, right after it.
    """
    found = snippets(response)
    if not found:
        return []
    fuller = fuller_block(response, earlier, notes)
    parts = (
        [Snippet("answer", snippets(earlier[fuller])[0].text, block=fuller)]
        if fuller is not None
        else []
    )
    parts += [
        replace(snippet, block=index)
        for index, block in enumerate(earlier)
        for snippet in snippets(block)[1:]
    ]
    last = [replace(snippet, block=len(earlier)) for snippet in found[1:]]
    return [replace(found[0], block=len(earlier)), *parts, *last]


class _Marked:
    """A Markdown element tagged with its snippet's pane mark, when it has one."""

    mark: str | None = None

    @classmethod
    def create(cls, markdown, token):
        element = super().create(markdown, token)
        element.mark = markdown.marks.get(tuple(token.map)) if token.map else None
        return element

    def __rich_console__(self, console, options):
        rendered = super().__rich_console__(console, options)
        if self.mark is None:
            yield from rendered
        else:
            yield marked(Group(*rendered), self.mark)


class _MarkedCodeBlock(_Marked, CodeBlock):
    pass


class _MarkedBlockQuote(_Marked, BlockQuote):
    pass


class SnippetMarkdown(Markdown):
    """Markdown whose quotes and code blocks carry their snippets' `marked` keys.

    ``marks`` maps a snippet's source lines to its key. Rich parses the same
    source as `snippets`, so a block's line map identifies the snippet.
    """

    elements = {
        **Markdown.elements,
        "fence": _MarkedCodeBlock,
        "blockquote_open": _MarkedBlockQuote,
    }

    def __init__(self, markup: str, marks: dict[tuple[int, int], str], **options) -> None:
        super().__init__(markup, **options)
        self.marks = marks


def last_response(tree) -> str:
    """The newest assistant text on the active branch, skipping compactions."""
    for identity in reversed(tree.path(tree.active)):
        node = tree.nodes[identity]
        if node.kind != "compaction" and node.response.strip():
            return node.response
    return ""


def snippet_row(snippet: Snippet) -> str:
    text = " ".join(snippet.text.split())
    row = f"{snippet.label}: {text}"
    return row if len(row) <= _ROW_WIDTH else row[: _ROW_WIDTH - 1] + "…"


class SnippetPicker:
    """A list of snippets; Enter picks one, Esc backs out.

    ``container`` and ``key_bindings`` let a popup host it as an overlay, which
    `/tree` does; ``snippet_dialog`` wraps it in an application of its own.
    """

    def __init__(self, choices: list[Snippet], on_pick, on_cancel, *, shortcuts=None) -> None:
        self.choices = choices
        self.on_pick = on_pick
        self.list = ScrollingTextArea(
            read_only=True,
            wrap_lines=False,
            scrollbar=True,
            width=Dimension(min=40, preferred=_ROW_WIDTH + 1),
            height=Dimension(min=1, preferred=len(choices)),
        )
        self.list.window.cursorline = Always()
        rows = [snippet_row(snippet) for snippet in choices]
        # Start on the first quote or block: it is why the picker opened.
        start = 1 if len(choices) > 1 else 0
        position = sum(len(row) + 1 for row in rows[:start])
        self.list.buffer.set_document(Document("\n".join(rows), position), bypass_readonly=True)
        keys = self.key_bindings = KeyBindings()
        bind_list_paging(keys, self.list, Always())

        @keys.add("enter", eager=True)
        def pick(event):
            on_pick(self.selected())

        @keys.add("escape", eager=True)
        @keys.add("c-c")
        def cancel(event):
            on_cancel()

        self.container = HSplit(
            [self.list],
            # Gated by the host's `PrefixKeys`, so a waiting leader owns Enter and Esc.
            key_bindings=shortcuts.gate(keys) if shortcuts else keys,
            modal=True,
        )

    def help(self) -> list[tuple[str, str]]:
        return [
            ("↑/↓", "Select snippet"),
            ("PgUp/PgDn", "Page"),
            ("Ctrl+U/D", "Half page"),
            ("Enter", "Copy selected snippet"),
            ("Esc / Ctrl+C", "Cancel"),
        ]

    def selected(self) -> Snippet:
        row = self.list.document.cursor_position_row
        return self.choices[min(row, len(self.choices) - 1)]


def snippet_dialog(choices: list[Snippet], *, input=None, output=None, style=None):
    """A popup application whose result is the picked snippet, or None."""
    app: Application
    shortcuts = PrefixKeys()

    picker = SnippetPicker(
        choices,
        on_pick=lambda snippet: app.exit(result=snippet),
        on_cancel=lambda: app.exit(result=None),
        shortcuts=shortcuts,
    )
    shortcuts.set_help(picker.help)
    dialog = Dialog(
        title="Copy",
        body=HSplit([picker.container, popup_bar(shortcuts, "copy", gap=True)]),
    )
    app = Application(
        layout=Layout(popup_container(dialog, shortcuts), focused_element=picker.list),
        key_bindings=shortcuts.key_bindings(KeyBindings()),
        full_screen=True,
        mouse_support=popup_mouse(shortcuts),
        input=input,
        output=output,
        style=popup_style(style),
    )
    return app
