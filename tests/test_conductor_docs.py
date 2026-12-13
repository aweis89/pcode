"""Conductor's bundled Pcode docs tools, `create_project`, and the escalation instructions."""

from __future__ import annotations

import subprocess
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.exceptions import ToolFailed

from pcode import pcode_docs, project_create
from pcode.conductor_tools import (
    CONDUCTOR_INSTRUCTIONS,
    PARENT_ONLY_TOOLS,
    PCODE_SOURCE_URL,
    WORKER_INSTRUCTIONS,
    WorkspaceControlCapability,
)
from pcode.pcode_docs import build_index

PARENT = SimpleNamespace(agent=SimpleNamespace(name="pcode-conductor"))
WORKER = SimpleNamespace(agent=SimpleNamespace(name="worker"))


@pytest.fixture
def docs_index(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    repo = tmp_path / "repo"
    (repo / "docs").mkdir(parents=True)
    (repo / "docs" / "configuration.md").write_text(
        "# Configuration\n\n## Conductor model\n\n"
        "Set `conductor_model` to pick Conductor's model.\n",
        encoding="utf-8",
    )
    guide = tmp_path / "extension_guide.md"
    guide.write_text("# Extensions\n\nDefine `setup(pcode)`.\n", encoding="utf-8")
    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
        include_cli_reference=False,
    )
    monkeypatch.setattr(pcode_docs, "default_index", lambda: index)
    return index


@pytest.fixture
def state_home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    return tmp_path


def _tools(cap: WorkspaceControlCapability):
    return cap.get_toolset().tools


def test_docs_tools_are_read_only_and_shared_with_workers() -> None:
    parent = set(_tools(WorkspaceControlCapability()))
    worker = set(_tools(WorkspaceControlCapability(is_worker=True)))
    assert {"search_pcode_docs", "read_pcode_docs", "create_project"} <= parent
    assert {"search_pcode_docs", "read_pcode_docs"} <= worker
    assert "create_project" not in worker
    assert "create_project" in PARENT_ONLY_TOOLS
    assert not {"search_pcode_docs", "read_pcode_docs"} & PARENT_ONLY_TOOLS


@pytest.mark.anyio
async def test_worker_prepare_tools_keeps_docs_and_hides_create_project() -> None:
    cap = WorkspaceControlCapability()
    defs = list(cap.get_toolset().tools.values())
    tool_defs = [tool.tool_def for tool in defs]
    visible = {td.name for td in await cap.prepare_tools(WORKER, tool_defs)}
    assert {"search_pcode_docs", "read_pcode_docs"} <= visible
    assert "create_project" not in visible


@pytest.mark.anyio
async def test_search_and_read_pcode_docs_use_the_bundled_index(docs_index) -> None:
    tools = _tools(WorkspaceControlCapability())
    hits = await tools["search_pcode_docs"].function(PARENT, query="conductor_model")
    assert "`docs/configuration.md#conductor-model`" in hits

    section = await tools["read_pcode_docs"].function(
        PARENT, path="docs/configuration.md#conductor-model"
    )
    assert "Set `conductor_model`" in section

    catalog = await tools["read_pcode_docs"].function(PARENT, path="")
    assert "Installed pcode version:" in catalog
    assert "`docs/configuration.md`" in catalog


@pytest.mark.anyio
async def test_read_pcode_docs_cannot_escape_the_index(docs_index, tmp_path: Path) -> None:
    secret = tmp_path / "secret.md"
    secret.write_text("# Secret\n\ntop-secret-value\n", encoding="utf-8")
    read = _tools(WorkspaceControlCapability())["read_pcode_docs"].function
    for path in (str(secret), "../secret.md", "../../../../etc/passwd", "/etc/hosts"):
        result = await read(PARENT, path=path)
        assert "not found" in result.lower()
        assert "top-secret-value" not in result


def test_instructions_prefer_docs_then_escalate_to_a_project_session() -> None:
    text = CONDUCTOR_INSTRUCTIONS
    docs_at = text.index("search_pcode_docs")
    assert docs_at < text.index("create_project", docs_at) < text.index("start_session` there")
    assert PCODE_SOURCE_URL in text
    assert "ask_host" in text
    assert "search_pcode_docs" in WORKER_INSTRUCTIONS


@pytest.mark.anyio
async def test_create_project_makes_a_directory_and_reuses_existing(state_home: Path) -> None:
    create = _tools(WorkspaceControlCapability())["create_project"].function
    target = state_home / "projects" / "scratch"
    made = await create(PARENT, path=str(target), init_git=False)
    assert made["ok"] is True and made["path"] == str(target)
    assert not made["already_existed"] and not made["registered"]
    assert target.is_dir()

    again = await create(PARENT, path=str(target), init_git=False)
    assert again["already_existed"] is True
    assert again["path"] == str(target)


@pytest.mark.anyio
@pytest.mark.parametrize(
    ("kwargs", "message"),
    [
        ({"path": "relative/dir"}, "absolute"),
        ({"path": "~"}, "home or root"),
        ({"path": "/"}, "home or root"),
        ({"path": "{state}/x", "git_url": "ext::sh -c touch% /tmp/pwned"}, "git_url"),
        ({"path": "{state}/x", "git_url": "file:///etc"}, "git_url"),
        ({"path": "{state}/x", "git_url": "--upload-pack=evil"}, "git_url"),
        ({"path": "{state}/x", "git_url": PCODE_SOURCE_URL, "ref": "--evil"}, "Invalid git ref"),
        ({"path": "{state}/x", "ref": "v1"}, "only applies when cloning"),
        ({"path": "{state}/state/pcode/conductor/sub"}, "state directory"),
    ],
)
async def test_create_project_rejects_unsafe_input(state_home: Path, kwargs, message) -> None:
    create = _tools(WorkspaceControlCapability())["create_project"].function
    resolved = {key: value.replace("{state}", str(state_home)) for key, value in kwargs.items()}
    with pytest.raises(ModelRetry, match=message):
        await create(PARENT, **resolved)


@pytest.mark.anyio
async def test_create_project_refuses_to_clone_into_a_non_empty_directory(
    state_home: Path,
) -> None:
    target = state_home / "busy"
    target.mkdir()
    (target / "file.txt").write_text("x", encoding="utf-8")
    create = _tools(WorkspaceControlCapability())["create_project"].function
    with pytest.raises(ModelRetry, match="not empty"):
        await create(PARENT, path=str(target), git_url=PCODE_SOURCE_URL)


@pytest.mark.anyio
async def test_create_project_is_parent_only(state_home: Path) -> None:
    create = _tools(WorkspaceControlCapability())["create_project"].function
    with pytest.raises(ToolFailed, match="only available to Conductor"):
        await create(WORKER, path=str(state_home / "x"))
    assert not (state_home / "x").exists()


@pytest.mark.anyio
async def test_create_project_clones_shallowly_with_safe_arguments(
    state_home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    calls: list[list[str]] = []

    def fake_run(argv, *, cwd=None, timeout, clone_target=None):
        calls.append(argv)
        assert project_create._git_env()["GIT_TERMINAL_PROMPT"] == "0"
        assert Path(argv[-1]).is_dir()
        return subprocess.CompletedProcess(argv, 0, "", "")

    monkeypatch.setattr(project_create, "_run", fake_run)
    target = state_home / "pcode-source"
    create = _tools(WorkspaceControlCapability())["create_project"].function
    result = await create(
        PARENT, path=str(target), git_url=PCODE_SOURCE_URL, ref="v0.1.12", shallow=True
    )

    assert result["ok"] is True
    assert result["cloned"] is True
    assert result["ref"] == "v0.1.12"
    command = calls[0]
    assert command[0] == "git"
    assert "protocol.ext.allow=never" in command
    assert command[command.index("--branch") + 1] == "v0.1.12"
    assert command[command.index("--depth") + 1] == "1"
    assert command[-3:] == ["--", PCODE_SOURCE_URL, str(target)]


@pytest.mark.anyio
async def test_create_project_cleans_up_after_a_failed_clone(state_home: Path) -> None:
    target = state_home / "unreachable"
    create = _tools(WorkspaceControlCapability())["create_project"].function
    # Port 1 on loopback refuses at once, so the real git fails without the network.
    with pytest.raises(ToolFailed, match="git clone failed"):
        await create(PARENT, path=str(target), git_url="https://127.0.0.1:1/nope.git")
    assert not target.exists()


def test_conductor_agent_exposes_docs_and_create_project(tmp_path: Path) -> None:
    from pcode.agent import create_agent
    from pcode.conductor_tools import load_conductor_extensions
    from pcode.ext import ExtensionUI

    ui = ExtensionUI(workspace_action=None)
    loaded = load_conductor_extensions(tmp_path, ui, session_dir=tmp_path)
    agent = create_agent(
        "test", tmp_path, loaded.capabilities, loaded.subagents, conductor_mode=True
    )
    names: set[str] = set()

    def collect(toolset) -> None:
        if isinstance(getattr(toolset, "tools", None), dict):
            names.update(toolset.tools)
        for child in getattr(toolset, "toolsets", ()):
            collect(child)
        if (wrapped := getattr(toolset, "wrapped", None)) is not None:
            collect(wrapped)

    for toolset in agent.toolsets:
        collect(toolset)
    assert {"search_pcode_docs", "read_pcode_docs", "create_project", "start_session"} <= names
    assert {"shell", "read_file"} <= names
    # Conductor gets the eager docs tools, not the coder's deferred loader; both
    # would register `search_pcode_docs`/`read_pcode_docs` and clash at run start.
    assert "load_capability" not in names
    from pcode.pcode_docs import PcodeDocs

    def walk(capability) -> list:
        children = getattr(capability, "capabilities", None) or ()
        wrapped = getattr(capability, "wrapped", None)
        return [capability, *(c for child in children for c in walk(child))] + (
            walk(wrapped) if wrapped is not None else []
        )

    found = [c for root in agent.root_capability.capabilities for c in walk(root)]
    assert found, "capability walk found nothing; update it for the Agent internals"
    assert not any(isinstance(c, PcodeDocs) for c in found)
