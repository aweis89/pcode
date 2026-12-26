"""`pcode --branch-update`: the base's commits come into the branch, and nothing else moves."""

import json
import subprocess

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import branch_update, worktree


@pytest.fixture
def remote(repo, tmp_path):
    """An `origin` with a commit this repository hasn't fetched, and the clone that made it."""
    bare, other = tmp_path / "origin.git", tmp_path / "other"
    subprocess.run(["git", "clone", "-q", "--bare", str(repo), str(bare)], check=True)
    git(repo, "remote", "add", "origin", str(bare))
    git(repo, "fetch", "-q", "origin")
    subprocess.run(["git", "clone", "-q", str(bare), str(other)], check=True)
    git(other, "config", "user.email", "t@example.com")
    git(other, "config", "user.name", "t")
    commit(other, "theirs")
    git(other, "push", "-q", "origin", "main")
    return other


def update(path, base=""):
    branch_update.fetch(path, base)
    return branch_update.merge(path, git(path, "branch", "--show-current"), base)


def test_a_worktree_takes_the_bases_new_commits(repo, remote):
    tree = worktree.create(repo, "topic", base="main")
    commit(tree.path, "mine")
    mainline = git(repo, "rev-parse", "main")
    assert branch_update.status(tree.path) == {
        "branch": "topic",
        "base": "main",
        "ahead": 1,
        "behind": 0,  # As last fetched.
        "dirty": False,
        "remote": True,
    }
    assert update(tree.path) == "Updated from main"
    assert (tree.path / "theirs").exists()
    assert git(repo, "rev-parse", "main") == mainline
    assert update(tree.path) == "Already up to date with main"


def test_the_local_base_counts_until_a_pull_request_is_open(repo, remote):
    git(remote, "checkout", "-q", "main")
    git(repo, "pull", "-q", "origin", "main")
    tree = worktree.create(repo, "topic", base="main")
    commit(repo, "unpushed")
    update(tree.path, "main")
    assert not (tree.path / "unpushed").exists()
    update(tree.path)
    assert (tree.path / "unpushed").exists()


def test_the_base_itself_only_fast_forwards(repo, remote):
    assert update(repo) == "Updated from main"
    assert git(repo, "rev-parse", "main") == git(remote, "rev-parse", "main")
    commit(remote, "more")
    git(remote, "push", "-q", "origin", "main")
    commit(repo, "mine")
    head = git(repo, "rev-parse", "HEAD")
    with pytest.raises(worktree.WorktreeError):
        update(repo)
    assert git(repo, "rev-parse", "HEAD") == head


def test_conflicts_are_undone_and_named(repo, remote, capsys):
    git(repo, "checkout", "-q", "-b", "topic")
    commit(repo, "theirs", "mine\n")
    head = git(repo, "rev-parse", "HEAD")
    assert branch_update.main(["fetch", str(repo), str(repo)]) == 0
    capsys.readouterr()
    assert branch_update.main(["merge", str(repo), str(repo), "topic"]) == 1
    reply = json.loads(capsys.readouterr().out)
    assert reply["conflicts"] == ["theirs"]
    assert git(repo, "rev-parse", "HEAD") == head
    assert not git(repo, "status", "--porcelain")


def test_it_leaves_unfinished_work_alone(repo, remote):
    git(repo, "checkout", "-q", "-b", "topic")
    (repo / "README").write_text("edited\n")
    with pytest.raises(worktree.WorktreeError, match="uncommitted"):
        update(repo)
    assert (repo / "README").read_text() == "edited\n"
    git(repo, "checkout", "-q", "--", "README")
    git(repo, "remote", "set-url", "origin", str(remote / "gone"))
    with pytest.raises(worktree.WorktreeError, match="Could not fetch"):
        update(repo)
    with pytest.raises(worktree.WorktreeError, match="no longer checked out"):
        branch_update.merge(repo, "main")


def test_someone_elses_merge_survives(repo, remote, monkeypatch):
    git(repo, "checkout", "-q", "-b", "topic")
    commit(repo, "theirs", "mine\n")
    branch_update.fetch(repo)
    run = worktree._git

    def meanwhile(cwd, *args, **kwargs):
        # After the last check, a terminal starts the same merge and resolves it.
        if args[:1] == ("merge",) and "--abort" not in args:
            run(repo, "merge", "origin/main", check=False)
            (repo / "theirs").write_text("resolved\n")
        return run(cwd, *args, **kwargs)

    monkeypatch.setattr(worktree, "_git", meanwhile)
    with pytest.raises(worktree.WorktreeError) as failed:
        branch_update.merge(repo, "topic")
    assert not isinstance(failed.value, branch_update.Conflicts)
    assert (repo / "theirs").read_text() == "resolved\n"
    assert git(repo, "rev-parse", "MERGE_HEAD") == git(repo, "rev-parse", "origin/main")


@pytest.mark.parametrize("stop", ["signature", "hook"])
def test_a_merge_that_cannot_be_committed_is_undone(repo, remote, stop):
    git(repo, "checkout", "-q", "-b", "topic")
    commit(repo, "mine")
    head = git(repo, "rev-parse", "HEAD")
    if stop == "signature":
        git(repo, "config", "commit.gpgsign", "true")
        git(repo, "config", "gpg.program", "false")
    else:
        hook = repo / ".git/hooks/commit-msg"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text("#!/bin/sh\necho no ticket >&2\nexit 1\n")
        hook.chmod(0o755)
    with pytest.raises(worktree.WorktreeError) as failed:
        update(repo)
    assert not isinstance(failed.value, branch_update.Conflicts)
    assert stop == "signature" or "no ticket" in str(failed.value)
    assert git(repo, "rev-parse", "HEAD") == head
    assert not git(repo, "status", "--porcelain")
    assert not branch_update._merge_head(repo)


def test_landing_work_notices_the_mainline_switching(repo, remote, monkeypatch):
    tree = worktree.create(repo, "topic", base="main")
    commit(tree.path, "mine")
    git(repo, "branch", "side")
    run = worktree._git

    def meanwhile(cwd, *args, **kwargs):
        result = run(cwd, *args, **kwargs)
        if args[:2] == ("merge", "--no-edit"):
            run(repo, "switch", "-q", "side")
        return result

    monkeypatch.setattr(worktree, "_git", meanwhile)
    with pytest.raises(worktree.WorktreeError, match="switched from main to side"):
        worktree.merge(tree)
    assert git(repo, "rev-parse", "side") != git(tree.path, "rev-parse", "HEAD")
