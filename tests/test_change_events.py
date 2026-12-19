"""Real Git receipts; never use the invoking session or the user's repository."""

import asyncio
import json
from pathlib import Path

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from test_isolated_delegation import call, delegate_once, results
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode.agent import create_agent, create_coder
from pcode.change_events import capture, prepare_commit, read_events, record_edit
from pcode.jobs import isolated_registry
from pcode.live import AgentRuntime
from pcode.sessions import SavedSession
from pcode.task_worktrees import TaskWorktrees
from pcode.worktree import create


@pytest.fixture
def saved(repo, monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.delenv("GIT_REFLOG_ACTION", raising=False)
    session = SavedSession.create("test:local", repo)
    yield session
    session.close()


def test_nested_quiet_commit_and_edit_survive_removal(repo, saved):
    tree = create(repo, "feature").path
    (tree / "sub dir").mkdir()
    calls = iter(
        [
            ("write_file", {"path": ".worktrees/feature/sub dir/code", "content": "payload"}),
            (
                "shell",
                {
                    "command": "git -C .worktrees/feature add . && "
                    "git -C '.worktrees/feature/sub dir' commit -qm private-message"
                },
            ),
        ]
    )

    async def model(messages, info):
        if call := next(calls, None):
            name, args = call
            yield {0: DeltaToolCall(name=name, json_args=json.dumps(args), tool_call_id=name)}
        else:
            yield "Done"

    async def run():
        agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(repo)])
        runtime = AgentRuntime(agent, saved)
        try:
            async for _ in runtime.stream("go"):
                pass
            return runtime.context.run_id
        finally:
            runtime.close()

    base = git(repo, "rev-parse", "HEAD")
    run_id = asyncio.run(run())
    head = git(tree, "rev-parse", "HEAD")
    assert head != base
    git(repo, "worktree", "remove", str(tree))
    edit, receipt = read_events(repo, saved.info.id, {run_id})
    assert edit.workspace == receipt.workspace == tree
    assert edit.common_dir == receipt.common_dir == repo / ".git"
    assert edit.branch == receipt.branch == "feature"
    assert (edit.kind, edit.call_id, edit.paths) == ("edit", "write_file", ("sub dir/code",))
    assert (receipt.kind, receipt.call_id, receipt.base, receipt.head) == (
        "commit",
        "shell",
        base,
        head,
    )
    journal = (saved.directory / "change-events.jsonl").read_text()
    assert "private-message" not in journal and "payload" not in journal
    assert not read_events(repo, saved.info.id, {"other"})
    assert not read_events(tree, saved.info.id, {run_id})


def test_interleaved_commits_and_unrelated_head_drift(repo, saved, monkeypatch):
    with capture(saved, "launch"):
        first = prepare_commit("git commit -q", repo, {}, "first")
        other = prepare_commit("git commit -q", repo, {}, "other")
        assert first and other and first.marker and first.marker != other.marker
        assert not prepare_commit("git log -1", repo, {}, "log")
        assert not prepare_commit("echo 'git commit'", repo, {}, "echo")
        assert not prepare_commit(
            "git commit -qm x && git reset --soft HEAD^", repo, {}, "compound"
        )
    with capture(saved, "later"):
        commit(repo, "before")
        base = git(repo, "rev-parse", "HEAD")
        with monkeypatch.context() as patch:
            patch.setenv("GIT_REFLOG_ACTION", first.marker)
            commit(repo, "mine")
        head = git(repo, "rev-parse", "HEAD")
        commit(repo, "after")
        first.finish(0)
        other.finish(0)
    own, drift = read_events(repo, saved.info.id, {"launch"})
    assert (own.call_id, own.base, own.head) == ("first", base, head)
    assert drift.kind == "unscoped" and drift.head is None
    assert not read_events(repo, saved.info.id, {"later"})


def test_shared_worker_matches_delegated_edit_id(repo, saved):
    async def child(messages, info):
        if not results(messages):
            yield call("write_file", {"path": "example", "content": "new"}, "write")
        else:
            yield "Done"

    with capture(saved, "run"):
        delegate_once(create_agent("test", repo), child, workspace_mode="shared")
    (event,) = read_events(repo, saved.info.id, {"run"})
    assert event.call_id == "call:write"
    assert event.paths == ("example",)


def test_only_integrated_worker_links_to_parent(repo, saved):
    manager = TaskWorktrees(repo)
    task = manager.create()
    tree = Path(task.worktree)
    with capture(saved, "delegated"), isolated_registry():
        commit(tree, "worker")
        record_edit(tree / "worker", "private")
        assert not prepare_commit("git commit -q", tree, {}, "private")
    completed = manager.finish(task.task_id, "completed")
    with capture(saved, "integrate"):
        manager.integrate(task.task_id)
    manager.discard(task.task_id, False)
    assert not tree.exists()
    assert not read_events(repo, saved.info.id, {"delegated"})
    (link,) = read_events(repo, saved.info.id, {"integrate"})
    assert (link.kind, link.workspace, link.task_id) == ("integration", tree, task.task_id)
    assert (link.base, link.head) == (task.base_commit, completed.head_commit)


def test_unregistered_gitdir_and_invalid_records_are_not_evidence(repo, saved, tmp_path):
    real = create(repo, "real").path
    fake = tmp_path / "fake"
    fake.mkdir()
    (fake / ".git").write_bytes((real / ".git").read_bytes())
    with capture(saved, "run"):
        record_edit(fake / "bad", "spoof")
        record_edit(real / "ok", "good")
    journal = saved.directory / "change-events.jsonl"
    data = json.loads(journal.read_text())
    assert data["call_id"] == "good"
    with journal.open("a") as file:
        file.write(json.dumps(dict(data, paths=["../bad"])) + "\n{partial")
    assert len(read_events(repo, saved.info.id, {"run"})) == 1
    journal.rename(tmp_path / "elsewhere")
    journal.symlink_to(tmp_path / "elsewhere")
    assert not read_events(repo, saved.info.id, {"run"})
