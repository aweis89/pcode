"""Quote-styled submitted prompts.

Prompts typed by the user stay literal except for balanced single-line
inline `` `code` `` spans. Prompts authored by an agent (``source="side"``
from ``/btw`` or ``source="conductor"`` from Conductor) render as compact
Markdown under the same quote rail so headings, lists, blockquotes and
inline code read cleanly in scrollback. Job wake-ups and scheduled follow-ups
stay literal but get a header, so they never read as the user's message.
"""

from dataclasses import dataclass
from typing import ClassVar

from rich.console import Console, ConsoleOptions, JustifyMethod, RenderResult
from rich.markdown import Heading
from rich.segment import Segment
from rich.style import Style
from rich.text import Text

from pcode.markdown import Markdown
from pcode.prompt_source import source_kind
from pcode.row_marks import marking, row_mark
from pcode.smooth_scroll import MARK_TURN
from pcode.terminal_text import safe_text

MARKDOWN_PROMPT_SOURCES = frozenset({"side", "conductor"})
PROMPT_HEADERS = {
    "side": "From side thread",
    "conductor": "From Conductor",
    # A turn a finished background job started (`job_notices.WAKE_SOURCE`).
    "job": "Job finished",
    # One the user handing the GUI Sandbox's apps back did (`app_control.HANDBACK_SOURCE`).
    "handback": "App handed back",
    "schedule": "Scheduled follow-up",
}


class _LeftHeading(Heading):
    """Left-aligned Markdown heading so ``# Title`` sits cleanly behind the quote rail."""

    LEVEL_ALIGN: ClassVar[dict[str, JustifyMethod]] = {
        "h1": "left",
        "h2": "left",
        "h3": "left",
        "h4": "left",
        "h5": "left",
        "h6": "left",
    }


class _PromptMarkdown(Markdown):
    elements = {
        **Markdown.elements,
        "heading_open": _LeftHeading,
    }


def _find_closing_backticks(line: str, start: int, end: int, count: int) -> int:
    """Return the index of the next run of exactly ``count`` backticks in ``line[start:end]``."""
    i = start
    while i < end:
        idx = line.find("`", i, end)
        if idx == -1:
            return -1
        run_end = idx
        while run_end < end and line[run_end] == "`":
            run_end += 1
        if run_end - idx == count:
            return idx
        i = run_end
    return -1


def highlight_inline_backticks(text: str, base_style: str | Style, code_style: str | Style) -> Text:
    """Build literal ``Text`` with balanced single-line `` `code` `` spans styled.

    Triple-or-longer backtick runs (fenced code blocks) and unclosed or
    whitespace-only spans stay literal so pasted code and logs are never mangled.
    """
    result = Text()
    for line in text.splitlines(keepends=True):
        body_end = len(line)
        while body_end > 0 and line[body_end - 1] in ("\r", "\n"):
            body_end -= 1
        i = 0
        literal_start = 0
        while i < body_end:
            if line[i] != "`":
                i += 1
                continue
            run_end = i
            while run_end < body_end and line[run_end] == "`":
                run_end += 1
            count = run_end - i
            if count >= 3:
                i = run_end
                continue
            close = _find_closing_backticks(line, run_end, body_end, count)
            if close == -1:
                i = run_end
                continue
            inner = line[run_end:close]
            if not inner.strip():
                i = close + count
                continue
            if i > literal_start:
                result.append(line[literal_start:i], style=base_style)
            if len(inner) >= 2 and inner[0] == " " and inner[-1] == " " and inner.strip(" "):
                inner = inner[1:-1]
            result.append(inner, style=code_style)
            i = close + count
            literal_start = i
        if literal_start < len(line):
            result.append(line[literal_start:], style=base_style)
    return result


def _render_prompt_markdown(
    text: str, console: Console, inner: ConsoleOptions, code_theme: str
) -> list[list[Segment]]:
    markdown = _PromptMarkdown(safe_text(text), code_theme=code_theme)
    for token in markdown.parsed:
        for child in token.children or ():
            if child.type == "softbreak":
                child.type = "hardbreak"
    raw_lines = list(Segment.split_lines(console.render(markdown, inner)))
    lines: list[list[Segment]] = []
    pending_blank = False
    for line in raw_lines:
        if not any(
            segment.text.strip() or (segment.style and segment.style.bgcolor is not None)
            for segment in line
        ):
            pending_blank = bool(lines)
            continue
        if pending_blank:
            lines.append([])
        lines.append(line)
        pending_blank = False
    return lines


@dataclass(frozen=True)
class TaskPrompt:
    text: str
    source: str = ""
    code_theme: str = "monokai"

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        # Popups render prompts on a console that may carry no pcode theme.
        kind = source_kind(self.source)
        from_side = kind == "side"
        header = PROMPT_HEADERS.get(kind, "")
        rail_style = console.get_style("pcode.btw" if from_side else "pcode.accent", default="none")
        text_style = console.get_style("pcode.accent", default="none")
        code_style = console.get_style("markdown.code", default="none")
        # Leave room for a quote rail on every physical line, including wraps.
        # On one-column terminals prioritize the text rather than the decoration.
        prefix = "▌ " if options.max_width > 2 else ""
        inner = options.update(width=max(1, options.max_width - len(prefix)))
        yield from row_mark(MARK_TURN)
        if header:
            header_lines = console.render_lines(
                Text(header, style=rail_style),
                inner,
                pad=False,
            )
            for line in header_lines:
                yield Segment(prefix, rail_style)
                yield from line
                yield Segment.line()
        if kind in MARKDOWN_PROMPT_SOURCES:
            # The prompt is one stop: code quoted in it is not another.
            with marking(False):
                lines = _render_prompt_markdown(self.text, console, inner, self.code_theme)
        else:
            lines = console.render_lines(
                highlight_inline_backticks(self.text, text_style, code_style),
                inner,
                pad=False,
            )
        for line in lines:
            yield Segment(prefix, rail_style)
            yield from line
            yield Segment.line()
