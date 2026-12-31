"""What CI says of the commit a session's work was pushed in, for Pcode.app."""

import json
import re
from pathlib import Path

import pytest
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import commit_ci, worktree
from pcode.board_git import _Checks
from pcode.sessions import session_root


def run(name, conclusion="SUCCESS", number=1, workflow="ci", done=True, **fields):
    return {
        "__typename": "CheckRun",
        "name": name,
        "status": "COMPLETED" if done else "IN_PROGRESS",
        "conclusion": conclusion if done else None,
        "detailsUrl": f"https://github.com/example/project/actions/runs/{number}",
        "startedAt": "2026-12-28T10:00:00Z",
        "completedAt": "2026-12-28T10:05:00Z" if done else None,
        "checkSuite": {"workflowRun": {"runNumber": number, "workflow": {"name": workflow}}},
    } | fields


def test_a_failure_shows_before_the_rest_is_done():
    said = commit_ci.verdict(
        [run("lint"), run("test", "FAILURE", number=2), run("app", done=False)]
    )
    assert said["state"] == "failed" and said["failing"] == ["ci / test"]
    assert (said["passed"], said["running"], said["total"]) == (1, 1, 3)
    assert said["failingURL"].endswith("/2") and said["finishedAt"] == ""


def test_a_check_run_again_replaces_its_earlier_run():
    said = commit_ci.verdict([run("test", number=9), run("test", "FAILURE", number=4)])
    assert said["state"] == "passed" and said["total"] == 1
    assert said["finishedAt"] == "2026-12-28T10:05:00Z"


def test_a_failed_job_waiting_to_run_again_is_running():
    waiting = run("test", number=4, done=False, status="QUEUED", startedAt=None)
    for nodes in (
        [run("test", "FAILURE", number=4), waiting],
        [waiting, run("test", "FAILURE", number=4)],
    ):
        assert commit_ci.verdict(nodes)["state"] == "running"


@pytest.mark.parametrize(
    ("nodes", "state"),
    [
        ([run("a"), run("b", "CANCELLED")], "passed"),
        ([run("b", "CANCELLED")], "cancelled"),
        ([run("a", "TIMED_OUT")], "failed"),
        ([run("a", done=False)], "running"),
        ([{"__typename": "StatusContext", "context": "ext", "state": "ERROR"}], "failed"),
        ([{"__typename": "StatusContext", "context": "ext", "state": "PENDING"}], "running"),
        ([run("a", "SKIPPED"), run("b", "NEUTRAL")], None),
        ([], None),
    ],
)
def test_what_checks_add_up_to(nodes, state):
    said = commit_ci.verdict(nodes)
    assert (said and said["state"]) == state


@pytest.fixture
def pushed(repo, monkeypatch):
    """A session whose commit was merged into a mainline that then moved on, and pushed."""
    git(repo, "remote", "add", "origin", "git@github.com:Example/Project.git")
    tree = worktree.create(repo, "topic")
    mine = commit(tree.path, "mine") or git(tree.path, "rev-parse", "HEAD")
    monkeypatch.chdir(repo)
    base = git(repo, "branch", "--show-current").strip()
    git(repo, "merge", "--no-ff", "-m", "land", "topic")
    landing = git(repo, "rev-parse", "HEAD").strip()
    git(repo, "commit", "--allow-empty", "-m", "someone else's")
    later = git(repo, "rev-parse", "HEAD").strip()
    git(repo, "update-ref", f"refs/remotes/origin/{base}", later)
    mine = git(tree.path, "rev-parse", "topic").strip()
    record = {
        "root": str(tree.path), "main": str(repo), "branch": "topic", "base": base,
        "commits": [mine], "landed": [mine],
    }  # fmt: skip
    return repo, record, (mine, landing, later)


def test_looks_forward_from_the_sessions_commit(pushed):
    repo, record, commits = pushed
    assert commit_ci.candidates(_Checks(repo), record) == list(commits)


def test_nothing_that_is_not_pushed(pushed):
    repo, record, (mine, landing, _) = pushed
    git(repo, "update-ref", f"refs/remotes/origin/{record['base']}", f"{landing}^1")
    assert commit_ci.candidates(_Checks(repo), record) == []
    # Unless it is out on its own branch.
    git(repo, "update-ref", "refs/remotes/origin/topic", mine)
    assert commit_ci.candidates(_Checks(repo), record) == [mine]


def test_newer_work_is_not_shown_ci_on_older_work(pushed):
    repo, record, _ = pushed
    commit(Path(record["root"]), "more")
    more = git(record["root"], "rev-parse", "HEAD").strip()
    grown = record | {"commits": [*record["commits"], more]}
    assert commit_ci.candidates(_Checks(repo), grown) == []


def test_a_record_that_does_not_know_its_base(pushed):
    repo, record, _ = pushed
    assert commit_ci.candidates(_Checks(repo), record | {"base": "", "branch": ""}) == []
    assert commit_ci.candidates(_Checks(repo), {}) == []


@pytest.fixture
def ask(pushed, monkeypatch, capsys):
    repo, record, commits = pushed
    directory = session_root() / "s1"
    directory.mkdir(parents=True)
    (directory / "changes.json").write_text(json.dumps({"version": 1, "files": []} | record))
    ran, real = {}, _Checks.run

    def fake(self, *args, cwd=None, stdin=""):
        if args[0] == "git":
            return real(self, *args, cwd=cwd, stdin=stdin)
        found = {"nameWithOwner": "example/project"}
        asked = next(arg for arg in args if arg.startswith("query="))
        for index, sha in enumerate(re.findall(r'oid:"(\w+)"', asked)):
            nodes = ran.get(sha)
            found[f"c{index}"] = {
                "oid": sha,
                "statusCheckRollup": {"contexts": {"nodes": nodes}} if nodes else None,
            }
        return json.dumps({"data": {"viewer": {"login": "me"}, "repository": found}})

    monkeypatch.setattr(_Checks, "run", fake)

    def ask(session="s1"):
        code = commit_ci.commit_status([str(repo), session])
        out = capsys.readouterr().out
        return code, json.loads(out) if out else None

    return ask, ran, commits


def test_the_first_commit_with_checks_speaks_for_the_work(ask):
    status, ran, (mine, landing, later) = ask
    assert status() == (0, {"none": mine})
    ran[later] = [run("test", "FAILURE")]
    ran[landing] = [run("test")]
    code, said = status()
    assert code == 0 and said["sha"] == landing and said["state"] == "passed"
    assert said["url"] == f"https://github.com/Example/Project/commit/{landing}/checks"


def test_the_newest_of_several_worktrees_speaks(ask, pushed):
    status, ran, (mine, landing, _) = ask
    repo, record, _ = pushed
    first = git(repo, "rev-list", "--max-parents=0", "HEAD").split()[0]
    older = record | {"commits": [first]}
    file = session_root() / "s1" / "changes.json"
    file.write_text(json.dumps({"version": 1, "worktrees": [older, record]}))
    assert status() == (0, {"none": mine})


def test_a_link_elsewhere_is_not_followed(ask):
    status, ran, (mine, *_) = ask
    ran[mine] = [run("x", "FAILURE", detailsUrl="https://elsewhere.example/run")]
    assert status()[1]["failingURL"] == f"https://github.com/Example/Project/commit/{mine}/checks"


def test_says_nothing_of_a_session_it_does_not_know(ask):
    assert ask[0]("unknown") == (0, None)
    assert ask[0]("../s1")[0] == 2


def test_asks_nobody_in_an_untrusted_folder(ask, monkeypatch):
    monkeypatch.setattr(commit_ci, "is_folder_trusted", lambda path: False)
    assert ask[0]() == (1, None)


def test_a_session_in_a_shared_checkout(ask, pushed):
    status, ran, (mine, landing, later) = ask
    repo, record, _ = pushed
    ran[landing], ran[later] = [run("test", done=False)], [run("test", "FAILURE")]
    directory = session_root() / "s2"
    directory.mkdir()
    assert status("s2") == (0, None)
    row = {"commit": landing, "at": 1, "root": str(repo), "main": str(repo)}
    row |= {"branch": record["base"], "base": record["base"]}
    lines = [json.dumps(row), json.dumps({"pushed": 1.0}), "cut off"]
    (directory / "commits.jsonl").write_text("\n".join(lines))
    code, said = status("s2")
    assert code == 0 and (said["sha"], said["state"]) == (landing, "running")
    # One that is gone from the repository says nothing.
    (directory / "commits.jsonl").write_text(json.dumps(row | {"commit": "0" * 40}))
    assert status("s2") == (0, None)
