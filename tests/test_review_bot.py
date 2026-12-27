"""Fake gh only. No account, credentials, Git remote or publication required."""

import asyncio
import json
import subprocess
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode.review_bot import BotShell
from pcode.review_policy import known_instruction, mode_for, review_instruction
from pcode.shell_tools import JobShell
from pcode.tasks import TaskStore


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    directory = TaskStore(tmp_path).directory
    directory.mkdir(parents=True)
    policy = directory / ".review-policy.json"
    policy.write_text(json.dumps({"botLogin": "project-bot"}))
    gh = tmp_path / "gh"
    gh.write_text("""#!/bin/sh
set -eu
[ "$GH_HOST" = github.com ] && [ "$GH_TOKEN" = dedicated ] || exit 1
case "$*" in
    'api --hostname github.com user')
        echo lookup >> lookups
        printf '{"login":"%s","id":123}' "$FAKE_LOGIN" ;;
    'pr create')
        [ "$GITHUB_TOKEN" = dedicated ]
        [ "$GIT_AUTHOR_NAME" = project-bot ]
        [ "$GIT_COMMITTER_NAME" = project-bot ]
        [ "$GIT_AUTHOR_EMAIL" = 123+project-bot@users.noreply.github.com ]
        [ "$GIT_COMMITTER_EMAIL" = "$GIT_AUTHOR_EMAIL" ]
        echo published > result ;;
    *) exit 1 ;;
esac
""")
    gh.chmod(0o700)
    env = dict(
        PATH=str(tmp_path),
        GH_TOKEN="ambient",
        GITHUB_TOKEN="ambient",
        GH_HOST="other.invalid",
        GIT_AUTHOR_EMAIL="wrong",
        FAKE_LOGIN="project-bot",
        PCODE_BOT_GH_TOKEN="dedicated",
    )
    return policy, env


@pytest.mark.parametrize("login", [None, "", "-user", "a--b", "@wrong", "a b", "x" * 40, 42])
def test_invalid_pin_never_opts_out(login):
    assert mode_for({"botLogin": login}, "session") == "invalid"


@pytest.mark.parametrize("mode", ["automatic", "pullRequest", "local"])
def test_bot_instruction_preserves_review_hold_without_quoting_policy(tmp_path, project, mode):
    policy, _ = project
    policy.write_text(json.dumps({"botLogin": "project-bot", "review": mode}))
    instruction = review_instruction(tmp_path, "session")
    assert instruction and "direnv" in instruction and "project-bot" not in instruction
    assert ("Do not merge" in instruction) == (mode != "automatic")
    assert known_instruction([instruction]) == instruction


def test_unpinned_uses_existing_environment(tmp_path, project):
    policy, env = project
    policy.write_text("{}")
    assert BotShell().environment(tmp_path, env) is env
    assert not (tmp_path / "lookups").exists()


def test_managed_job_selects_bot_then_rechecks_changed_policy(tmp_path, project):
    policy, env = project
    ctx = SimpleNamespace(emit=AsyncMock(), tool_call_id="call", capabilities={})
    tool = JobShell(workdir=tmp_path, env=env)._make_toolset()
    for _ in range(2):
        asyncio.run(tool.shell(ctx, "gh pr create"))
        assert (tmp_path / "result").read_text().strip() == "published"
        (tmp_path / "result").unlink()
    assert (tmp_path / "lookups").read_text().splitlines() == ["lookup"]
    assert env["GH_TOKEN"] == "ambient"
    policy.write_text('{"botLogin":"another"}')
    with pytest.raises(ModelRetry, match="another"):
        asyncio.run(tool.shell(ctx, "gh pr create"))
    assert not (tmp_path / "result").exists()


@pytest.mark.parametrize(
    "override", [{"FAKE_LOGIN": "other"}, {"PCODE_BOT_GH_TOKEN": ""}, {"PCODE_BOT_GH_TOKEN": "bad"}]
)
def test_invalid_identity_never_launches(tmp_path, project, override):
    _, env = project
    ctx = SimpleNamespace(emit=AsyncMock(), tool_call_id="call", capabilities={})
    tool = JobShell(workdir=tmp_path, env=env | override)._make_toolset()
    with pytest.raises(ModelRetry, match="PCODE_BOT_GH_TOKEN") as exc:
        asyncio.run(tool.shell(ctx, "echo launched > result"))
    assert "dedicated" not in str(exc.value)
    assert not (tmp_path / "result").exists()


def test_no_folder_or_secret_gets_around_the_bot(tmp_path, project):
    policy, env = project
    env["PATH"] = f"{tmp_path}:/usr/bin:/bin"
    elsewhere = tmp_path / "throwaway"
    subprocess.run(["git", "init", "-q", elsewhere], check=True)
    names = ["GH_TOKEN", "GITHUB_TOKEN", "GIT_AUTHOR_EMAIL", "PCODE_BOT_GH_TOKEN"]
    env["GH_TOKEN"] = env["GITHUB_TOKEN"] = "ghp_ambientambient12"
    tool = JobShell(workdir=tmp_path, env=env)._make_toolset()
    for directory in (tmp_path, elsewhere):
        chosen, values, _ = asyncio.run(tool.environment(directory, names))
        assert chosen["GH_TOKEN"] == chosen["GITHUB_TOKEN"] == "dedicated"
        assert chosen["GIT_AUTHOR_EMAIL"].startswith("123+")
        assert "PCODE_BOT_GH_TOKEN" not in chosen and values == {}
