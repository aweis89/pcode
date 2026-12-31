"""An `svg` block whose colours the apps fill in prints its words in the terminal."""

import json
from pathlib import Path

import pytest
from rich.console import Console

from pcode import drawing_block, svg_fence
from pcode.copy_ui import SnippetMarkdown, snippets
from pcode.markdown import Markdown
from pcode.mobile_files import shown_files
from pcode.ui import settled_lines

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


FENCES = json.loads((Path(__file__).parent / "data" / "drawing_cases.json").read_text())["fences"]


@pytest.mark.parametrize("case", FENCES, ids=lambda case: case["name"])
def test_recovers_only_final_unclosed_drawings(case):
    source = case["source"]
    tokens = Markdown(source, streaming=True).parsed
    end = svg_fence.missing_before(source.splitlines(), tokens)
    assert (end is not None) == case["recover"]
    if case["recover"]:
        assert settled_lines(source + "\n\n") == 0
        assert "<svg" not in _render(source) and "Keep going." in _render(source)


def test_recovered_copy_and_media_use_original_lines():
    svg = "<svg><box>Start</box></svg>"
    source = f"```svg\n{svg}\n\n### Next\n\n> Copy me\n\n![View](/tmp/a.png)"
    whole, drawing, quote = snippets(source)
    assert whole.text == source
    assert (drawing.text, drawing.lines) == (svg, (0, 2))
    assert (quote.text, quote.lines) == ("Copy me", (5, 6))
    rendered = SnippetMarkdown(source, {quote.lines: "quote"})
    assert [t.map for t in rendered.parsed if t.type == "blockquote_open"] == [[5, 6]]
    assert shown_files(source) == ["/tmp/a.png"]
    assert not shown_files(source + "\n```")
    assert not shown_files("\n".join("> " + line for line in source.splitlines()))
    for prefix in ("  ", "- "):
        example = prefix + source.replace("\n", "\n  ")
        assert Markdown(example).parsed == Markdown(example, streaming=True).parsed
