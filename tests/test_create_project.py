"""Conductor's `create_project`: local init, clone, reuse, auth failures, and registration."""

from __future__ import annotations

import json
import subprocess
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai import ModelRetry
from pydantic_ai.exceptions import ToolFailed

from pcode import project_create, worktree
from pcode.conductor_tools import PARENT_ONLY_TOOLS, WorkspaceControlCapability
from pcode.preferences import save_preferences
from pcode.project_create import (
    CloneAuthError,
    ProjectError,
    create_project,
    redact,
    repo_name,
)

PARENT = SimpleNamespace(agent=SimpleNamespace(name="pcode-conductor"))
WORKER = SimpleNamespace(agent=SimpleNamespace(name="worker"))


def git(*args: str, cwd: Path | None = None) -> str:
    return subprocess.run(
        ["git", "-c", "user.email=t@example.com", "-c", "user.name=t", *args],
        cwd=cwd,
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()


@pytest.fixture
def remote(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> str:
    """An https:// URL with `main` and `feature` branches, served from a local repo.

    `file://` remotes are refused, so the URL is rewritten with `insteadOf`, the way a
    user's own git config would.
    """
    source = tmp_path / "src" / "demo"
    source.mkdir(parents=True)
    git("init", "-q", "-b", "main", cwd=source)
    (source / "README.md").write_text("main\n")
    git("add", ".", cwd=source)
    git("commit", "-q", "-m", "init", cwd=source)
    git("checkout", "-q", "-b", "feature", cwd=source)
    (source / "FEATURE").write_text("x\n")
    git("add", ".", cwd=source)
    git("commit", "-q", "-m", "feature", cwd=source)
    git("checkout", "-q", "main", cwd=source)
    url = "https://example.test/o/demo.git"
    monkeypatch.setenv("GIT_CONFIG_COUNT", "1")
    monkeypatch.setenv("GIT_CONFIG_KEY_0", f"url.{source.as_uri()}.insteadOf")
    monkeypatch.setenv("GIT_CONFIG_VALUE_0", url)
    return url


@pytest.fixture
def isolated(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "cfg"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    projects = tmp_path / "projects"
    save_preferences(default_projects_dir=str(projects))
    return projects


def test_repo_name_and_redaction() -> None:
    assert repo_name("git@github.com:o/repo.git") == "repo"
    assert repo_name("https://github.com/o/repo/") == "repo"
    assert repo_name("o/repo") == "repo"
    assert redact("https://user:tok@github.com/o/r") == "https://***@github.com/o/r"


def test_local_project_is_created_and_git_initialized(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for role in ("AUTHOR", "COMMITTER"):
        monkeypatch.setenv(f"GIT_{role}_NAME", "t")
        monkeypatch.setenv(f"GIT_{role}_EMAIL", "t@example.com")
    result = create_project(name="fresh", projects_dir=str(tmp_path / "p"))
    target = tmp_path / "p" / "fresh"
    assert result.path == str(target)
    assert result.git_initialized and not result.cloned and not result.already_existed
    assert (target / ".git").is_dir()
    assert git("log", "--format=%s", cwd=target) == "Initial commit"
    assert worktree.can_branch(target)

    plain = create_project(path=str(tmp_path / "plain"), init_git=False)
    assert plain.name == "plain" and not plain.git_initialized
    assert not (tmp_path / "plain" / ".git").exists()


def test_init_project_sets_up_git_without_committing_files(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    for role in ("AUTHOR", "COMMITTER"):
        monkeypatch.setenv(f"GIT_{role}_NAME", "t")
        monkeypatch.setenv(f"GIT_{role}_EMAIL", "t@example.com")
    new = tmp_path / "new"
    assert project_create.main([str(new)]) == 0
    assert json.loads(capsys.readouterr().out)["path"] == str(new)
    assert worktree.can_branch(new)

    unborn = tmp_path / "unborn"
    git("init", "-q", str(unborn))
    (unborn / ".worktrees").mkdir()
    assert not project_create.init_project(str(unborn)).note
    assert worktree.can_branch(unborn)
    project_create.init_project(str(unborn))
    assert git("rev-list", "--count", "HEAD", cwd=unborn) == "1"

    files = tmp_path / "files"
    files.mkdir()
    (files / "notes.txt").write_text("hi")
    assert "once you commit" in project_create.init_project(str(files)).note
    assert (files / ".git").is_dir() and not worktree.can_branch(files)

    git("add", "notes.txt", cwd=files)
    (files / "notes.txt").unlink()
    assert "once you commit" in project_create.init_project(str(files)).note
    (files / "notes.txt").write_text("hi")

    nested = project_create.init_project(str(new / "sub"))
    assert not nested.git_initialized and not (new / "sub" / ".git").exists()
    assert "no commits yet" in project_create.init_project(str(files / "sub")).note

    assert project_create.main([str(files / "notes.txt")]) == 1
    assert "not a directory" in capsys.readouterr().err


def test_project_without_a_git_identity_is_still_created(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    for name in ("GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"):
        monkeypatch.setenv(name, "")
    result = create_project(path=str(tmp_path / "anonymous"))
    assert result.git_initialized and "first commit failed" in result.note


def test_existing_local_directory_is_reused_untouched(tmp_path: Path) -> None:
    existing = tmp_path / "keep"
    existing.mkdir()
    (existing / "notes.txt").write_text("hi")
    result = create_project(path=str(existing))
    assert result.already_existed and not result.git_initialized
    assert not (existing / ".git").exists()
    assert (existing / "notes.txt").read_text() == "hi"


def test_clone_with_branch_and_reuse_of_same_remote(tmp_path: Path, remote: str) -> None:
    projects = str(tmp_path / "p")
    result = create_project(git_url=remote, ref="feature", projects_dir=projects)
    target = tmp_path / "p" / "demo"
    assert result.cloned and result.name == "demo" and result.ref == "feature"
    assert git("rev-parse", "--abbrev-ref", "HEAD", cwd=target) == "feature"
    assert (target / "FEATURE").exists()

    again = create_project(git_url=remote.removesuffix(".git"), projects_dir=projects)
    assert again.already_existed and not again.cloned


def test_shallow_clone_fetches_one_commit(tmp_path: Path, remote: str) -> None:
    result = create_project(git_url=remote, path=str(tmp_path / "s"), shallow=True)
    assert result.cloned
    assert git("rev-list", "--count", "HEAD", cwd=tmp_path / "s") == "1"


def test_existing_directory_with_other_content_is_refused(tmp_path: Path, remote: str) -> None:
    other = tmp_path / "p" / "demo"
    other.mkdir(parents=True)
    (other / "file").write_text("x")
    with pytest.raises(ProjectError, match="not empty and is not a git clone"):
        create_project(git_url=remote, projects_dir=str(tmp_path / "p"))

    git("init", "-q", cwd=other)
    git("remote", "add", "origin", "https://example.com/else/demo.git", cwd=other)
    with pytest.raises(ProjectError, match="already exists as a clone of"):
        create_project(git_url=remote, projects_dir=str(tmp_path / "p"))


@pytest.mark.parametrize(
    "kwargs, message",
    [
        ({}, "Provide a git_url"),
        ({"name": "a/b"}, "Invalid project name"),
        ({"path": "rel/dir"}, "Relative project path"),
        ({"name": "x", "ref": "main"}, "ref only applies"),
        ({"git_url": "--upload-pack=evil"}, "Invalid git_url"),
        ({"git_url": "ext::sh -c touch% /tmp/pwned"}, "Invalid git_url"),
        ({"git_url": "file:///etc"}, "Invalid git_url"),
        ({"git_url": "/some/local/repo"}, "Invalid git_url"),
        ({"git_url": "o/r", "ref": "--evil"}, "Invalid git ref"),
    ],
)
def test_invalid_requests(tmp_path: Path, kwargs: dict, message: str) -> None:
    with pytest.raises(ProjectError, match=message):
        create_project(projects_dir=str(tmp_path), **kwargs)


def test_home_and_forbidden_directories_are_refused(tmp_path: Path) -> None:
    with pytest.raises(ProjectError, match="home or root"):
        create_project(path=str(Path.home()))
    with pytest.raises(ProjectError, match="Cannot create a project inside"):
        create_project(path=str(tmp_path / "state" / "x"), forbidden=(tmp_path / "state",))


def test_clone_losing_target_race_preserves_other_creators_files(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    target = tmp_path / "race"
    marker = target / "mine"
    mkdir = Path.mkdir

    def competing_mkdir(path, *args, **kwargs):
        if path == target:
            mkdir(target)
            marker.write_text("keep")
        return mkdir(path, *args, **kwargs)

    monkeypatch.setattr(Path, "mkdir", competing_mkdir)
    monkeypatch.setattr(project_create, "_run", lambda *a, **kw: pytest.fail("unexpected clone"))
    with pytest.raises(ProjectError, match="retry"):
        create_project(git_url="https://example.com/o/r.git", path=str(target))
    assert marker.read_text() == "keep"


@pytest.mark.parametrize("command", [None, "ssh -i custom-key -o IdentitiesOnly=yes"])
def test_git_env_prevents_ssh_prompts(monkeypatch: pytest.MonkeyPatch, command: str | None) -> None:
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", "/dev/null")
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.delenv("GIT_SSH", raising=False)
    if command is None:
        monkeypatch.delenv("GIT_SSH_COMMAND", raising=False)
    else:
        monkeypatch.setenv("GIT_SSH_COMMAND", command)
    assert project_create._git_env()["GIT_SSH_COMMAND"] == f"{command or 'ssh'} -o BatchMode=yes"


def test_clone_keeps_command_scope_ssh_override(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("GIT_SSH_COMMAND", raising=False)
    monkeypatch.setenv("GIT_CONFIG_COUNT", "1")
    monkeypatch.setenv("GIT_CONFIG_KEY_0", "core.sshCommand")
    monkeypatch.setenv("GIT_CONFIG_VALUE_0", "ssh -i override")
    assert (
        project_create._git_env(tmp_path)["GIT_SSH_COMMAND"] == "ssh -i override -o BatchMode=yes"
    )


@pytest.mark.parametrize("conditional", [False, True])
def test_clone_preserves_git_ssh_precedence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, conditional: bool
) -> None:
    target = tmp_path / "my project"
    config = tmp_path / "gitconfig"
    wrapper = tmp_path / "my ssh"
    wrapper.write_text('#!/bin/sh\necho "received: $*" >&2\nexit 1\n')
    wrapper.chmod(0o755)
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(config))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")
    monkeypatch.delenv("GIT_SSH_COMMAND", raising=False)
    monkeypatch.setenv("GIT_SSH", str(wrapper))
    monkeypatch.setenv("GIT_SSH_VARIANT", "ssh")
    if conditional:
        config.write_text(f'[includeIf "gitdir:{target.resolve()}/"]\npath = identity\n')
        (tmp_path / "identity").write_text(f"[core]\nsshCommand = '{wrapper}' -i key\n")
    with pytest.raises(project_create.CloneError) as exc:
        create_project(git_url="git@example.invalid:o/r.git", path=str(target))
    prefix = "-i key " if conditional else ""
    assert f"received: {prefix}-o BatchMode=yes" in str(exc.value)
    assert "git@example.invalid" in str(exc.value)


def test_auth_failure_is_reported_redacted_and_cleaned_up(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    seen: dict = {}

    def fake_run(argv, *, cwd=None, timeout, clone_target=None):
        seen["argv"] = argv
        seen["env"] = project_create._git_env()
        (Path(argv[-1]) / ".git").mkdir()  # git leaves a partial clone behind
        return subprocess.CompletedProcess(
            argv,
            128,
            "",
            "fatal: could not read Username for 'https://github.com': "
            "terminal prompts disabled\nfatal: https://bob:s3cret@github.com/o/private.git",
        )

    monkeypatch.setattr(project_create, "_run", fake_run)
    url = "https://github.com/o/private.git"
    with pytest.raises(CloneAuthError) as excinfo:
        create_project(git_url=url, projects_dir=str(tmp_path / "p" / "deep"))
    message = str(excinfo.value)
    assert "authentication failed" in message and "gh auth login" in message
    assert "s3cret" not in message
    assert seen["env"]["GIT_TERMINAL_PROMPT"] == "0"
    assert seen["argv"][:4] == ["git", "-c", "protocol.ext.allow=never", "clone"]
    assert not (tmp_path / "p").exists()  # every parent the clone created is gone


def test_timeout_empties_but_keeps_a_preexisting_empty_target(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    target = tmp_path / "empty"
    target.mkdir()

    def slow(argv, *, cwd=None, timeout, clone_target=None):
        (target / "partial").mkdir()
        (target / "partial" / "pack").write_text("x")
        raise subprocess.TimeoutExpired(argv, timeout)

    monkeypatch.setattr(project_create, "_run", slow)
    with pytest.raises(project_create.CloneError, match="timed out"):
        create_project(git_url="https://example.com/o/r.git", path=str(target))
    assert target.is_dir() and not any(target.iterdir())


def test_run_kills_the_whole_process_group_on_timeout(tmp_path: Path) -> None:
    marker = tmp_path / "survived"
    script = f"(sleep 2; touch {marker}) & wait"
    with pytest.raises(subprocess.TimeoutExpired):
        project_create._run(["sh", "-c", script], timeout=0.5)
    time.sleep(2.5)
    assert not marker.exists()


def test_password_in_url_and_unknown_user_paths_are_refused(tmp_path: Path) -> None:
    with pytest.raises(ProjectError, match="must not embed a password"):
        create_project(git_url="https://bob:s3cret@github.com/o/r.git", projects_dir=str(tmp_path))
    with pytest.raises(ProjectError, match="Cannot expand"):
        create_project(path="~nosuchuser-pcode-test/x")
    with pytest.raises(ProjectError, match="under ~/.ssh"):
        create_project(path="~/.ssh/proj")
    with pytest.raises(ProjectError, match="Cannot create a project inside"):
        create_project(path="/etc/proj")


def test_reused_clone_reports_branch_not_checked_out(tmp_path: Path, remote: str) -> None:
    projects = str(tmp_path / "p")
    create_project(git_url=remote, projects_dir=projects)
    again = create_project(git_url=remote, ref="feature", projects_dir=projects)
    assert again.already_existed and "was not checked out" in again.note


def test_gh_shorthand_reuse_requires_github_host(tmp_path: Path) -> None:
    clone = tmp_path / "tool"
    clone.mkdir()
    git("init", "-q", cwd=clone)
    git("remote", "add", "origin", "https://gitlab.com/owner/tool.git", cwd=clone)
    with pytest.raises(ProjectError, match="already exists as a clone"):
        create_project(git_url="owner/tool", path=str(clone))
    git("remote", "set-url", "origin", "git@github.com:owner/tool.git", cwd=clone)
    assert create_project(git_url="owner/tool", path=str(clone)).already_existed


def test_gh_shorthand_uses_gh_repo_clone(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[list[str]] = []

    def fake_run(argv, *, cwd=None, timeout, clone_target=None):
        calls.append(argv)
        assert Path(argv[4]).is_dir()
        return subprocess.CompletedProcess(argv, 0, "", "")

    monkeypatch.setattr(project_create, "_run", fake_run)
    monkeypatch.setattr(project_create.shutil, "which", lambda name: f"/usr/bin/{name}")
    result = create_project(git_url="owner/tool", ref="v1", projects_dir=str(tmp_path))
    assert result.cloned and result.name == "tool"
    assert calls == [
        ["gh", "repo", "clone", "owner/tool", str(tmp_path / "tool"), "--", "--branch", "v1"]
    ]


def _tool(cap: WorkspaceControlCapability):
    return cap.get_toolset().tools["create_project"].function


@pytest.mark.anyio
async def test_tool_registers_in_app_and_uses_default_projects_dir(
    isolated: Path, remote: str
) -> None:
    calls: list[tuple[str, dict | None]] = []

    async def fake_action(action: str, params: dict | None = None) -> dict:
        calls.append((action, params))
        return {"ok": True, "name": "demo", "path": (params or {}).get("path")}

    assert "create_project" in PARENT_ONLY_TOOLS
    tool = _tool(WorkspaceControlCapability(workspace_action=fake_action))
    result = await tool(PARENT, git_url=remote)
    target = isolated / "demo"
    assert result["ok"] and result["cloned"] and result["registered"]
    assert result["path"] == str(target)
    assert calls == [("add_project", {"path": str(target)})]
    assert str(target) in result["next"]

    calls.clear()
    unregistered = await tool(PARENT, name="scratch", register=False)
    assert unregistered["git_initialized"] and not unregistered["registered"]
    assert calls == []


@pytest.mark.anyio
async def test_tool_without_app_still_creates_and_explains(isolated: Path) -> None:
    result = await _tool(WorkspaceControlCapability())(PARENT, name="solo")
    assert result["ok"] and not result["registered"]
    assert "No Pcode.app window" in result["note"]
    assert (isolated / "solo" / ".git").is_dir()


@pytest.mark.anyio
async def test_tool_reports_app_registration_failure(isolated: Path) -> None:
    async def refuse(action: str, params: dict | None = None) -> dict:
        return {"ok": False, "error": "Not a directory"}

    result = await _tool(WorkspaceControlCapability(workspace_action=refuse))(PARENT, name="x")
    assert result["ok"] and not result["registered"]
    assert "could not register it: Not a directory" in result["note"]


@pytest.mark.anyio
async def test_tool_error_mapping_and_worker_refusal(
    isolated: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    tool = _tool(WorkspaceControlCapability())
    with pytest.raises(ToolFailed, match="only available to Conductor"):
        await tool(WORKER, name="nope")
    with pytest.raises(ModelRetry, match="Provide a git_url"):
        await tool(PARENT)

    def auth_fail(argv, *, cwd=None, timeout, clone_target=None):
        return subprocess.CompletedProcess(argv, 128, "", "Permission denied (publickey).")

    monkeypatch.setattr(project_create, "_run", auth_fail)
    with pytest.raises(ToolFailed, match="authentication failed"):
        await tool(PARENT, git_url="git@github.com:o/private.git")
