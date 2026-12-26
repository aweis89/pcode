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
    assert branch_update.update(tree.path) == "Updated from main"
    assert (tree.path / "theirs").exists()
    assert git(repo, "rev-parse", "main") == mainline
    assert branch_update.update(tree.path) == "Already up to date with main"


def test_the_local_base_counts_until_a_pull_request_is_open(repo, remote):
    git(remote, "checkout", "-q", "main")
    git(repo, "pull", "-q", "origin", "main")
    tree = worktree.create(repo, "topic", base="main")
    commit(repo, "unpushed")
    branch_update.update(tree.path, "main")
    assert not (tree.path / "unpushed").exists()
    branch_update.update(tree.path)
    assert (tree.path / "unpushed").exists()


def test_the_base_itself_only_fast_forwards(repo, remote):
    assert branch_update.update(repo) == "Updated from main"
    assert git(repo, "rev-parse", "main") == git(remote, "rev-parse", "main")
    commit(remote, "more")
    git(remote, "push", "-q", "origin", "main")
    commit(repo, "mine")
    head = git(repo, "rev-parse", "HEAD")
    with pytest.raises(worktree.WorktreeError):
        branch_update.update(repo)
    assert git(repo, "rev-parse", "HEAD") == head


def test_conflicts_are_undone_and_named(repo, remote, capsys):
    git(repo, "checkout", "-q", "-b", "topic")
    commit(repo, "theirs", "mine\n")
    head = git(repo, "rev-parse", "HEAD")
    assert branch_update.main(["update", str(repo), str(repo)]) == 1
    reply = json.loads(capsys.readouterr().out)
    assert reply["conflicts"] == ["theirs"]
    assert git(repo, "rev-parse", "HEAD") == head
    assert not git(repo, "status", "--porcelain")


def test_it_leaves_unfinished_work_alone(repo, remote):
    git(repo, "checkout", "-q", "-b", "topic")
    (repo / "README").write_text("edited\n")
    with pytest.raises(worktree.WorktreeError, match="uncommitted"):
        branch_update.update(repo)
    assert (repo / "README").read_text() == "edited\n"
    git(repo, "checkout", "-q", "--", "README")
    git(repo, "remote", "set-url", "origin", str(remote / "gone"))
    with pytest.raises(worktree.WorktreeError, match="Could not fetch"):
        branch_update.update(repo)
    git(repo, "checkout", "-q", "--detach")
    with pytest.raises(worktree.WorktreeError, match="No branch"):
        branch_update.update(repo)
