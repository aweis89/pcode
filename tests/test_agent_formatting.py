"""Formatting guidance reaches the model alongside repository instructions."""

from pydantic_ai.models.function import FunctionModel

from pcode.agent import create_agent


def test_agent_receives_markdown_guidance_on_each_turn(tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    (tmp_path / "AGENTS.md").write_text("Repository-specific guidance marker")
    seen = []

    async def respond(messages, info):
        instructions = info.instructions
        assert "Replies are rendered as Markdown." in instructions
        assert "Link pages, issues and pull requests with descriptive text" in instructions
        assert "`path/to/file.py:42`" in instructions
        assert "fenced code blocks with a language tag" in instructions
        assert "inline backticks for identifiers and short commands" in instructions
        # Showing it well is each client's job, not something the model has to weigh.
        assert not any(client in instructions for client in ("desktop app", "phone app"))
        # When to make a visual, not only how to write one.
        assert "before your first edit and after, shown in a `compare` fence" in instructions
        assert "never invented numbers, in a `chart` fence" in instructions
        assert "never ASCII art" in instructions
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
