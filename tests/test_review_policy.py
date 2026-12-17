import asyncio
import json
import subprocess

import pytest
from pydantic_ai import Agent
from pydantic_ai.capabilities import LocalWorkspace
from pydantic_ai.messages import UserPromptPart
from pydantic_ai.models.function import FunctionModel

from pcode import worktree
from pcode.live import AgentRuntime
from pcode.preferences import save_preferences
from pcode.review_policy import mode_for, review_instruction
from pcode.sessions import SavedSession
from pcode.tasks import TaskStore


@pytest.fixture
def policy(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_TASK_DIR", str(tmp_path / "tasks"))
    directory = TaskStore(tmp_path).directory
    directory.mkdir(parents=True)
    return directory / ".review-policy.json"


def test_only_known_overrides_replace_project_review():
    settings = {"review": "local", "overrides": {"a": "automatic", "b": "pullRequest", "c": []}}
    assert mode_for(settings, "a") == "automatic"
    assert mode_for(settings, "b") == "pullRequest"
    assert mode_for(settings, "c") == "invalid"
    assert mode_for(settings, "d") == "local"
    assert mode_for({"overrides": {"a": "local"}}, "a") == "local"
    assert mode_for({"review": {}, "overrides": []}, "a") == "invalid"


def test_missing_policy_is_legacy_but_corrupt_policy_holds_delivery(tmp_path, policy, monkeypatch):
    assert review_instruction(tmp_path, "a") is None
    policy.write_text('{"review":"automatic"}')
    assert review_instruction(tmp_path, "a") is None
    for text in ("{", "[]", '{"review":"inject"}', '{"overrides":{"a":[]}}'):
        policy.write_text(text)
        warning = review_instruction(tmp_path, "a")
        assert "Do not merge" in warning and "inject" not in warning

    policy.write_text('{"review":"pullRequest"}')
    assert "GitHub" in review_instruction(tmp_path, "a")

    def denied(*args, **kwargs):
        raise PermissionError

    monkeypatch.setattr(type(policy), "read_text", denied)
    assert "Do not merge" in review_instruction(tmp_path, "a")


def test_live_session_refreshes_review_without_changing_prompt(tmp_path, policy):
    seen = []

    async def model(messages, info):
        prompt = next(part for part in messages[-1].parts if isinstance(part, UserPromptPart))
        seen.append((info.instructions, prompt.content))
        yield "ok"

    session = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    agent = Agent(
        FunctionModel(stream_function=model),
        instructions="original",
        capabilities=[LocalWorkspace(tmp_path)],
    )
    runtime = AgentRuntime(agent, session)

    async def run():
        try:
            for mode in (None, "local", "pullRequest", "automatic"):
                if mode:
                    policy.write_text(
                        json.dumps(
                            {
                                "review": "local",
                                "overrides": {session.info.id: mode},
                                "baseline": "inject",
                            }
                        )
                    )
                _ = [event async for event in runtime.stream("do work")]
        finally:
            runtime.close()

    asyncio.run(run())
    assert len(seen) == 4
    assert seen[0] == seen[3] == ("original", "do work")
    assert "dedicated branch" in seen[1][0] and "Keep the changes local" in seen[1][0]
    assert "GitHub pull request" in seen[2][0]
    for instructions, prompt in seen[1:3]:
        assert "Do not merge" in instructions and "inject" not in instructions
        assert prompt == "do work"


@pytest.mark.parametrize("loaded", [True, False])
def test_review_prevents_silent_exit_merge_even_for_unloaded_host(tmp_path, policy, loaded):
    def git(path, *args):
        subprocess.run(["git", "-C", str(path), *args], check=True)

    git(tmp_path, "init", "-q", "-b", "main")
    git(tmp_path, "config", "user.name", "Test")
    git(tmp_path, "config", "user.email", "t@example.com")
    git(tmp_path, "commit", "--allow-empty", "-qm", "base")
    linked = worktree.create(tmp_path, "pcode-review")
    session = SavedSession.create("test:local", linked.path, tmp_path / "sessions")
    owner = session.info.id
    if not loaded:
        session.close()
    (linked.path / "change").write_text("work")
    git(linked.path, "add", "change")
    git(linked.path, "commit", "-qm", "change")
    save_preferences(worktree_exit="merge")
    notes = []

    def leave():
        worktree.leave_worktree(
            linked.path,
            session if loaded else None,
            owner=None if loaded else owner,
            session_dir=tmp_path / "sessions",
            ask=None,
            notify=notes.append,
        )

    try:
        policy.write_text(json.dumps({"overrides": {owner: "pullRequest"}}))
        assert "GitHub" in review_instruction(linked.path, owner)
        leave()
        assert "human review" in notes[-1]
        assert linked.path.exists() and not (tmp_path / "change").exists()
        policy.write_text("{")
        leave()
        assert "human review" in notes[-1]
        assert linked.path.exists() and not (tmp_path / "change").exists()
        policy.write_text(json.dumps({"review": "local", "overrides": {owner: "automatic"}}))
        leave()
        assert not linked.path.exists() and (tmp_path / "change").exists()
    finally:
        if loaded:
            session.close()
