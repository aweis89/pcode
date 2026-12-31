"""`scripts/visuals_report.py` counts the visuals in saved answers."""

import importlib.util
from pathlib import Path

_path = Path(__file__).parent.parent / "scripts" / "visuals_report.py"
_spec = importlib.util.spec_from_file_location("visuals_report", _path)
report = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(report)


def test_finds_each_kind_of_visual(tmp_path):
    page = tmp_path / "a.html"
    page.write_text("<script>window.pcodeState = () => ({})</script>")
    assert report.visuals(f"![Try it](<{page}>)") == {"page", "settings"}
    assert report.visuals("```compare\nA: /x/a.html\nB: /x/b.html\n```") == {"compare", "pages"}
    assert report.visuals("```chart\nbar | a\n```\n\n![x](/a.png)") == {"chart", "image"}
    # Code that only talks of one, and pictures on the web.
    assert report.visuals("```python\n# ![x](/a.png)\n```\n![x](https://a.com/b.png)") == set()


def test_reads_the_last_text_of_each_turn(tmp_path):
    def line(kind, **fields):
        extra = "".join(f', "{key}": "{value}"' for key, value in fields.items())
        return f'{{"kind": "{kind}", "time": "2026-12-30T10:00:00+00:00"{extra}}}\n'

    (tmp_path / "transcript.jsonl").write_text(
        line("turn_started") + line("Message", markdown="Looking") + line("Message", markdown="One")
        + line("turn_started") + "not json\n" + line("Message", markdown="Two")
    )  # fmt: skip
    assert [answer for _, answer in report.answers(tmp_path)] == ["One", "Two"]
