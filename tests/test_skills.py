import asyncio
from io import StringIO
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console

from pcode import skills
from pcode.app import PreviewApp
from pcode.commands import SlashCompleter
from pcode.preferences import save_preferences
from pcode.runtime import Message, TextDelta
from pcode.skills import (
    ASSET_ROOTS,
    discover_skills,
    load_skill,
    skill_commands,
    skill_prompt,
)
from pcode.ui import create_prompt

BUNDLED = skills.BUNDLED


@pytest.fixture(autouse=True)
def no_bundled_skills(tmp_path, monkeypatch):
    """Tests count the skills they write; `BUNDLED` has the ones pcode comes with."""
    monkeypatch.setattr(skills, "BUNDLED", tmp_path / "no-bundled-skills")


def write_skill(workspace, root, name, body="Do the thing.", frontmatter=True):
    path = workspace / root / "skills" / name / "SKILL.md"
    path.parent.mkdir(parents=True, exist_ok=True)
    header = f"---\nname: {name}\ndescription: Handles {name}.\n---\n" if frontmatter else ""
    path.write_text(header + body)
    return path


def make_app(workspace, **kwargs):
    return PreviewApp(console=Console(file=StringIO()), workspace=workspace, **kwargs)


def test_asset_roots_match_harness_inventory():
    """The local scan avoids importing Harness on the startup path; keep it honest."""
    from pydantic_ai_harness.repo_context import RepoContext

    assert tuple(RepoContext.asset_roots) == ASSET_ROOTS


def test_bundled_skills_come_last_and_can_be_replaced(tmp_path, monkeypatch):
    monkeypatch.setattr(skills, "BUNDLED", BUNDLED)
    found = {skill.name: skill for skill in discover_skills(tmp_path, trusted=False)}
    assert found and all(skill.description for skill in found.values())
    assert found["design-system"].path == str(BUNDLED / "design-system" / "SKILL.md")
    skill, text = load_skill("/skill:design-system", tmp_path)
    assert "DESIGN.md" in skill_prompt(skill, text, "/skill:design-system", tmp_path)
    write_skill(tmp_path, ".claude", "design-system")
    mine = discover_skills(tmp_path, trusted=True)[0]
    assert mine.path == ".claude/skills/design-system/SKILL.md"


def test_discovery_reads_only_frontmatter(tmp_path):
    write_skill(tmp_path, ".claude", "cache-report", body="Secret body")
    (skill,) = discover_skills(tmp_path)
    assert skill.name == "cache-report"
    assert skill.path == ".claude/skills/cache-report/SKILL.md"
    assert skill.description == "Handles cache-report."
    assert "Secret body" not in repr(skill)


def test_user_skill_dir_is_searched_by_default(tmp_path, monkeypatch):
    home = tmp_path / "home"
    monkeypatch.setenv("HOME", str(home))
    path = home / ".agents" / "skills" / "review" / "SKILL.md"
    path.parent.mkdir(parents=True)
    path.write_text("---\ndescription: Handles review.\n---\n")
    workspace = tmp_path / "repo"
    workspace.mkdir()

    (skill,) = discover_skills(workspace)
    # Outside the workspace, the model needs the absolute path to read it.
    assert skill.path == str(path)
    assert skill.description == "Handles review."


def test_configured_dirs_replace_the_defaults(tmp_path):
    write_skill(tmp_path, ".agents", "ignored")
    extra = tmp_path / "team" / "skills" / "deploy"
    extra.mkdir(parents=True)
    (extra / "SKILL.md").write_text("Ship it.")
    save_preferences(skill_dirs="team/skills")

    skills = {skill.name: skill for skill in discover_skills(tmp_path)}
    # The asset roots are always scanned; only the configured list is replaced.
    assert sorted(skills) == ["deploy", "ignored"]
    assert skills["deploy"].path == "team/skills/deploy/SKILL.md"


def test_workspace_skills_shadow_user_skills(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    user = tmp_path / "home" / ".agents" / "skills" / "review"
    user.mkdir(parents=True)
    (user / "SKILL.md").write_text("User copy.")
    workspace = tmp_path / "repo"
    write_skill(workspace, ".claude", "review")

    (skill,) = discover_skills(workspace)
    assert skill.path == ".claude/skills/review/SKILL.md"


def test_empty_skill_dirs_keeps_only_the_asset_roots(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    user = tmp_path / "home" / ".agents" / "skills" / "review"
    user.mkdir(parents=True)
    (user / "SKILL.md").write_text("User copy.")
    save_preferences(skill_dirs="")

    assert discover_skills(tmp_path / "repo") == []


def test_discovery_without_frontmatter_and_across_roots(tmp_path):
    write_skill(tmp_path, ".claude", "shared", frontmatter=False)
    write_skill(tmp_path, ".agents", "shared")
    write_skill(tmp_path, ".agents", "other")
    skills = {skill.name: skill for skill in discover_skills(tmp_path)}
    assert sorted(skills) == ["other", "shared"]
    # Earlier roots win, so a duplicated name resolves the same way every launch.
    assert skills["shared"].path == ".claude/skills/shared/SKILL.md"
    assert skills["shared"].description == ""


def test_the_model_gets_the_instructions_their_folder_and_the_request(tmp_path):
    write_skill(tmp_path, ".claude", "review")
    (skill,) = discover_skills(tmp_path)
    typed = "/skill:review PR 12\nand 13"
    found, text = load_skill(typed, tmp_path)
    assert found == skill
    sent = skill_prompt(skill, text, typed, tmp_path)
    path = tmp_path / ".claude" / "skills" / "review"
    assert f"from {path / 'SKILL.md'}." in sent and f"start at {path}." in sent
    assert "Do the thing." in sent
    assert sent.endswith("\n\nPR 12\nand 13")
    assert skill_prompt(skill, text, "/skill:review", tmp_path).endswith("</skill>")
    for other in ("/skill:", "/skill:reviewer x", "use /skill:review", "hello"):
        assert load_skill(other, tmp_path) is None


@pytest.mark.parametrize(
    "style,expected,aliases",
    [
        ("prefix", "/skill:review", ()),
        ("bare", "/review", ("/skill:review",)),
        ("both", "/skill:review", ("/review",)),
        ("off", None, ()),
    ],
)
def test_command_naming_styles(tmp_path, style, expected, aliases):
    write_skill(tmp_path, ".claude", "review")
    commands = skill_commands(discover_skills(tmp_path), lambda *_: None, style)
    if expected is None:
        assert commands == []
        return
    assert commands[0].name == expected
    assert commands[0].aliases == aliases


def test_registered_commands_queue_a_prompt(tmp_path):
    write_skill(tmp_path, ".claude", "review")
    app = make_app(tmp_path, model="test:model")
    assert app.skill_command_names == ["/skill:review"]
    assert app.registry.find("/skill:review").description == "Handles review."
    assert app.handle("/skill:review PR 12") is False
    assert app.controller.skill_requested == "/skill:review PR 12"


def test_skill_command_requires_a_model(tmp_path):
    write_skill(tmp_path, ".claude", "review")
    app = make_app(tmp_path)
    app.handle("/skill:review")
    assert app.controller.skill_requested is None
    assert "requires a live model session" in app.transcript.console.file.getvalue()


def test_bare_style_never_shadows_a_builtin_command(tmp_path):
    write_skill(tmp_path, ".claude", "help")
    write_skill(tmp_path, ".claude", "review")
    save_preferences(skill_commands="both")
    app = make_app(tmp_path, model="test:model")
    assert app.registry.find("/help").description == "List commands and keyboard shortcuts"
    # The prefixed form still reaches a skill whose bare name was taken.
    assert app.registry.find("/skill:help") is not None
    assert app.registry.find("/review").name == "/skill:review"


def test_bare_style_drops_a_skill_named_like_a_command(tmp_path):
    write_skill(tmp_path, ".claude", "help")
    save_preferences(skill_commands="bare")
    app = make_app(tmp_path, model="test:model")
    assert app.skill_command_names == []
    assert app.registry.find("/help").description == "List commands and keyboard shortcuts"


def test_skill_commands_complete(tmp_path):
    write_skill(tmp_path, ".claude", "cache-report")
    app = make_app(tmp_path, model="test:model")
    completions = SlashCompleter(app.registry).get_completions(Document("/skill:"), CompleteEvent())
    assert [completion.text for completion in completions] == ["/skill:cache-report"]


def test_invoking_a_skill_command_sends_its_prompt(tmp_path):
    """The command path has to hand off to the prompt queue, like a typed message."""
    write_skill(tmp_path, ".claude", "review")

    async def run():
        calls = []
        answered = asyncio.Event()

        class Runtime:
            session = None
            recovery_blocked = ""

            async def stream(self, text):
                calls.append(text)
                yield TextDelta("ok")
                yield Message("ok")
                answered.set()

        app = PreviewApp(
            model="test:local",
            runtime=Runtime(),
            workspace=tmp_path,
            console=Console(file=StringIO(), color_system=None),
        )
        session = None

        with create_pipe_input() as pipe:

            def prompt(*args, **kwargs):
                nonlocal session
                session = create_prompt(*args, input=pipe, output=DummyOutput(), **kwargs)
                return session

            with patch("pcode.app.create_prompt", prompt):
                task = asyncio.create_task(app.run_async())
                try:
                    async with asyncio.timeout(5):
                        while session is None or not session.app.is_running:
                            await asyncio.sleep(0.01)
                        pipe.send_text("/skill:review PR 12\r")
                        await answered.wait()
                    pipe.send_text("/quit\r")
                    await asyncio.wait_for(task, 5)
                finally:
                    task.cancel()
        return calls

    (call,) = asyncio.run(run())
    assert call == "/skill:review PR 12"


def test_metadata_declares_the_mcp_servers_a_skill_needs(tmp_path):
    path = tmp_path / ".claude" / "skills" / "oncall" / "SKILL.md"
    path.parent.mkdir(parents=True)
    path.write_text(
        "---\n"
        "description: Claim on-call pay\n"
        "metadata:\n"
        "  short-description: Claim pay\n"
        "  pcode-mcp-servers: pagerduty, conduit pagerduty\n"
        "other:\n"
        "  pcode-mcp-servers: ignored-outside-metadata\n"
        "---\nBody\n"
    )
    (skill,) = discover_skills(tmp_path)
    assert skill.description == "Claim on-call pay"
    assert skill.mcp_servers == ("pagerduty", "conduit")
    write_skill(tmp_path, ".claude", "plain")
    assert {s.name: s.mcp_servers for s in discover_skills(tmp_path)}["plain"] == ()


def test_invoking_a_skill_enables_its_mcp_servers_before_the_prompt(tmp_path):
    import json

    from pcode.mcp import config_path

    config_path().parent.mkdir(parents=True, exist_ok=True)
    config_path().write_text(
        json.dumps({"mcpServers": {"pagerduty": {"url": "https://example.com/mcp"}}})
    )
    path = tmp_path / ".claude" / "skills" / "oncall" / "SKILL.md"
    path.parent.mkdir(parents=True)
    path.write_text("---\nmetadata:\n  pcode-mcp-servers: pagerduty unconfigured\n---\n")

    async def run():
        calls = []
        answered = asyncio.Event()

        class State:
            enabled: dict = {}

            async def enable(self, name, interactive=True, workspace=None):
                await asyncio.sleep(0.05)  # The prompt must wait for this.
                calls.append(f"enable {name}")
                self.enabled[name] = object()

            def unsandboxed_stdio_servers(self):  # Asked by a session host as it starts.
                return []

        class Runtime:
            session = None
            recovery_blocked = ""
            mcp = State()

            async def stream(self, text):
                calls.append(text)
                yield TextDelta("ok")
                yield Message("ok")
                answered.set()

        console = Console(file=StringIO(), color_system=None, width=200)
        app = PreviewApp(model="test:local", runtime=Runtime(), workspace=tmp_path, console=console)
        session = None

        with create_pipe_input() as pipe:

            def prompt(*args, **kwargs):
                nonlocal session
                session = create_prompt(*args, input=pipe, output=DummyOutput(), **kwargs)
                return session

            with patch("pcode.app.create_prompt", prompt):
                task = asyncio.create_task(app.run_async())
                try:
                    async with asyncio.timeout(5):
                        while session is None or not session.app.is_running:
                            await asyncio.sleep(0.01)
                        pipe.send_text("/skill:oncall\r")
                        await answered.wait()
                        # Already enabled now: a second run enables nothing.
                        answered.clear()
                        pipe.send_text("/skill:oncall\r")
                        await answered.wait()
                    pipe.send_text("/quit\r")
                    await asyncio.wait_for(task, 5)
                finally:
                    task.cancel()
        return calls, console.file.getvalue()

    calls, output = asyncio.run(run())
    assert calls == ["enable pagerduty", "/skill:oncall", "/skill:oncall"]
    assert "MCP 'pagerduty' enabled for the oncall skill." in output
    assert "asks for MCP unconfigured, not configured in" in output


def test_status_lists_skill_commands(tmp_path):
    write_skill(tmp_path, ".claude", "review")
    app = make_app(tmp_path, model="test:model")
    assert ("Skills", "/skill:review") in app.controller.overview.context()


def test_a_turn_sends_the_skill_but_keeps_the_prompt_as_typed(tmp_path):
    from pydantic_ai import Agent
    from pydantic_ai.messages import UserPromptPart
    from pydantic_ai.models.function import FunctionModel

    from pcode.agent import create_coder
    from pcode.live import AgentRuntime
    from pcode.sessions import SavedSession

    write_skill(tmp_path, ".claude", "review", body="Review ./shot.png carefully.")
    (tmp_path / "shot.png").write_bytes(b"not an image")
    requests = []

    async def script(messages, info):
        parts = messages[-1].parts
        requests.append([p.content for p in parts if isinstance(p, UserPromptPart)])
        yield "ok"

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=script), capabilities=[create_coder(tmp_path)]),
        session_factory=lambda: SavedSession.create("test:local", tmp_path, root=tmp_path / "s"),
    )
    rows, warnings = [], []
    runtime.tool_notice, runtime.warning_notice = rows.append, warnings.append
    pending = ["/skill:review the second"]
    runtime.take_steering = lambda: [pending.pop()] if pending and requests else []
    runtime.has_steering = lambda: bool(pending)

    async def run():
        for prompt in ("/skill:review the first", "carry on"):
            async for _ in runtime.stream(prompt):
                pass

    asyncio.run(run())
    sent = [text for request in requests for text in request if "<skill>" in text]
    assert [text.rsplit("\n", 1)[-1] for text in sent] == ["the first", "the second"]
    assert all("Review ./shot.png carefully." in text for text in sent)
    assert warnings == []  # An image the skill mentions is not one the user attached.

    # One expandable row each, live and in the journal, which keeps what was typed.
    assert [(row.name, row.detail) for row in rows] == [
        ("skill", "review · .claude/skills/review/SKILL.md")
    ] * 2
    assert "Review ./shot.png carefully." in rows[0].result
    records = list(runtime.session.transcript_records())
    assert [r["prompt"] for r in records if r["kind"] in ("turn_started", "steering")] == [
        "/skill:review the first",
        "carry on",
        "/skill:review the second",
    ]
    assert [r["name"] for r in records if r["kind"] == "ToolSummary"] == ["skill", "skill"]
    runtime.session.close()


def test_continuing_an_interrupted_skill_sends_its_text_without_a_second_row(tmp_path):
    from pcode.inspection import ToolArchive
    from pcode.live import interrupted_briefing
    from pcode.prompt_content import model_content

    write_skill(tmp_path, ".claude", "review", body="Review ./shot.png carefully.")
    (tmp_path / "shot.png").write_bytes(b"not an image")
    rows, warnings = [], []
    runtime = SimpleNamespace(
        prompts_reported=set(),
        session=None,
        inspections=ToolArchive(),
        context=SimpleNamespace(run_id="r1"),
        _workspace_dir=lambda: tmp_path,
        tool_notice=rows.append,
        warning_notice=warnings.append,
    )
    briefing = interrupted_briefing([], "/skill:review PR 12")
    sent = asyncio.run(model_content(runtime, briefing, None))
    assert sent.startswith("Your previous turn was interrupted")
    assert "Review ./shot.png carefully." in sent and sent.endswith("\n\nPR 12")
    assert (rows, warnings) == ([], [])

    # An unsaved session has no journal, so its inspector is told directly.
    asyncio.run(model_content(runtime, "/skill:review PR 12", None))
    assert len(rows) == len(runtime.inspections.calls) == 1
