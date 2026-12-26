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


def test_base_branch_survives_main_checkout_switching(repo, saved):
    run(saved, repo, ADD)
    # Remove the worktree unmerged, then check out its branch in the main checkout.
    (tree,) = run(
        saved,
        repo,
        f"{WORK} && cd ../.. && git worktree remove --force .worktrees/topic && "
        "git checkout -q topic",
    )
    assert tree["base"] == "main" and not tree["merged"] and tree["unlanded"] == tree["commits"]
    git(repo, "checkout", "-q", "main")
    git(repo, "branch", "-qD", "topic")

    # Switching main to another branch after a commit also keeps the original base.
    git(repo, "branch", "other")
    run(saved, repo, ADD)
    run(saved, repo, WORK)
    git(repo, "checkout", "-q", "other")
    (_, second) = run(saved, repo, f"git merge -q topic && {REMOVE}")
    assert second["base"] == "main" and not second["merged"]


def test_unicode_line_separator_in_commit_message_does_not_drop_records(repo, saved):
    run(saved, repo, ADD)
    run(saved, repo, "git worktree add -q -b second .worktrees/second")
    wt = repo / ".worktrees" / "topic"
    (wt / "one.py").write_text("a\n")
    git(wt, "add", ".")
    git(wt, "commit", "-q", "-m", "fix the\u2028separator")
    (repo / ".worktrees" / "second" / "two.py").write_text("b\n")
    git(repo / ".worktrees" / "second", "add", ".")
    git(repo / ".worktrees" / "second", "commit", "-qm", "second")
    session_changes.record(saved.directory, repo)
    first, second = trees(saved)
    assert files(first) == {"one.py": ("added", 1, 0)}
    assert files(second) == {"two.py": ("added", 1, 0)}


def test_signs_change_when_checkout_lock_is_removed(repo, saved):
    with session_prs.capture(saved.directory):
        adding = own_worktrees.expect(ADD, repo)
    git(repo, "worktree", "add", "-q", "-b", "topic", ".worktrees/topic")
    admin = repo / ".git" / "worktrees" / "topic"
    (admin / "locked").write_text("initializing\n")
    before = own_worktrees.signs(saved.directory)
    assert own_worktrees.found(saved.directory, saved.info.id) == []
    (admin / "locked").unlink()
    after = own_worktrees.signs(saved.directory)
    assert after != before
    assert len(own_worktrees.found(saved.directory, saved.info.id)) == 1
    own_worktrees.cancel(adding)


def test_reopening_an_unmerged_branch_and_amending_replaces_earlier_record(repo, saved):
    run(saved, repo, ADD)
    (first,) = run(
        saved, repo, f"{WORK} && cd ../.. && git worktree remove --force .worktrees/topic"
    )
    assert first["gone"] and not first["merged"] and files(first) == {"one.py": ("added", 2, 0)}

    # Reopen the same branch, amend the commit, merge to main and remove.
    run(saved, repo, "git worktree add -q .worktrees/topic topic")
    (tree,) = run(
        saved,
        repo,
        "cd .worktrees/topic && printf 'a\\nb\\nc\\n' > one.py && git add . && "
        f"git commit -q --amend -m one-amended && cd ../.. && git merge -q topic && {REMOVE}",
    )
    assert len(trees(saved)) == 1
    assert tree["gone"] and tree["merged"] and tree["unlanded"] == []
    assert files(tree) == {"one.py": ("added", 3, 0)}


def test_relative_gitdir_path_resolves_against_admin_dir(repo):
    git(repo, "worktree", "add", "-q", "-b", "topic", ".worktrees/topic")
    admin = (repo / ".git" / "worktrees" / "topic").resolve()
    made = (admin / "commondir").stat().st_mtime_ns
    (admin / "gitdir").write_text("../../../.worktrees/topic/.git\n")
    reg = own_worktrees.Registered(admin, made)
    assert reg.path() == (repo / ".worktrees" / "topic").resolve()


def test_detached_main_does_not_abort_or_leak_log(repo, saved):
    head = git(repo, "rev-parse", "HEAD")
    git(repo, "checkout", "-q", "--detach", head)
    (tree,) = run(saved, repo, ADD)
    assert not tree["gone"] and tree["base"] == ""
    (tree,) = run(saved, repo, f"{WORK} && cd ../.. && {REMOVE}")
    assert tree["gone"] and not tree["merged"] and files(tree) == {"one.py": ("added", 2, 0)}
    assert not own_worktrees._logs


def test_failed_launch_cancels_adding(repo, saved, monkeypatch):
    from pcode.jobs import JobRegistry

    def boom(*args, **kwargs):
        raise OSError("spawn failed")

    monkeypatch.setattr(JobRegistry, "launch", boom)

    async def model(messages, info):
        yield {
            0: DeltaToolCall(name="shell", json_args=json.dumps({"command": ADD}), tool_call_id="1")
        }

    async def turn():
        agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(repo)])
        runtime = AgentRuntime(agent, saved)
        try:
            async for _ in runtime.stream("go"):
                pass
        finally:
            runtime.close()

    with pytest.raises(OSError, match="spawn failed"):
        asyncio.run(turn())
    assert own_worktrees._adding == []


def test_post_restart_merge_ignores_preexisting_upstream_and_earlier_merges(repo, saved):
    # Pre-existing branch has a teammate's commit before the session opens it.
    git(repo, "checkout", "-q", "-b", "preexisting")
    commit(repo, "teammate.py", "t\n")
    git(repo, "checkout", "-q", "main")
    run(saved, repo, "git worktree add -q .worktrees/preexisting preexisting")
    run(
        saved,
        repo,
        "cd .worktrees/preexisting && echo a > pre.py && git add . && git commit -qm pre",
    )
    forget()
    git(repo, "merge", "-q", "preexisting")
    git(repo, "worktree", "remove", ".worktrees/preexisting")
    git(repo, "branch", "-qd", "preexisting")
    session_changes.record(saved.directory, repo)
    (first,) = trees(saved)
    assert first["merged"] and files(first) == {"pre.py": ("added", 1, 0)}

    # Merging upstream commits into the worktree before fast-forwarding main doesn't claim them.
    run(saved, repo, "git worktree add -q -b topic .worktrees/topic")
    run(saved, repo, WORK)
    git(repo, "checkout", "-q", "-b", "upstream-sim")
    commit(repo, "upstream.py", "u\n")
    upstream_oid = git(repo, "rev-parse", "HEAD")
    git(repo, "checkout", "-q", "main")
    git(repo, "branch", "-qD", "upstream-sim")
    forget()
    git(repo / ".worktrees" / "topic", "merge", "-q", "--no-edit", upstream_oid)
    git(repo, "merge", "-q", "--ff-only", "topic")
    git(repo, "worktree", "remove", ".worktrees/topic")
    git(repo, "branch", "-qd", "topic")
    session_changes.record(saved.directory, repo)
    _, second = trees(saved)
    assert second["merged"] and files(second) == {"one.py": ("added", 2, 0)}

    # Same-second merge of an earlier unrelated branch with the same name isn't claimed.
    git(repo, "checkout", "-q", "-b", "reused")
    commit(repo, "earlier.py", "e\n")
    git(repo, "checkout", "-q", "main")
    git(repo, "merge", "-q", "--no-ff", "reused", "-m", "earlier")
    git(repo, "branch", "-qd", "reused")
    run(saved, repo, "git worktree add -q -b reused .worktrees/reused")
    forget()
    git(repo, "worktree", "remove", ".worktrees/reused")
    git(repo, "branch", "-qd", "reused")
    session_changes.record(saved.directory, repo)
    _, _, third = trees(saved)
    assert not third["merged"] and files(third) == {}


def test_slash_branch_does_not_claim_other_sessions_suffix_branch(repo, saved):
    def other_session():
        git(repo, "worktree", "add", "-q", "-b", "auth", ".worktrees/auth")

    found = run(
        saved,
        repo,
        "git worktree add -q -b feat/auth .worktrees/feat-auth",
        meanwhile=other_session,
    )
    assert [tree["branch"] for tree in found] == ["feat/auth"]
