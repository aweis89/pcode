"""What a session's worktree says it changed, against real Git."""

import asyncio
import json
import os
import threading
from contextlib import nullcontext

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import session_changes
from pcode.agent import create_coder
from pcode.live import AgentRuntime
from pcode.sessions import SavedSession
from pcode.worktree import _removing_marker, claim, create, finish


@pytest.fixture
def sessions(monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.delenv("GIT_REFLOG_ACTION", raising=False)


@pytest.fixture
def tree(repo, sessions):
    return create(repo, "feature")


@pytest.fixture
def saved(tree):
    session = SavedSession.create("test:local", tree.path)
    claim(tree, session.info.id)
    yield session
    session.close()


def changes(saved, tree):
    session_changes.record(saved.directory, tree.path)
    return session_changes.load(saved.directory)


def files(data):
    return {f["path"]: (f["kind"], f["added"], f["removed"]) for f in data["files"]}


def test_commits_and_uncommitted_files_count_together(saved, tree):
    commit(tree.path, "one.py", "a\nb\n")
    (tree.path / "one.py").write_text("a\nc\n")
    (tree.path / "new file.py").write_text("x\n")
    (tree.path / "default.profraw").write_bytes(b"\x00\x01")
    data = changes(saved, tree)
    assert files(data) == {"one.py": ("added", 3, 1), "new file.py": ("added", 1, 0)}
    assert data["uncommitted"] and not data["merged"]


def test_a_rewrite_with_the_same_counts_is_a_new_record(saved, tree):
    path = tree.path / "one.py"
    path.write_text("a\n")
    os.utime(path, ns=(1, 1))
    first = changes(saved, tree)
    assert changes(saved, tree) == first
    path.write_text("b\n")
    second = changes(saved, tree)
    assert files(second) == files(first) and second != first


def test_a_merge_in_the_middle_keeps_the_work_and_leaves_out_other_peoples(repo, saved, tree):
    commit(tree.path, "one.py", "a\n")
    git(repo, "merge", "-q", "--ff-only", "feature")
    commit(repo, "theirs.py", "t\n" * 50)
    git(tree.path, "merge", "-q", "main")  # A fast-forward: its commit was made elsewhere.
    commit(tree.path, "two.py", "b\n")
    commit(repo, "theirs2.py", "t\n")
    git(tree.path, "merge", "-q", "--no-edit", "main")
    data = changes(saved, tree)
    assert files(data) == {"one.py": ("added", 1, 0), "two.py": ("added", 1, 0)}
    assert (data["base"], data["merged"], data["pushed"]) == ("main", False, None)
    git(repo, "merge", "-q", "--ff-only", "feature")
    assert changes(saved, tree)["merged"]


def test_amended_commits_and_undone_files_do_not_count(saved, tree):
    commit(tree.path, "one.py", "a\n")
    assert files(changes(saved, tree))["one.py"] == ("added", 1, 0)
    (tree.path / "one.py").write_text("a\nb\nc\n")
    git(tree.path, "commit", "-q", "-a", "--amend", "-m", "again")
    commit(tree.path, "gone.py", "a\n")
    git(tree.path, "rm", "-q", "gone.py")
    git(tree.path, "mv", "README", "READ.md")
    git(tree.path, "commit", "-q", "-m", "tidy")
    assert files(changes(saved, tree)) == {
        "one.py": ("added", 3, 0),
        "READ.md": ("renamed", 0, 0),
    }


def test_removing_the_worktree_saves_its_changes_first(repo, saved, tree):
    commit(tree.path, "one.py", "a\n")
    finish(tree)
    assert not tree.path.exists()
    data = session_changes.load(saved.directory)
    assert files(data) == {"one.py": ("added", 1, 0)}
    assert data["merged"] and data["main"] == str(repo)
    # The session moves to the main checkout, which has no record of its own to give.
    session_changes.record(saved.directory, repo)
    assert session_changes.load(saved.directory) == data
    # Woken in a new worktree, it keeps what it did in the first one.
    again = create(repo, "feature")
    claim(again, saved.info.id)
    commit(again.path, "two.py", "b\n")
    assert set(files(changes(saved, again))) == {"one.py", "two.py"}


def test_nothing_is_recorded_without_work_or_for_someone_elses_worktree(repo, saved, tree):
    assert changes(saved, tree) is None
    other = create(repo, "other")
    claim(other, "someone-else")
    commit(other.path, "one.py", "a\n")
    assert changes(saved, other) is None


def test_work_on_another_branch_is_not_merged_with_the_one_checked_out(saved, tree):
    commit(tree.path, "one.py", "a\n")
    git(tree.path, "checkout", "-q", "-b", "second", "main")
    data = changes(saved, tree)
    assert files(data) == {"one.py": ("added", 1, 0)}
    assert not data["merged"] and data["head"] == "" and len(data["unlanded"]) == 1


def test_a_squash_merge_counts_once_its_branch_moved_on(repo, saved, tree):
    commit(tree.path, "one.py", "a\n")
    git(repo, "merge", "-q", "--squash", "feature")
    git(repo, "commit", "-q", "-m", "squashed")
    data = changes(saved, tree)
    assert data["merged"] and data["unlanded"] == []
    git(tree.path, "reset", "-q", "--hard", "main")
    commit(tree.path, "two.py", "b\n")
    data = changes(saved, tree)
    assert set(files(data)) == {"one.py", "two.py"}
    assert not data["merged"] and len(data["unlanded"]) == 1


def test_a_pushed_commit_amended_here_counts_once(repo, saved, tree):
    commit(tree.path, "one.py", "a\n")
    git(repo, "update-ref", "refs/remotes/origin/feature", "feature")
    changes(saved, tree)
    (tree.path / "one.py").write_text("a\nb\n")
    git(tree.path, "commit", "-q", "-a", "--amend", "-m", "again")
    assert files(changes(saved, tree)) == {"one.py": ("added", 2, 0)}


def test_untracked_files_are_read_without_storing_them(saved, tree):
    (tree.path / "one.py").write_text("a\n")
    (tree.path / "sub").mkdir()
    git(tree.path / "sub", "init", "-q")
    before = git(tree.path, "count-objects")
    assert files(changes(saved, tree)) == {"one.py": ("added", 1, 0)}
    assert git(tree.path, "count-objects") == before


def test_a_removal_under_way_does_not_replace_the_record(saved, tree):
    commit(tree.path, "one.py", "a\n")
    before = changes(saved, tree)
    marker = _removing_marker(tree)
    marker.touch()
    (tree.path / "README").unlink()
    assert changes(saved, tree) == before
    marker.unlink()
    assert files(changes(saved, tree))["README"] == ("deleted", 0, 1)


def test_a_merge_with_conflicts_keeps_the_last_record(repo, saved, tree):
    commit(tree.path, "one.py", "mine\n")
    before = changes(saved, tree)
    commit(repo, "one.py", "theirs\n")
    commit(repo, "big.py", "t\n" * 50)
    with pytest.raises(Exception, match="merge"):
        git(tree.path, "merge", "-q", "main")
    assert changes(saved, tree) == before


def test_a_commit_during_a_turn_is_recorded_soon(saved, tree, monkeypatch):
    monkeypatch.setattr(session_changes, "HEAD_SECONDS", 0.01)

    async def run():
        async with session_changes.following(saved.directory, tree.path):
            await asyncio.sleep(0.5)
            assert session_changes.load(saved.directory) is None
            await asyncio.to_thread(commit, tree.path, "one.py", "a\n")
            async with asyncio.timeout(10):
                while not session_changes.load(saved.directory):
                    await asyncio.sleep(0.01)
            assert session_changes.load(saved.directory)["commits"]

    asyncio.run(run())
    for thread in threading.enumerate():
        if thread.name == "session-changes":
            thread.join()


@pytest.mark.parametrize("fails", [False, True])
def test_shell_edits_are_recorded_however_the_turn_ends(saved, tree, fails):
    calls = iter([("shell", {"command": "printf 'a\\nb\\n' > one.py"})])

    async def model(messages, info):
        if call := next(calls, None):
            yield {0: DeltaToolCall(name=call[0], json_args=json.dumps(call[1]), tool_call_id="c")}
        elif fails:
            raise RuntimeError("provider broke")
        else:
            yield "Done"

    async def run():
        agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tree.path)])
        runtime = AgentRuntime(agent, saved)
        try:
            async for _ in runtime.stream("go"):
                pass
        finally:
            runtime.close()

    with pytest.raises(RuntimeError, match="provider broke") if fails else nullcontext():
        asyncio.run(run())
    for thread in threading.enumerate():  # The turn doesn't wait for its last record.
        if thread.name == "session-changes":
            thread.join()
    data = session_changes.load(saved.directory)
    assert files(data) == {"one.py": ("added", 2, 0)} and data["uncommitted"]
