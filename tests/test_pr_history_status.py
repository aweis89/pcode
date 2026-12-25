"""Saved links are not review snapshots or permission to act on a PR."""

import json
import sys

import pytest
from test_worktree import git
from test_worktree import repo as repo

from pcode import cli, trust
from pcode.board_git import _Blocked, _Checks
from pcode.review_github import history_status, session_pr_status


@pytest.fixture
def checkout(repo, monkeypatch):
    git(repo, "remote", "add", "origin", "git@github.com:Example/Project.git")
    monkeypatch.chdir(repo)
    return [str(repo), "example/project"]


@pytest.fixture
def github(monkeypatch):
    run = _Checks.run
    calls = []
    response = {"nameWithOwner": "example/project"}

    def fake(self, *args, cwd=None, stdin=""):
        if args[0] == "git":
            assert args[1] == "remote"
            return run(self, *args, cwd=cwd, stdin=stdin)
        assert args[:6] == ("gh", "api", "--hostname", "github.com", "graphql", "-f")
        assert args[7:] == ("-f", "owner=Example", "-f", "name=Project")
        assert args[6].startswith("query=query(")
        calls.append(args[6])
        return json.dumps({"data": {"repository": response}})

    monkeypatch.setattr(_Checks, "run", fake)
    return response, calls


def pr(number, **fields):
    return {
        "number": number,
        "title": "Improve pagination",
        "state": "OPEN",
        "isDraft": False,
        "branch": "topic",
        "base": "dev",
        "createdAt": "2026-10-01T12:34:56Z",
    } | fields


def test_batched_history_status_cli(checkout, github, monkeypatch, capsys):
    response, calls = github
    response.update(
        pr3=pr(3, isDraft=True, canMerge=True, url="https://example.org"),
        pr5=pr(5, state="MERGED"),
        pr7=pr(7, state="CLOSED"),
        pr1=pr(1),  # Not requested.
    )
    monkeypatch.setattr(
        sys, "argv", ["pcode", "--pr-history-status", *checkout, "3", "5", "7", "5"]
    )
    with pytest.raises(SystemExit) as exc:
        cli.main()
    assert exc.value.code == 0
    (query,) = calls
    assert query.count("pullRequest(") == 3
    assert all(f"pr{n}: pullRequest(number:{n})" in query for n in (3, 5, 7))
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert rows == [
        {"repo": "Example/Project", **pr(3, isDraft=True)},
        {"repo": "Example/Project", **pr(5, state="MERGED")},
        {"repo": "Example/Project", **pr(7, state="CLOSED")},
    ]


def test_untrusted_checkout_cannot_run_project_commands(
    checkout, monkeypatch, shipped_folder_trust
):
    monkeypatch.setattr(_Checks, "run", lambda *_: pytest.fail("untrusted checkout"))
    assert history_status([*checkout, "1"]) != 0


def test_wrong_origin_or_working_directory_never_uses_github(
    checkout, github, tmp_path, monkeypatch
):
    _, calls = github
    assert history_status([checkout[0], "different/repo", "1"]) != 0
    monkeypatch.chdir(tmp_path)
    assert history_status([*checkout, "1"]) != 0
    assert not calls


@pytest.mark.parametrize("ids", [[], ["0"], ["-1"], ["3) {title}"], ["2147483648"], ["1"] * 51])
def test_bad_requests_fail_before_lookup(checkout, github, ids):
    assert history_status([*checkout, *ids]) == 2
    assert not github[1]


def test_unverifiable_rows_do_not_supply_status(checkout, github, capsys):
    response, _ = github
    response.update(
        pr1=pr(True), pr2=pr(1), pr3=pr(3, isDraft="false"), pr4=pr(4, state="BAD"), pr5=None
    )
    assert history_status([*checkout, "1", "2", "3", "4", "5", "6"]) == 0
    assert not capsys.readouterr().out
    response.update(nameWithOwner="another/project", pr1=pr(1))
    assert history_status([*checkout, "1"]) != 0
    assert not capsys.readouterr().out


def test_session_status_covers_other_repositories(tmp_path, monkeypatch, capsys):
    """Asked from the session's project, which need not be a repository."""
    monkeypatch.chdir(tmp_path)
    trust.set_trust(tmp_path, True)
    rollup = {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE"}}}]}
    response = {
        "nameWithOwner": "Other/Repo",
        "pr3": pr(3, reviewDecision=None, commits=rollup),
        "pr4": pr(4, reviewDecision="APPROVED", commits={"nodes": []}),
        "pr5": pr(5),
    }

    def fake(self, *args, cwd=None, stdin=""):
        assert args[0] == "gh"  # Git is asked nothing.
        assert args[7:] == ("-f", "owner=other", "-f", "name=repo")
        return json.dumps({"data": {"repository": response}})

    monkeypatch.setattr(_Checks, "run", fake)
    assert session_pr_status([str(tmp_path), "other/repo", "3", "4", "5"]) == 0
    rows = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert [(r["repo"], r["number"], r["checks"], r["reviews"]) for r in rows] == [
        ("other/repo", 3, "FAILURE", "NONE"),
        ("other/repo", 4, "NONE", "APPROVED"),
    ]
    for name in ("other/..", "other", "other/repo/x", "o ther/repo"):
        assert session_pr_status([str(tmp_path), name, "3"]) == 1
    trust.set_trust(tmp_path, False)
    monkeypatch.setattr(_Checks, "run", lambda *_: pytest.fail("untrusted project"))
    assert session_pr_status([str(tmp_path), "other/repo", "3"]) == 1


@pytest.mark.parametrize("failure", ["offline", "origin", "trust"])
def test_change_during_request_keeps_only_saved_links(checkout, repo, monkeypatch, capsys, failure):
    run = _Checks.run

    def changed(self, *args, cwd=None, stdin=""):
        if args[0] != "gh":
            return run(self, *args, cwd=cwd, stdin=stdin)
        if failure == "offline":
            raise _Blocked("unavailable")
        if failure == "origin":
            git(repo, "remote", "set-url", "origin", "git@github.com:Example/Other.git")
        else:
            trust.set_trust(repo, False)
        return json.dumps(
            {"data": {"repository": {"nameWithOwner": "Example/Project", "pr1": pr(1)}}}
        )

    monkeypatch.setattr(_Checks, "run", changed)
    assert history_status([*checkout, "1"]) != 0
    assert not capsys.readouterr().out
