"""An `svg` block whose colours the apps fill in prints its words in the terminal."""

import json
from pathlib import Path

import pytest
from rich.console import Console

from pcode import drawing_block
from pcode.markdown import Markdown

# What the Mac and iPhone apps' parser (`ThemedDrawing.swift`) is tested against too.
CASES = json.loads((Path(__file__).parent / "data" / "drawing_cases.json").read_text())["blocks"]


def _render(markup: str) -> str:
    console = Console(width=60, record=True, file=open("/dev/null", "w"))
    console.print(Markdown(markup))
    return console.export_text()


@pytest.mark.parametrize("case", CASES, ids=lambda case: case["name"])
def test_reads_what_the_apps_read(case):
    drawing, expected = drawing_block.parse(case["code"]), case["drawing"]
    if expected is None:
        assert drawing is None
    else:
        assert drawing is not None
        assert drawing.title == (expected["title"] or "")
        assert drawing.words + drawing.links == expected["words"]


def test_prints_the_words_and_not_the_source():
    text = _render(f"```svg\n{CASES[0]['code']}\n```")
    assert "Relay" in text and "Mac to phone" in text and "<svg" not in text


def test_layout_tags_print_what_leads_where():
    text = _render(
        '```svg\n<svg><box id="a">Mac | runs it</box><box id="b">Relay</box>'
        '<arrow from="a" to="b">dials out</arrow></svg>\n```'
    )
    assert "Mac, runs it · Relay" in text and "Mac → Relay: dials out" in text


def test_plain_svg_stays_source():
    text = _render('```svg\n<svg viewBox="0 0 9 9"><text>Hi</text></svg>\n```')
    assert "<svg" in text
