"""`scripts/visual_prompts.py` tells which visuals an answer has."""

import importlib.util
import json
from pathlib import Path

_path = Path(__file__).parent.parent / "scripts" / "visual_prompts.py"
_spec = importlib.util.spec_from_file_location("visual_prompts", _path)
check = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check)


def score(*messages, visual="required", kinds=("svg",)):
    return check.assess({"visual": visual, "kinds": kinds}, list(messages))


def test_finds_each_kind_of_visual(tmp_path):
    page = tmp_path / "a.html"
    page.write_text("<script>window.pcodeState = () => ({})</script>")
    assert score(f"![Try it](<{page}>)")["found"] == ["page", "settings"]
    assert score(f"![Preview]({page.as_uri()})")["found"] == ["page", "settings"]
    assert score("```compare\nA: /x/a.html\nB: /x/b.html\n```")["found"] == ["compare", "pages"]
    assert score("```chart\nbar | a\n```\n\n![x](/a.png)")["found"] == ["chart", "image"]
    # Only prose images, not examples or remote URLs.
    assert not score("```python\n# ![x](/a.png)\n```\n![x](https://a.com/b.png)")["found"]


def test_optional_is_not_required_and_redundancy_needs_a_reader():
    drawing = "```svg\n<svg><box>One</box></svg>\n```"
    assert not score("Just text")["selection"]
    assert score("Just text", visual="optional")["selection"]
    result = score(drawing, visual="optional")
    assert result["selection"] and result["format"] == "valid"
    assert result["review"] == {"added_value": None, "redundant": None}
    assert not score(drawing, visual="optional", kinds=["chart"])["selection"]
    assert not score(drawing, visual="discouraged")["selection"]
    assert score("December", visual="discouraged")["selection"]


def test_format_is_independent_of_choice_and_message_boundaries(tmp_path):
    chart = "```chart\nbar | a | ms\nx, y\nb, 1\n```"
    drawing = "```svg\n<svg><row><box>A</box><box>B</box></row></svg>\n"
    assert score(chart, visual="discouraged")["format"] == "valid"
    assert score("```chart\nnothing\n```")["broken"] == ["chart"]
    assert score(drawing + "```\nWhat it shows")["format"] == "valid"
    result = score(drawing + "### Why", chart)
    assert result["selection"] and result["format"] == "recovered"
    assert result["found"] == ["chart", "svg"] and result["recovered"] == 1
    missing = tmp_path / "missing.png"
    result = score(drawing + f"\n![x]({missing})", visual="optional")
    assert result["found"] == ["image", "svg"] and not result["selection"]
    assert result["broken"] == [str(missing)] and result["recovered"] == 1
    assert score(drawing + "```python\nfoo\n```")["broken"] == ["svg"]
    assert score("````markdown\n" + chart + "\n````")["format"] == "none"
    assert score("```mermaid\nsequenceDiagram")["broken"] == ["mermaid"]
    page = tmp_path / "a.html"
    page.write_text("a")
    assert score(f"```compare\nA: {page}\nB: {tmp_path}/b.html\n```")["broken"] == [
        f"{tmp_path}/b.html"
    ]


def test_reads_all_a_session_showed(tmp_path):
    records = [
        {"kind": "Message", "markdown": "Three designs"},
        {"kind": "Message", "parent_call_id": "child", "markdown": "worker only"},
        {"kind": "ToolStarted", "name": "ask_user"},
        {"kind": "Message", "markdown": "Which one?"},
    ]
    (transcript := tmp_path / "transcript.jsonl").write_text("\n".join(map(json.dumps, records)))
    assert check.shown(transcript) == ["Three designs", "Which one?"]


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
    [kept] = check.keep_pages([answer], tmp_path / "kept")
    (tmp_path / "a" / "x.html").write_text("another model's")
    assert [Path(path).read_text() for path in check._PAGE.findall(kept)] == ["a", "b"]


def test_each_prompt_can_be_asked():
    prompts = json.loads((check.PROMPTS / "prompts.json").read_text())
    kinds = {"chart", "mermaid", "svg", "page", "pages", "settings"}
    assert len({prompt["id"] for prompt in prompts}) == len(prompts)
    for prompt in prompts:
        assert prompt["visual"] in {"required", "optional", "discouraged"}
        assert bool(prompt["kinds"]) == (prompt["visual"] != "discouraged")
        assert set(prompt["kinds"]) <= kinds
        assert "project" not in prompt or (check.PROMPTS / prompt["project"]).is_dir()
