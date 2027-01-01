import subprocess
import time
from pathlib import Path

import pytest

from pcode import code_colors, mobile_diff
from pcode.code_colors import KINDS, lines, packed, spans
from pcode.mobile_changes import _version
from pcode.mobile_diff import Part, shown


def words(name: str, text: str) -> list[tuple[str, str]]:
    return [(text[at : at + length], KINDS[kind]) for at, length, kind in spans(name, text)]


def colored(line: str, flat: list[int]) -> list[tuple[str, str]]:
    """What a phone makes of it."""
    data, at, found = line.encode("utf-16-le"), 0, []
    for gap, length, kind in zip(*[iter(flat)] * 3, strict=True):
        at += gap
        found.append((data[2 * at : 2 * (at + length)].decode("utf-16-le"), KINDS[kind]))
        at += length
    return found


def test_the_parts_of_some_code():
    found = words("a.py", "def go(a):\n    return 'x' + 1  # why\n")
    assert found == [
        ("def", "keyword"), ("go", "function"), ("return", "keyword"), ("'x'", "string"),
        ("1", "number"), ("# why", "comment"),
    ]  # fmt: skip


@pytest.mark.parametrize(
    "name",
    ["a.kt", "a.scala", "a.ex", "a.tf", "Dockerfile", "Makefile", "a.rb", "a.cs", "a.sql", "a.h",
     "a.tsx", "a.vue", "a.proto", "a.jsonc", "uv.lock", "a.plist", "go.mod", "src/a.php"],
)  # fmt: skip
def test_many_languages_are_known(name):
    assert code_colors._lexer_name(name)


def test_text_and_what_nobody_knows_stays_plain():
    for name in ("notes.txt", "LICENSE", "a.unheard"):
        assert spans(name, "def go(): return 1") == []
    assert spans("a.py", "") == []


def test_places_are_counted_as_swift_does():
    text = "😀 = '字😀'  # é"
    assert colored(text, packed(text, spans("a.py", text)))[0] == ("'字😀'", "string")


def test_each_line_has_its_part_of_a_long_string():
    assert lines("a.py", 'a = """x\n\n  y"""\nb = 1') == [
        [(4, 4, 1)],
        [],
        [(0, 6, 1)],
        [(4, 1, 3)],
    ]


def test_a_text_that_takes_forever_is_given_up_on(monkeypatch):
    painter = code_colors._Painter()
    monkeypatch.setattr(code_colors, "_painter", painter)
    assert spans("a.py", "x = 1")
    first = painter._process
    began = time.monotonic()
    assert spans("a.py", "x = 1\n" * 100_000, timeout=0.05) == []
    assert time.monotonic() - began < 3
    assert first.poll() is not None
    # And the next one has nothing to do with it, nor one after it ended by itself.
    assert spans("a.py", "x = 1")
    painter._process.kill()
    painter._process.wait()
    assert spans("a.py", "x = 1")
    painter._process.kill()


def git(folder: Path, *args: str) -> str:
    run = ["git", "-c", "user.name=a", "-c", "user.email=a@b", "-C", str(folder), *args]
    return subprocess.run(run, check=True, capture_output=True, text=True).stdout


OLD = '''a = 1


def go():
    """Say
    what for
    it is.

    if it is.
    """
    return 1
'''


@pytest.fixture
def changed(tmp_path):
    """A diff whose hunk is all inside a docstring, as Git has it and what its versions are."""
    git(tmp_path, "init", "-q")
    path = tmp_path / "a.py"
    path.write_text(OLD)
    git(tmp_path, "add", "-A")
    git(tmp_path, "commit", "-qm", "x")
    path.write_text(OLD.replace("it is.\n\n", "that is.\n\n"))
    patch = git(tmp_path, "diff", "--full-index", "-U1")
    return path, patch


def test_a_hunk_inside_a_long_string_is_one(changed):
    path, patch = changed
    found = shown("a.py", [Part(patch, lambda blob: _version(path.parent, path, blob))], False)
    rows = found.patch.split("\n")
    assert rows[1:] == ["     what for", "-    it is.", "+    that is.", " "]
    kinds = [colored(row, flat) for row, flat in zip(rows, found.colors, strict=True)]
    assert kinds == [
        [], [("    what for", "string")], [("    it is.", "string")],
        [("    that is.", "string")], [],
    ]  # fmt: skip
    # An edit Git knows nothing of is told from its own lines, where `for` and `is` are keywords.
    alone = shown("a.py", [Part(patch)], False)
    assert colored(rows[1], alone.colors[1]) == [("for", "keyword")]


def test_a_file_that_changed_since_is_not_taken_for_the_version(changed):
    path, patch = changed
    path.write_text("x\n" * 50)
    found = shown("a.py", [Part(patch, lambda blob: _version(path.parent, path, blob))], False)
    rows = found.patch.split("\n")
    assert colored(rows[2], found.colors[2]) == [("    it is.", "string")]  # Git still has it.
    assert colored(rows[3], found.colors[3]) == [("is", "keyword")]


def test_both_sides_of_an_edit_are_read_apart():
    patch = '@@ -1,2 +1,2 @@\n-a = """\n+a = 1\n return a'
    found = shown("a.py", [Part(patch)], False)
    assert colored(" return a", found.colors[3]) == [("return", "keyword")]
    assert colored('-a = """', found.colors[1]) == [('"""', "string")] or found.colors[1] == []


def test_tabs_and_lines_cut_short_keep_colors_in_place():
    patch = '@@ -0,0 +1,2 @@\n+\tif x { return 1 }\n+\ty := "' + "z" * 900 + '"'
    found = shown("a.go", [Part(patch)], False)
    first, second = found.patch.split("\n")[1:]
    assert first == "+   if x { return 1 }"
    words = [word for word, _ in colored(first, found.colors[1])]
    assert words == ["if", "return", "1"]
    [(text, kind)] = colored(second, found.colors[2])
    assert kind == "string" and text.startswith('"zz') and not text.endswith("…")


def test_coloring_stops_when_it_takes_long(changed, monkeypatch):
    path, patch = changed
    monkeypatch.setattr(mobile_diff, "_WHOLE_SECONDS", -1)
    asked = []
    found = shown("a.py", [Part(patch, lambda blob: asked.append(blob))], False)
    assert not asked and any(found.colors)


def test_versions_are_colored_once(changed, monkeypatch):
    path, patch = changed
    part = Part(patch, lambda blob: _version(path.parent, path, blob))
    first = shown("a.py", [part], False)
    monkeypatch.setattr(code_colors, "lines", lambda *_, **__: pytest.fail("colored again"))
    assert shown("a.py", [part], False) == first
