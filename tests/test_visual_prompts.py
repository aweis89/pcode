"""`scripts/visual_prompts.py` tells which visuals an answer has."""

import importlib.util
import json
from pathlib import Path

_path = Path(__file__).parent.parent / "scripts" / "visual_prompts.py"
_spec = importlib.util.spec_from_file_location("visual_prompts", _path)
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)


def test_finds_each_kind_of_visual(tmp_path):
    page = tmp_path / "a.html"
    page.write_text("<script>window.pcodeState = () => ({})</script>")
    assert check.visuals(f"![Try it](<{page}>)") == {"page", "settings"}
    assert check.visuals("```compare\nA: /x/a.html\nB: /x/b.html\n```") == {"compare", "pages"}
    assert check.visuals("```chart\nbar | a\n```\n\n![x](/a.png)") == {"chart", "image"}
    # Code that only talks of one, and pictures on the web.
    assert check.visuals("```python\n# ![x](/a.png)\n```\n![x](https://a.com/b.png)") == set()


def test_finds_what_the_apps_would_show_as_code(tmp_path):
    page = tmp_path / "a.html"
    page.write_text("a")
    assert check.unreadable("```chart\nbar | a | ms\nx, y\nb, 1\n```") == []
    assert check.unreadable("```chart\nnothing\n```") == ["chart"]
    drawing = "```svg\n<svg><row><box>A</box><box>B</box></row></svg>\n"
    assert check.unreadable(drawing + "```\nWhat it shows") == []
    assert check.unreadable(drawing + "What it shows") == ["svg"]
    assert check.unreadable(f"```compare\nA: {page}\nB: {tmp_path}/b.html\n```") == [
        f"{tmp_path}/b.html"
    ]


def test_reads_all_a_session_showed(tmp_path):
    records = [
        {"kind": "Message", "markdown": "Three designs"},
        {"kind": "ToolStarted", "name": "ask_user"},
        {"kind": "Message", "markdown": "Which one?"},
    ]
    (transcript := tmp_path / "transcript.jsonl").write_text("\n".join(map(json.dumps, records)))
    assert check.shown(transcript) == "Three designs\n\nWhich one?"


def test_a_session_gets_the_logins_and_nothing_else(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_PROFILE_ID", "someone")
    monkeypatch.setenv("PCODE_MCP_CONFIG", "/mine.json")
    monkeypatch.setenv("CLAUDE_CONFIG_DIR", "/login")
    env = check.environment(tmp_path)
    assert env["CLAUDE_CONFIG_DIR"] == "/login" and env["PCODE_CODEX_CREDENTIALS_FILE"]
    assert not {"PCODE_PROFILE_ID", "PCODE_MCP_CONFIG"} & env.keys()
    assert env["XDG_STATE_HOME"].startswith(str(tmp_path))
    assert json.loads((tmp_path / "config" / "preferences.json").read_text())["skill_dirs"] == ""


def test_pages_are_kept_with_the_answer(tmp_path):
    for name in "ab":
        (tmp_path / name).mkdir()
        (tmp_path / name / "x.html").write_text(name)
    answer = f"```compare\nA: {tmp_path}/a/x.html\nB: {tmp_path}/b/x.html\n```"
    kept = check.keep_pages(answer, tmp_path / "kept")
    (tmp_path / "a" / "x.html").write_text("another model's")
    assert [Path(path).read_text() for path in check._PAGE.findall(kept)] == ["a", "b"]


def test_each_prompt_can_be_asked():
    prompts = json.loads((check.PROMPTS / "prompts.json").read_text())
    kinds = {"chart", "mermaid", "svg", "page", "pages", "settings"}
    assert len({prompt["id"] for prompt in prompts}) == len(prompts)
    for prompt in prompts:
        assert set(prompt["wanted"]) <= kinds
        assert "project" not in prompt or (check.PROMPTS / prompt["project"]).is_dir()
