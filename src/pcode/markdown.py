"""Rich Markdown that also renders local ``file://`` links."""

import re
from dataclasses import dataclass

from markdown_it import MarkdownIt
from markdown_it.common.normalize_url import validateLink as _default_validate_link
from markdown_it.token import Token
from rich.console import Console, ConsoleOptions, JustifyMethod, RenderResult
from rich.markdown import BlockQuote as RichBlockQuote
from rich.markdown import CodeBlock, HorizontalRule
from rich.markdown import Markdown as RichMarkdown
from rich.rule import Rule
from rich.segment import Segment
from rich.style import Style
from rich.text import Text

from pcode import chart_block, compare_block, drawing_block, svg_fence
from pcode.block import RULE
from pcode.row_marks import row_mark
from pcode.smooth_scroll import MARK_BLOCK

_FILE_URL = re.compile(r"^file://", re.IGNORECASE)


def _validate_link(url: str) -> bool:
    if _FILE_URL.match(url.strip()):
        return True
    return _default_validate_link(url)


# A bare URL, up to whitespace or a character that rarely belongs in one.
_BARE_URL = re.compile(r"(?:https?|file)://[^\s<>\"'`]+", re.IGNORECASE)
# Prose punctuation, emphasis markers and a model's own ``…`` that end a URL.
_TRAILING_PUNCTUATION = ".,:;!?_~…"
_CLOSERS = {")": "(", "]": "[", "}": "{"}


@dataclass(frozen=True)
class _BareLink:
    url: str


class _SchemeLinkify:
    """The slice of linkify-it's API that markdown-it's inline linkify rule uses.

    Only explicit ``http(s)://`` and ``file://`` URLs become links. linkify-it's
    fuzzy matching would also link file names such as ``operations.md``, since
    ``.md`` is a real TLD.
    """

    def match_at_start(self, text: str) -> _BareLink | None:
        match = _BARE_URL.match(text)
        if not match:
            return None
        url = match.group().rstrip(_TRAILING_PUNCTUATION)
        # Keep a ``)`` that closes a ``(`` in the URL; drop one that closes prose.
        while url and (opener := _CLOSERS.get(url[-1])) and url.count(url[-1]) > url.count(opener):
            url = url[:-1].rstrip(_TRAILING_PUNCTUATION)
        return _BareLink(url) if "://" in url and not url.endswith("://") else None


def _parser(*, linkify: bool) -> MarkdownIt:
    parser = MarkdownIt(options_update={"linkify": linkify}).enable(["strikethrough", "table"])
    parser.validateLink = _validate_link  # type: ignore[method-assign]
    # Show a URL as written: decoding ``%20`` or punycode would make the visible
    # text, which a reader may copy, differ from the link it opens.
    parser.normalizeLinkText = lambda url: url  # type: ignore[method-assign]
    if linkify:
        # Only the inline rule: it anchors on ``://``, so it needs no fuzzy pretest.
        parser.inline.ruler.enable("linkify")
        parser.linkify = _SchemeLinkify()
    return parser


# Bare URLs become real links so a terminal can open one even when it wraps,
# say across the rows of a table cell, where its own URL detection sees only
# fragments. Without hyperlinks Rich would print each as ``url (url)``.
_PARSER = _parser(linkify=True)
_PLAIN_PARSER = _parser(linkify=False)


class _BlockCodeBlock(CodeBlock):
    """A code block whose first row is a reader-mode block mark (`pcode.row_marks`)."""

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        yield from row_mark(MARK_BLOCK)
        yield from super().__rich_console__(console, options)


class _Fence(_BlockCodeBlock):
    """A fenced block; a `chart` prints as a table, an `svg` as its words, a `compare` as a list."""

    hyperlinks = True

    @classmethod
    def create(cls, markdown: RichMarkdown, token: Token) -> "_Fence":
        fence = super().create(markdown, token)
        fence.hyperlinks = markdown.hyperlinks
        return fence

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        if self.lexer_name.lower() == "compare" and (sides := compare_block.parse(str(self.text))):
            yield from row_mark(MARK_BLOCK)
            yield compare_block.render(sides, hyperlinks=self.hyperlinks)
            return
        block = {"chart": chart_block, "svg": drawing_block}.get(self.lexer_name.lower())
        figure = block.parse(str(self.text)) if block else None
        if figure is None:
            yield from super().__rich_console__(console, options)
            return
        yield from row_mark(MARK_BLOCK)
        yield block.render(figure)


class _SolidHorizontalRule(HorizontalRule):
    """A ``---`` rule drawn with pcode's box-drawing `RULE`, not Rich's ASCII ``-``.

    An ASCII hyphen sits centred in its cell, so a row of them reads as dashed;
    box-drawing characters fill the cell and join into the same solid line
    pcode's own block separators use.
    """

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        yield Rule(style=console.get_style("markdown.hr", default="none"), characters=RULE)
        yield Text()


# Each kind of GitHub alert (`> [!NOTE]`) and the style of its title and bar. The apps read
# the same ones (`MarkdownCallout.swift`).
_CALLOUTS = {
    "note": "pcode.muted",
    "tip": "bold green",
    "important": "bold magenta",
    "warning": "bold yellow",
    "caution": "bold red",
}
_CALLOUT_MARKER = re.compile(rf"\[!({'|'.join(_CALLOUTS)})\]\s*", re.IGNORECASE)


def _mark_callouts(tokens: list[Token]) -> list[Token]:
    """`tokens`, moving each callout's marker from its text to its quote token's ``meta``.

    Only an outermost quote whose first line is nothing but the marker, with
    something under it, is a callout; any other keeps its text as written.
    """
    depth = 0
    dropped: set[int] = set()
    for index, token in enumerate(tokens):
        if token.type == "blockquote_close":
            depth -= 1
        if token.type != "blockquote_open":
            continue
        depth += 1
        if depth > 1 or tokens[index + 1].type != "paragraph_open":
            continue
        line = tokens[index + 2].children or []
        if not line or line[0].type != "text":
            continue
        if not (match := _CALLOUT_MARKER.fullmatch(line[0].content)):
            continue
        if len(line) == 1:
            if tokens[index + 4].type == "blockquote_close":
                continue
            # An empty paragraph would still take a row.
            dropped.update(range(index + 1, index + 4))
        elif line[1].type in ("softbreak", "hardbreak"):
            tokens[index + 2].children = line[2:]
        else:
            continue
        token.meta["callout"] = match[1].lower()
    return [token for index, token in enumerate(tokens) if index not in dropped]


class BlockQuote(RichBlockQuote):
    """A block quote; a callout has its name on top, and text in the answer's own style."""

    callout: str | None = None

    @classmethod
    def create(cls, markdown: RichMarkdown, token: Token) -> "BlockQuote":
        element = cls()
        element.callout = token.meta.get("callout")
        if element.callout:
            element.style_name = "none"
        return element

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        if self.callout is None:
            yield from super().__rich_console__(console, options)
            return
        style = console.get_style(_CALLOUTS[self.callout], default="none")
        bar = Segment("▌ ", style)
        yield bar
        yield Segment(self.callout.capitalize(), style + Style(bold=True))
        yield Segment.line()
        inner = options.update(width=options.max_width - 4)
        for line in console.render_lines(self.elements, inner, style=self.style):
            yield bar
            yield from line
            yield Segment.line()


class Markdown(RichMarkdown):
    """Rich Markdown that accepts ``file://`` URLs alongside ``http(s)://``."""

    elements = {
        **RichMarkdown.elements,
        "fence": _Fence,
        "code_block": _BlockCodeBlock,
        "hr": _SolidHorizontalRule,
        "blockquote_open": BlockQuote,
    }

    def __init__(
        self,
        markup: str,
        code_theme: str = "monokai",
        justify: JustifyMethod | None = None,
        style: str | Style = "none",
        hyperlinks: bool = True,
        inline_code_lexer: str | None = None,
        inline_code_theme: str | None = None,
        *,
        streaming: bool = False,
    ) -> None:
        self.markup = markup
        parser = _PARSER if hyperlinks else _PLAIN_PARSER
        tokens = parser.parse(markup) if streaming else svg_fence.final_tokens(parser, markup)
        self.parsed = _mark_callouts(tokens)
        self.code_theme = code_theme
        self.justify: JustifyMethod | None = justify
        self.style = style
        self.hyperlinks = hyperlinks
        self.inline_code_lexer = inline_code_lexer
        self.inline_code_theme = inline_code_theme or code_theme
