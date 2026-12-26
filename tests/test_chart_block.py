"""A fenced `chart` block prints its numbers as a table in the terminal."""

from rich.console import Console

from pcode import chart_block
from pcode.markdown import Markdown


def _render(markup: str) -> str:
    console = Console(width=80, record=True, file=open("/dev/null", "w"))
    console.print(Markdown(markup))
    return console.export_text()


def test_one_series_gets_bars():
    text = _render("```chart\nbar | p95 latency | ms\nroute, p95\ncheckout, 220\nsearch, 110\n```")
    assert "p95 latency · ms" in text
    checkout, search = (
        next(x for x in text.splitlines() if name in x) for name in ("checkout", "search")
    )
    assert checkout.count("█") == 2 * search.count("█") == chart_block.BAR_WIDTH


def test_more_series_are_columns():
    text = _render('```chart\nline\nday, before, after\n"Mon, early", 1, 2\nTue, , 3.5\n```')
    assert "Mon, early" in text and "3.5" in text and "█" not in text


def test_anything_else_stays_code():
    for body in (
        "bar | t | ms\nroute, p95\ncheckout, fast",
        "pie | t\na, b\nc, 1",
        "bar\na, b\nc, 1, 2",
        "bar\na, b\nc, inf\nd, 1e400",
    ):
        assert chart_block.parse(body) is None
        assert body.splitlines()[-1] in _render(f"```chart\n{body}\n```")
