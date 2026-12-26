"""Worktrees a session makes with its own commands, against real Git."""

import asyncio
import json
import threading
import time

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import own_worktrees, session_changes, session_prs
from pcode.agent import create_coder
from pcode.jobs import JobRegistry
from pcode.live import AgentRuntime
from pcode.sessions import SavedSession
from pcode.worktree import claim, describe


@pytest.fixture
def saved(repo, monkeypatch, tmp_path):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.delenv("GIT_REFLOG_ACTION", raising=False)
    (repo / ".git" / "info" / "exclude").write_text(".worktrees/\n")
    session = SavedSession.create("test:local", repo)
    yield session
    session.close()
    forget()


def forget():
    """As in a pcode that has only just started."""
    own_worktrees._adding.clear()
    for each in list(own_worktrees._logs):
        own_worktrees.release(each)


def run(saved, repo, command, meanwhile=lambda: None):
    """One command, as the shell tool runs it, and the record once it is over."""
    with session_prs.capture(saved.directory):
        adding = own_worktrees.expect(command, repo)
        jobs = JobRegistry()
        meanwhile()
        job = jobs.launch(command, cwd=repo)
        job.worktrees = own_worktrees.session_directory(adding)
        if adding:
            adding.job = job
    deadline = time.monotonic() + 20
    while job.running and time.monotonic() < deadline:
        jobs.refresh()
        time.sleep(0.02)
    assert job.exit_code == 0, job.output_path.read_text()
    join()
    return trees(saved)


def join():
    for thread in threading.enumerate():
        if thread.name in ("session-changes", "session-worktrees"):
            thread.join()


def trees(saved):
    return (session_changes.load(saved.directory) or {}).get("worktrees", [])


def files(tree):
    return {f["path"]: (f["kind"], f["added"], f["removed"]) for f in tree["files"]}


ADD = "git worktree add -q -b topic .worktrees/topic"
WORK = "cd .worktrees/topic && printf 'a\\nb\\n' > one.py && git add . && git commit -qm one"
REMOVE = "git worktree remove --force .worktrees/topic && git branch -qD topic"


def test_one_command_rebases_merges_and_removes(repo, saved):
    (tree,) = run(saved, repo, ADD)
    assert not tree["gone"] and tree["files"] == [] and not tree["merged"]
    (tree,) = run(saved, repo, WORK)
    assert files(tree) == {"one.py": ("added", 2, 0)}
    assert (tree["uncommitted"], tree["merged"]) == (False, False)
    commit(repo, "theirs.py", "t\n")
    # What it adds here, no look before the command or after it could see.
    (tree,) = run(
        saved,
        repo,
        "cd .worktrees/topic && echo c > two.py && git add . && git commit -qm two && "
        f"git rebase -q main && cd ../.. && git merge -q --ff-only topic && {REMOVE}",
    )
    assert files(tree) == {"one.py": ("added", 2, 0), "two.py": ("added", 1, 0)}
    assert tree["gone"] and tree["merged"] and not tree["uncommitted"]
    assert tree["commits"] == git(repo, "rev-list", "--reverse", "-2", "main").split()
    assert (tree["base"], tree["unlanded"], tree["branch"]) == ("main", [], "topic")
    assert not own_worktrees._logs
    before = (saved.directory / session_changes.FILE).stat().st_mtime_ns
    session_changes.record(saved.directory, repo)  # Final: not looked at again.
    assert (saved.directory / session_changes.FILE).stat().st_mtime_ns == before


def test_each_worktree_has_its_own_state_and_a_path_can_be_used_again(repo, saved):
    run(saved, repo, ADD)
    run(saved, repo, f"{WORK} && cd ../.. && git merge -q topic && {REMOVE}")
    run(saved, repo, ADD)
    first, second = run(saved, repo, "cd .worktrees/topic && echo x > two.py")
    assert first["root"] == second["root"] and first["gone"] and not second["gone"]
    assert files(first) == {"one.py": ("added", 2, 0)} and first["merged"]
    assert files(second) == {"two.py": ("added", 1, 0)} and second["uncommitted"]
    # Thrown away, so nothing is left of it.
    _, second = run(saved, repo, REMOVE)
    assert second["gone"] and second["files"] == [] and not second["uncommitted"]


def test_work_removed_without_a_merge_is_not_merged(repo, saved):
    run(saved, repo, ADD)
    (tree,) = run(saved, repo, f"{WORK} && cd ../.. && {REMOVE}")
    assert files(tree) == {"one.py": ("added", 2, 0)}
    assert tree["gone"] and not tree["merged"] and tree["unlanded"] == tree["commits"]


def test_a_squash_merge_in_the_same_command_counts(repo, saved):
    run(saved, repo, ADD)
    (tree,) = run(
        saved,
        repo,
        f"{WORK} && cd ../.. && git merge -q --squash topic && git commit -qm squash && {REMOVE}",
    )
    assert files(tree) == {"one.py": ("added", 2, 0)} and tree["merged"]


def test_worktrees_of_others_are_left_alone(repo, saved):
    def others():
        git(repo, "worktree", "add", "-q", "-b", "theirs", ".worktrees/theirs")
        git(repo, "worktree", "add", "-q", "-b", "claimed", ".worktrees/claimed")
        claim(describe(repo / ".worktrees" / "claimed"), "another-session")

    git(repo, "worktree", "add", "-q", "-b", "earlier", ".worktrees/earlier")
    # They appear while the command runs; it even says the name of the one with an owner.
    found = run(saved, repo, f"{ADD} && echo claimed earlier", meanwhile=others)
    assert [tree["branch"] for tree in found] == ["topic"]


def test_a_worktree_of_another_repository_is_followed(repo, saved, tmp_path):
    other = tmp_path / "other"
    git(tmp_path, "clone", "-q", str(repo), str(other))
    (tree,) = run(saved, repo, f"git -C {other} worktree add -q -b topic ../beside")
    assert tree["main"] == str(other.resolve()) and tree["root"].endswith("/beside")


def test_a_merge_nobody_saw_is_found_by_its_branch(repo, saved):
    run(saved, repo, ADD)
    run(saved, repo, WORK)
    forget()  # Pcode restarted while the last command ran on.
    commit(repo, "theirs.py", "t\n")
    git(repo / ".worktrees" / "topic", "rebase", "-q", "main")
    git(repo, "merge", "-q", "--ff-only", "topic")
    git(repo, "worktree", "remove", ".worktrees/topic")
    git(repo, "branch", "-qd", "topic")
    session_changes.record(saved.directory, repo)
    (tree,) = trees(saved)
    assert files(tree) == {"one.py": ("added", 2, 0)}
    assert tree["merged"] and tree["commits"] == [git(repo, "rev-parse", "main")]


def test_the_sessions_own_worktree_keeps_its_record_beside_them(repo, saved):
    git(repo, "worktree", "add", "-q", "-b", "own", ".worktrees/own")
    own = repo / ".worktrees" / "own"
    commit(own, "mine.py", "m\n")
    session_changes.record(saved.directory, own)
    run(saved, own, "git worktree add -q -b topic ../topic")
    commit(own, "more.py", "m\n")
    session_changes.record(saved.directory, own)
    data = session_changes.load(saved.directory)
    assert set(files(data)) == {"mine.py", "more.py"} and data["root"] == str(own)
    assert [tree["branch"] for tree in data["worktrees"]] == ["topic"]


def test_the_shell_tool_follows_them_during_a_turn(repo, saved):
    calls = iter([ADD, f"{WORK} && cd ../.. && git merge -q --ff-only topic && {REMOVE}"])

    async def model(messages, info):
        if command := next(calls, None):
            args = json.dumps({"command": command})
            yield {0: DeltaToolCall(name="shell", json_args=args, tool_call_id=command[:5])}
        else:
            yield "Done"

    async def turn():
        agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(repo)])
        runtime = AgentRuntime(agent, saved)
        try:
            async for _ in runtime.stream("go"):
                pass
        finally:
            runtime.close()

    asyncio.run(turn())
    join()
    (tree,) = trees(saved)
    assert files(tree) == {"one.py": ("added", 2, 0)} and tree["merged"] and tree["gone"]
    assert "root" not in session_changes.load(saved.directory)  # The main checkout has none.
