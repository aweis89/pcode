"""A `compare` block lists what each picture shows and links its file in the terminal."""

import json
from pathlib import Path

import pytest
from rich.console import Console

from pcode import compare_block
from pcode.markdown import Markdown

# What the apps' parser (`ComparisonSpec.swift`) is tested against too.
CASES = json.loads((Path(__file__).parent / "data" / "compare_cases.json").read_text())["blocks"]


def _render(markup: str, **options) -> Console:
    console = Console(width=60, record=True, force_terminal=True, file=open("/dev/null", "w"))
    console.print(Markdown(markup, **options))
    return console


@pytest.mark.parametrize("case", CASES, ids=lambda case: case["name"])
def test_reads_what_the_apps_read(case):
    sides = compare_block.parse(case["code"])
    found = sides and [[side.label, side.path, side.description] for side in sides]
    assert found == case["sides"]


def test_prints_what_each_shows_and_links_its_file():
    block = "```compare\nview: slider\nBefore: /tmp/a b.png | Cut off\nAfter: /tmp/c.png\n```"
    text = _render(block).export_text(clear=False)
    assert "Before" in text and "Cut off" in text and "/tmp/a b.png" in text
    assert "view:" not in text and "|" not in text
    assert "file:///tmp/a%20b.png" in _render(block).export_text(styles=True)
    assert "file://" not in _render(block, hyperlinks=False).export_text(styles=True)


def test_what_is_not_one_stays_source():
    text = _render("```compare\nBefore: a.png\nAfter: b.png\n```").export_text()
    assert "Before: a.png" in text
