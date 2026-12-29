"""A fenced `chart` block prints its numbers as a table in the terminal."""

import json
from pathlib import Path

import pytest
from rich.console import Console

from pcode import chart_block
from pcode.markdown import Markdown

# What the Mac and iPhone apps' parser (`ChartSpec.swift`) is tested against too.
CASES = json.loads((Path(__file__).parent / "data" / "chart_cases.json").read_text())["blocks"]


@pytest.mark.parametrize("case", CASES, ids=lambda case: case["name"])
def test_reads_what_the_apps_read(case):
    chart = chart_block.parse(case["code"])
    if case.get("drawing_only"):
        # Nothing to draw, but still a table.
        assert chart is not None
    elif (expected := case["chart"]) is None:
        assert chart is None
    else:
        assert (chart.shape, chart.title, chart.unit) == (
            expected["shape"],
            expected["title"],
            expected["unit"],
        )
        assert chart.header == [expected["axis"], *(s["name"] for s in expected["series"])]
        assert chart.marks == [(m["at"], m["text"]) for m in expected.get("marks", [])]
        assert [row[0] for row in chart.rows] == expected["labels"]
        for column, series in enumerate(expected["series"], 1):
            values = [float(row[column]) if row[column] else None for row in chart.rows]
            assert values == series["values"]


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


def test_marks_are_named_under_the_table():
    text = _render("```chart\nline\nhour, rate\n13:00, 1\n14:00, 3\nmark: 14:00 | Deploy [v2]\n```")
    assert "14:00: Deploy [v2]" in text


def test_anything_else_stays_code():
    for body in (
        "bar | t | ms\nroute, p95\ncheckout, fast",
        "pie | t\na, b\nc, 1",
        "bar\na, b\nc, 1, 2",
        "bar\na, b\nc, inf\nd, 1e400",
    ):
        assert chart_block.parse(body) is None
        assert body.splitlines()[-1] in _render(f"```chart\n{body}\n```")
