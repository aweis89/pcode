"""Real local Git checks; no network or GitHub credentials required."""

import json
import subprocess

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode.board_git import _Blocked, _Checks, _Unverified, completion_reason


@pytest.fixture
def feature(repo, tmp_path):
    tree = tmp_path / "feature"
    git(repo, "worktree", "add", "-b", "feature", str(tree))
    commit(tree, "first")
    one = git(tree, "rev-parse", "--short", "HEAD")
    commit(tree, "second")
    return tree, [one, git(tree, "rev-parse", "HEAD")]


def test_no_commits_left_to_caller(tmp_path):
    assert completion_reason(tmp_path, tmp_path, [], ["edited"], {}) is None


def test_coverage_and_shared_status(repo):
    commit(repo, "a[1]")
    sha = git(repo, "rev-parse", "HEAD")
    (repo / "unrelated").write_text("pending")
    git(repo, "add", "unrelated")
    assert completion_reason(repo, repo, [sha], ["a[1]"], {})
    assert completion_reason(repo, repo, [sha], ["a[1]"], {}, unscoped=True) == "Merged into main"
    assert completion_reason(repo, repo, [sha], [], {}, unscoped=True) is None
    assert (
        completion_reason(repo, repo, [sha], ["a[1]"], {"requirement": "committed"}, unscoped=True)
        is None
    )
    assert completion_reason(repo, repo, [sha], [], {}) is None
    assert completion_reason(repo, repo, [sha], ["README"], {}) is None
    for invalid in ("HEAD", "deadbeef", "--help"):
        assert completion_reason(repo, repo, [sha, invalid], [], {}) is None
    (repo / "a[1]").unlink()
    assert completion_reason(repo, repo, [sha], ["a[1]"], {}) is None
    git(repo, "add", "-u")
    assert completion_reason(repo, repo, [sha], ["a[1]"], {}) is None


def test_merged_session_ignores_other_work_but_checks_all_its_files(repo, feature):
    tree, commits = feature
    (repo / "other-session").touch()

    def reason(workspace):
        # Only one file had an edit event; the other was written by a shell command.
        return completion_reason(repo, workspace, commits, ["first"], {}, unscoped=True)

    assert reason(repo) is None  # Not yet merged.
    git(repo, "merge", "--ff-only", "feature")
    assert reason(repo) == "Merged into main"
    (tree / "extra").touch()
    assert reason(tree) is None  # Dedicated worktrees still need to be clean.
    (repo / "second").write_text("pending")
    assert reason(repo) is None
    git(repo, "restore", "second")
    (repo / "first").unlink()
    assert reason(repo) is None


def test_workspace_relative_paths_and_abandoned_commit(repo):
    nested = repo / "nested"
    nested.mkdir()
    commit(nested, "edited")
    sha = git(repo, "rev-parse", "HEAD")
    policy = {"requirement": "committed"}
    assert completion_reason(repo, nested, [sha], ["./edited"], policy)
    git(repo, "reset", "--hard", "HEAD~1")
    assert completion_reason(repo, repo, [sha], ["nested/edited"], policy) is None


def test_linked_and_removed_worktree(repo, feature):
    tree, commits = feature
    paths = ["first", "second"]
    policy = {"requirement": "committed"}
    assert completion_reason(repo, tree, commits, paths, policy)
    assert completion_reason(repo, tree, commits[1:], paths, policy) is None
    assert completion_reason(repo, tree, commits, paths, {}) is None
    assert completion_reason(repo, tree, commits, paths, {"baseline": "feature"})
    (tree / "unrelated").touch()
    assert completion_reason(repo, tree, commits, paths, policy) is None
    (tree / "unrelated").unlink()
    git(repo, "merge", "--ff-only", "feature")
    git(repo, "worktree", "remove", str(tree))
    (repo / "first").unlink()
    assert completion_reason(repo, tree, commits, paths, {})
    for mode in ("manual", "unknown"):
        assert completion_reason(repo, tree, commits, paths, {"requirement": mode}) is None


def test_origin_default_and_live_push(repo, feature, tmp_path):
    tree, commits = feature
    remote = tmp_path / "remote.git"
    git(repo, "init", "--bare", str(remote))
    git(repo, "remote", "add", "origin", str(remote))
    git(repo, "push", "origin", "main", "feature")
    git(repo, "remote", "set-head", "origin", "feature")
    assert completion_reason(repo, tree, commits, [], {"requirePush": True})
    git(repo, "merge", "--ff-only", "feature")
    assert (
        completion_reason(repo, tree, commits, [], {"baseline": "main", "requirePush": True})
        is None
    )
    pushed = {"requirement": "pushed"}
    assert completion_reason(repo, tree, commits, [], pushed)
    git(remote, "update-ref", "-d", "refs/heads/feature")
    assert completion_reason(repo, tree, commits, [], pushed) is None


def test_pr_and_ci(repo, feature, monkeypatch):
    tree, commits = feature
    tip = commits[-1]
    policy = {"requirement": "pr", "requireCI": True}
    pr = {"headRefOid": tip, "state": "OPEN", "baseRefName": "main"}
    run = {"headSha": tip, "status": "completed", "conclusion": "success"}
    responses = {"pr": [pr], "run": [run]}
    original = _Checks.run

    def fake(self, tool, *args, **kwargs):
        if tool == "gh":
            assert args[1:4] == ("list", "--repo", "github.com/example/repo")
            return json.dumps(responses[args[0]])
        return original(self, tool, *args, **kwargs)

    monkeypatch.setattr(_Checks, "run", fake)
    git(repo, "remote", "add", "upstream", "git@github.com:upstream/repo.git")
    assert completion_reason(repo, tree, commits, [], policy) is None
    git(repo, "remote", "add", "origin", "https://example.org/example/repo.git")
    assert completion_reason(repo, tree, commits, [], policy) is None
    git(repo, "remote", "set-url", "origin", "https://github.com/example/repo.git")
    assert completion_reason(repo, tree, commits, [], policy)
    for bad in ({"state": "CLOSED"}, {"baseRefName": "other"}, {"headRefOid": "bad"}):
        responses["pr"] = [pr | bad]
        assert completion_reason(repo, tree, commits, [], policy) is None
    responses["pr"] = [pr]
    for runs in ([], [run | {"headSha": "bad"}], [run, run | {"conclusion": "failure"}]):
        responses["run"] = runs
        assert completion_reason(repo, tree, commits, [], policy) is None
    git(repo, "merge", "--no-ff", "-m", "merge", "feature")
    responses["run"] = [run]
    assert completion_reason(repo, tree, commits, [], {"requireCI": True}) is None
    run["headSha"] = git(repo, "rev-parse", "HEAD")
    assert completion_reason(repo, repo, [run["headSha"]], ["second"], {})
    assert completion_reason(repo, tree, commits, [], {"requireCI": True})


def test_timeout_blocks(repo, monkeypatch):
    sha = git(repo, "rev-parse", "HEAD")

    def timeout(args, **kwargs):
        assert 0 < kwargs["timeout"] <= 15
        raise subprocess.TimeoutExpired(args, kwargs["timeout"])

    monkeypatch.setattr(subprocess, "run", timeout)
    assert completion_reason(repo, repo, [sha], [], {}) is None


def test_a_long_session_is_verified_in_a_fixed_number_of_git_processes(repo, monkeypatch):
    shas = []
    for index in range(12):
        commit(repo, f"file{index}")
        shas.append(git(repo, "rev-parse", *(["--short"] if index % 2 else []), "HEAD"))
    full = git(repo, "rev-list", "--reverse", "-12", "HEAD").splitlines()
    paths = {f"file{index}" for index in range(12)}
    calls = []
    run = subprocess.run
    monkeypatch.setattr(subprocess, "run", lambda args, **kw: calls.append(args) or run(args, **kw))
    checks = _Checks(repo)
    assert checks.verify_commits(shas, paths) == full
    assert len(calls) == 2
    with pytest.raises(_Unverified, match="do not cover other"):
        checks.verify_commits(shas, paths | {"other"})
    with pytest.raises(_Blocked, match="Uncommitted"):
        checks.verify_commits(shas, set(), {"file3"})
    # macOS can't check out a name that isn't UTF-8, but history can hold one.
    blob = subprocess.check_output(["git", "hash-object", "-w", "--stdin"], cwd=repo, input=b"")
    entry = b"100644 blob " + blob.strip() + b"\tbad\xffname\n"
    odd_tree = subprocess.check_output(["git", "mktree"], cwd=repo, input=entry).decode().strip()
    odd = git(repo, "commit-tree", "-m", "odd", odd_tree)
    assert checks.verify_commits([*shas, odd], paths) == [*full, odd]
    tree = git(repo, "rev-parse", "HEAD^{tree}")
    for bad in ("deadbeef", tree):
        with pytest.raises(_Blocked, match="Invalid session commit"):
            checks.verify_commits([shas[0], bad, shas[1]], set())


def test_a_probe_reads_checkout_facts_once_but_branch_tips_every_time(repo, monkeypatch):
    calls = []
    run = subprocess.run
    monkeypatch.setattr(subprocess, "run", lambda args, **kw: calls.append(args) or run(args, **kw))
    facts = {}
    for _ in range(3):
        checks = _Checks(repo, facts)
        checks.verify_workspace(repo, [git(repo, "rev-parse", "HEAD")], set(), False)
    names = [" ".join(args) for args in calls]
    assert sum("--show-toplevel" in name for name in names) == 1
    assert sum("status" in name for name in names) == 3
