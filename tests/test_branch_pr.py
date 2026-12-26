"""The pull request shown on a session's result: display only, never permission to act."""

import json
import sys

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import cli, review_github, trust, worktree
from pcode.board_git import _Blocked, _Checks


def pr(number, state="OPEN", **fields):
    return {
        "number": number,
        "title": "Ship it",
        "state": state,
        "isDraft": False,
        "isCrossRepository": False,
        "reviewDecision": None,
        "headRefOid": "0" * 40,
        "baseRefName": "dev",
        "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]},
    } | fields


@pytest.fixture
def tree(repo, monkeypatch):
    tree = worktree.create(repo, "topic")
    commit(tree.path, "mine")
    # After creating it: nothing here may reach for the network.
    git(repo, "remote", "add", "origin", "git@github.com:Example/Project.git")
    monkeypatch.chdir(repo)
    return tree


@pytest.fixture
def github(monkeypatch):
    """GitHub's answer (branch PRs, and the numbers of those holding HEAD) and what was asked."""
    run = _Checks.run
    answer = {"prs": [], "holding": [], "name": "example/project"}
    asked = []

    def fake(self, *args, cwd=None, stdin=""):
        if args[0] == "git":
            return run(self, *args, cwd=cwd, stdin=stdin)
        asked.append(dict(a.split("=", 1) for a in args if "=" in a and not a.startswith("query=")))
        found = {
            "nameWithOwner": answer["name"],
            "isFork": answer.get("fork", False),
            "pullRequests": {"nodes": answer["prs"]},
            "object": {
                "associatedPullRequests": {"nodes": [{"number": n} for n in answer["holding"]]}
            },
        }
        return json.dumps({"data": {"viewer": {"login": "me"}, "repository": found}})

    monkeypatch.setattr(_Checks, "run", fake)
    return answer, asked


def status(repo, path, capsys):
    code = review_github.branch_status([str(repo), str(path)])
    out = capsys.readouterr().out
    return code, json.loads(out) if out else None


def test_open_pull_request_for_the_checked_out_branch(repo, tree, github, monkeypatch, capsys):
    answer, asked = github
    answer["prs"] = [
        pr(9, "MERGED"),
        pr(7, commits={"nodes": [{"commit": {"statusCheckRollup": None}}]}),
    ]
    monkeypatch.setattr(sys, "argv", ["pcode", "--branch-pr", str(repo), str(tree.path)])
    with pytest.raises(SystemExit) as exc:
        cli.main()
    assert exc.value.code == 0
    assert json.loads(capsys.readouterr().out) == {
        "number": 7,
        "title": "Ship it",
        "url": "https://github.com/Example/Project/pull/7",
        "state": "OPEN",
        "isDraft": False,
        "branch": "topic",
        "base": "dev",
        "checks": "NONE",
        "reviews": "NONE",
    }
    head = git(tree.path, "rev-parse", "HEAD")
    assert asked == [{"owner": "Example", "name": "Project", "branch": "topic", "head": head}]


def test_a_finished_pull_request_must_hold_the_checked_out_commit(repo, tree, github, capsys):
    answer, _ = github
    answer["prs"] = [pr(9, "MERGED")]
    none = {"none": f"refs/heads/topic {git(tree.path, 'rev-parse', 'HEAD')}"}
    assert status(repo, tree.path, capsys) == (0, none)  # Moved on, or an old namesake.
    answer["holding"] = [9]  # Also when GitHub added commits to the branch.
    assert status(repo, tree.path, capsys)[1]["state"] == "MERGED"
    answer["holding"] = []
    answer["prs"] = [pr(9, "CLOSED", headRefOid=git(tree.path, "rev-parse", "HEAD"))]
    assert status(repo, tree.path, capsys)[1]["state"] == "CLOSED"
    answer["prs"] = [pr(9, isCrossRepository=True)]
    assert status(repo, tree.path, capsys) == (0, none)
    answer["fork"] = True
    assert status(repo, tree.path, capsys) == (0, None)


def test_the_projects_own_checkout(repo, tree, github, capsys):
    answer, asked = github
    answer["prs"] = [pr(7)]
    git(repo, "checkout", "-q", "-b", "side")
    assert status(repo, repo, capsys)[1]["number"] == 7
    assert asked[0]["branch"] == "side"


def test_nothing_to_ask_about(repo, tree, github, capsys):
    _, asked = github
    git(tree.path, "checkout", "-q", "--detach")
    assert status(repo, tree.path, capsys) == (0, None)
    git(repo, "remote", "set-url", "origin", "https://gitlab.com/example/project.git")
    assert status(repo, tree.path, capsys) == (0, None)
    assert not asked


def test_cannot_tell(repo, tree, github, monkeypatch, tmp_path, capsys):
    answer, asked = github
    answer["name"] = "example/other"
    assert status(repo, tree.path, capsys) == (1, None)
    asked.clear()
    monkeypatch.setattr(review_github, "is_folder_trusted", lambda path: False)
    assert status(repo, tree.path, capsys) == (1, None)
    monkeypatch.undo()
    assert not asked
    assert review_github.branch_status(["relative", str(tree.path)]) == 2


def test_failed_request_is_not_an_absent_pull_request(repo, tree, monkeypatch, capsys):
    def fail(checks, *args):
        raise _Blocked("offline")

    monkeypatch.setattr(review_github, "_api", fail)
    assert trust.is_folder_trusted(repo)
    assert status(repo, tree.path, capsys) == (1, None)
