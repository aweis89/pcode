from io import StringIO

from rich.console import Console

from pcode.block import RULE
from pcode.markdown import Markdown


def test_horizontal_rule_is_solid_box_drawing_line():
    out = StringIO()
    Console(file=out, width=20, color_system=None).print(Markdown("above\n\n---\n\nbelow"))
    lines = out.getvalue().splitlines()
    assert RULE * 20 in lines
    assert not any(set(line) == {"-"} for line in lines)


def _hrefs(markup: str, **kwargs) -> list[str]:
    tokens = Markdown(markup, **kwargs).parsed
    children = [child for token in tokens for child in token.children or []]
    return [str(child.attrs["href"]) for child in children if child.type == "link_open"]


def test_bare_url_in_a_table_cell_links_the_whole_url_even_when_truncated():
    url = "https://example.com/projects/UHJvamVjdDo0/traces/6e8cd9552321891446b5a2c549a58f19"
    out = StringIO()
    console = Console(file=out, width=40, force_terminal=True, color_system="truecolor")
    console.print(Markdown(f"| When | Trace |\n|---|---|\n| Dec 1 | {url} |"))
    rendered = out.getvalue()
    link = f";{url}\x1b\\"
    assert link in rendered  # the OSC 8 link carries the full URL...
    assert url not in rendered.replace(link, "")  # ...though the visible cell is cut short


def test_bare_urls_link_without_trailing_punctuation():
    assert _hrefs("See https://x.io/a_(b). And (https://y.io/z), then file:///tmp/f.txt!") == [
        "https://x.io/a_(b)",
        "https://y.io/z",
        "file:///tmp/f.txt",
    ]


def test_bare_urls_drop_closing_brackets_and_emphasis_from_prose():
    assert _hrefs("[see https://a.io] _https://b.io_ ~~https://c.io~~ {https://d.io/{x}}") == [
        "https://a.io",
        "https://b.io",
        "https://c.io",
        "https://d.io/%7Bx%7D",
    ]


def test_bare_url_text_is_shown_as_written():
    tokens = Markdown("https://x.io/a%20b").parsed[1].children
    assert [t.content for t in tokens if t.type == "text"] == ["https://x.io/a%20b"]


def test_only_explicit_urls_are_linkified():
    assert _hrefs("`https://code.io` docs/operations.md example.com [t](https://l.io)") == [
        "https://l.io"
    ]


def test_bare_urls_stay_text_without_hyperlinks():
    assert _hrefs("see https://x.io", hyperlinks=False) == []
