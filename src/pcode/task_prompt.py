"""Literal, quote-styled submitted prompts."""

from dataclasses import dataclass

from rich.console import Console, ConsoleOptions, RenderResult
from rich.segment import Segment
from rich.text import Text


@dataclass(frozen=True)
class TaskPrompt:
    text: str
    source: str = ""

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        # Popups render prompts on a console that may carry no pcode theme.
        from_side = self.source == "side"
        rail_style = console.get_style("pcode.btw" if from_side else "pcode.accent", default="none")
        text_style = console.get_style("pcode.accent", default="none")
        # Leave room for a quote rail on every physical line, including wraps.
        # On one-column terminals prioritize the text rather than the decoration.
        prefix = "▌ " if options.max_width > 2 else ""
        inner = options.update(width=max(1, options.max_width - len(prefix)))
        if from_side:
            header_lines = console.render_lines(
                Text("From side thread", style=rail_style),
                inner,
                pad=False,
            )
            for line in header_lines:
                yield Segment(prefix, rail_style)
                yield from line
                yield Segment.line()
        lines = console.render_lines(
            Text(self.text, style=text_style),
            inner,
            pad=False,
        )
        for line in lines:
            yield Segment(prefix, rail_style)
            yield from line
            yield Segment.line()
