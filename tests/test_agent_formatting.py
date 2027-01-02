"""Formatting guidance reaches the model alongside repository instructions."""

import re

from pydantic_ai.models.function import FunctionModel

from pcode import drawing_block
from pcode.agent import _FORMAT_INSTRUCTIONS, create_agent


def test_the_drawings_it_describes_are_ones_the_apps_draw():
    [listed] = re.findall(r"for what matters only: ([\w, ]+)\.", _FORMAT_INSTRUCTIONS)
    names = {*listed.split(", "), *re.findall(r"\{\{(\w+)\}\}", _FORMAT_INSTRUCTIONS)}
    assert names == drawing_block.COLOR_NAMES
    [example] = re.findall(r"```svg\n(.*?)```", _FORMAT_INSTRUCTIONS, re.DOTALL)
    drawing = drawing_block.parse(example)
    assert drawing and drawing.links == ["Clients → Relay: dials out", "Relay → Disk"]


def test_agent_receives_markdown_guidance_on_each_turn(tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    (tmp_path / "AGENTS.md").write_text("Repository-specific guidance marker")
    seen = []

    async def respond(messages, info):
        instructions = info.instructions
        assert "Assume a rich UI that renders Markdown, charts, images and video" in instructions
        assert "Link pages, issues and pull requests with descriptive text" in instructions
        assert "`path/to/file.py:42`" in instructions
        assert "(pcode://session/<session id>)" in instructions
        assert "fenced code blocks with a language tag" in instructions
        assert "inline backticks for identifiers and short commands" in instructions
        # Showing it well is each client's job, not something the model has to weigh.
        for client in ("terminal", "desktop app", "phone", "Pcode.app"):
            assert client not in _FORMAT_INSTRUCTIONS
        # When to make a visual, not only how to write one.
        assert (
            "before your first edit and after, cropped alike, shown in a `compare` fence"
            in instructions
        )
        assert "`Before: /abs/a.png | what to notice`" in instructions
        assert "Name states or options instead" in instructions
        assert "a user flow as one MP4" in instructions
        assert "Crop screenshots to their subject, with even margins" in instructions
        assert "never invented numbers, in a `chart` fence" in instructions
        assert "Answer single-fact lookups directly" in instructions
        assert "clarify what prose or tables" in instructions
        assert "never as ASCII art" in instructions
        assert "Prefer edit_file and write_file for file changes over shell tools." in instructions
        assert "GPT-6" not in instructions  # The rationale stays in the code comment.
        assert "Repository-specific guidance marker" in instructions
        seen.append(instructions)
        yield "Done"

    agent = create_agent("test", tmp_path)
    model = FunctionModel(stream_function=respond)
    first = agent.run_sync("Show a code example", model=model)
    agent.run_sync("Another example", model=model, message_history=first.all_messages())
    assert len(seen) == 2
