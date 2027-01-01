"""What a session changed, as the iPhone app gets it: files, merge state and diffs."""

import asyncio
import json
import os
import shutil
import subprocess

import pytest
from mobile_phone import phone_connected
from test_mobile import receive
from test_session_changes import saved as saved
from test_session_changes import sessions as sessions
from test_session_changes import tree as tree
from test_session_host import host_dir as host_dir
from test_worktree import commit, git
from test_worktree import repo as repo

from pcode import mobile, mobile_changes, mobile_diff, session_changes, session_commits
from pcode.mobile_changes import CommitChecks, Pulls, SessionChanges
from pcode.mobile_diff import Part, shown
from pcode.sessions import SavedSession


def files(found: dict) -> dict:
    return {f["path"]: (f["kind"], f["added"], f["removed"]) for f in found["files"]}


def diff(changes: SessionChanges, path: str) -> list[str]:
    found = next(f["id"] for f in changes.look()["files"] if f["path"] == path)
    patch, cut, _ = changes.diff(found)
    assert not cut
    return patch.split("\n")


def journal(session: SavedSession, *edits: dict) -> None:
    session.directory.mkdir(exist_ok=True)
    with (session.directory / "transcript.jsonl").open("a") as log:
        for edit in edits:
            log.write(json.dumps({"kind": "EditCompleted", **edit}) + "\n")


@pytest.fixture
def look_again(monkeypatch):
    monkeypatch.setattr(mobile_changes, "STANDING_SECONDS", -1)


def test_a_diff_outlives_the_merge_and_the_worktree(repo, saved, tree, look_again):
    commit(tree.path, "one.py", "a\n" * 9)
    git(tree.path, "mv", "one.py", "two.py")
    (tree.path / "two.py").write_text("a\n" * 9 + "-- c\n")
    git(tree.path, "commit", "-qam", "rename")
    (tree.path / "new.py").write_text("x = 1\n")
    session_changes.record(saved.directory, tree.path)
    changes = SessionChanges(saved.directory, saved.info)
    found = changes.look()
    assert files(found) == {"two.py": ("added", 10, 0), "new.py": ("added", 1, 0)}
    assert (found["state"], found["base"]) == ("uncommitted", "main")

    def unfinished() -> str:
        return mobile_changes.unfinished(session_changes.load(saved.directory))

    assert unfinished() == "Has uncommitted changes"
    assert diff(changes, "new.py") == ["@@ -0,0 +1 @@", "+x = 1"]

    git(tree.path, "add", "-A")
    git(tree.path, "commit", "-qm", "new")
    session_changes.record(saved.directory, tree.path)
    assert changes.look()["state"] == "unmerged"
    assert unfinished() == "Not merged into main"
    git(repo, "merge", "-q", "--no-ff", "--no-edit", "feature")
    assert changes.look()["state"] == "merged"
    assert unfinished() == ""  # The record is from before.
    session_changes.record(saved.directory, tree.path)
    git(repo, "worktree", "remove", "--force", str(tree.path))
    shown = diff(changes, "two.py")
    assert [line for line in shown if line[:1] in "+-"] == [*["+a"] * 9, "+-- c"]
    assert "rename from one.py" in shown
    # Only listed files are read.
    assert changes.diff("../../etc/passwd") is None


def test_a_shared_checkout_shows_the_edits_made_there(repo, sessions, tmp_path, look_again):
    session = SavedSession.create("test:local", repo)
    commit(repo, "one.py", "a\n")
    patch = "--- a/one.py\n+++ b/one.py\n@@ -1 +1 @@\n-a\n+b"
    edit = {"path": "one.py", "operation": "edited", "patch": patch, "added": 1, "removed": 1}
    elsewhere = str(tmp_path / "notes.md")
    note = {"path": elsewhere, "operation": "created", "added": 9, "omitted": "too large"}
    journal(session, edit, note)
    (repo / "one.py").write_text("b\n")
    changes = SessionChanges(session.directory, session.info)
    found = changes.look()
    assert files(found) == {
        "one.py": ("modified", 1, 1),
        os.path.realpath(elsewhere): ("added", 9, 0),
    }
    assert (found["added"], found["removed"], found["count"]) == (10, 1, 2)
    assert found["state"] == "uncommitted"
    assert diff(changes, "one.py") == ["@@ -1 +1 @@", "-a", "+b"]
    assert changes.diff(found["files"][1]["id"]) == ("", True, [])

    git(repo, "commit", "-qam", "edit")
    # The user's own later work says nothing of the session's.
    (repo / "theirs.py").write_text("t\n")
    assert changes.look()["state"] == "merged"
    git(repo, "checkout", "-qb", "topic")
    commit(repo, "one.py", "c\n")
    journal(session, {**edit, "patch": "@@ -1 +1 @@\n-b\n+c"})
    assert changes.look()["state"] == "unmerged"
    assert diff(changes, "one.py") == ["@@ -1 +1 @@", "-a", "+b", "@@ -1 +1 @@", "-b", "+c"]


def test_a_huge_diff_is_cut_short(monkeypatch):
    lines = "\n".join(f"+{number}" for number in range(3000))
    patch, cut, _ = shown("a.txt", [Part(f"@@ -0,0 +1,3000 @@\n{lines}")], False)
    assert cut and len(patch.split("\n")) == mobile_diff.MAX_LINES
    patch, cut, _ = shown("a.txt", [Part(f"@@ -0,0 +1 @@\n+{'x' * 9000}")], False)
    assert not cut and len(patch.split("\n")[1]) == mobile_diff.MAX_LINE
    assert shown("x", [Part("Binary files a/x and b/x differ")], False).patch == "Binary file"
    # The next one is read right though this one ends in the middle of a hunk.
    parts = ["@@ -1,9 +1,9 @@\n-a", "--- a/x.py\n+++ b/x.py\n@@ -5 +5 @@\n-b\n+c"]
    expected = "@@ -1,9 +1,9 @@\n-a\n@@ -5 +5 @@\n-b\n+c"
    assert shown("a.txt", [Part(part) for part in parts], True)[:2] == (expected, True)


def test_pull_requests_are_the_branchs_and_those_the_session_made(repo, saved, tree, monkeypatch):
    commit(tree.path, "one.py", "a\n")
    rows = [
        {"repo": "o/r", "number": 7, "confirmed": True, "startedAt": 100.0},
        {"repo": "o/r", "number": 7, "confirmed": True, "startedAt": 200.0},
        {"repo": "o/other", "number": 3, "confirmed": False, "startedAt": 4e9},
        {"repo": "o/..", "number": 1, "confirmed": True, "startedAt": 1.0},
    ]
    (saved.directory / "pull-requests.jsonl").write_text(
        "".join(json.dumps(row) + "\n" for row in rows) + "{half"
    )
    asked = []

    async def answer(project, env, command, *args):
        asked.append(command)
        if command == "--branch-pr":
            link = "https://github.com/o/r/pull/7"
            pull = {"number": 7, "url": link, "title": "Fix", "state": "OPEN", "isDraft": False}
            return [{**pull, "checks": "FAILURE"}]
        made = "2020-01-01T00:00:00Z"  # Before the command that only found it.
        return [{"repo": "o/other", "number": 3, "state": "OPEN", "createdAt": made}]

    monkeypatch.setattr(mobile_changes, "_pcode", answer)
    monkeypatch.setattr("pcode.trust.is_folder_trusted", lambda project: True)
    monkeypatch.setattr("pcode.remote.workspace_env", lambda project: (None, ""))
    pulls = Pulls(SessionChanges(saved.directory, saved.info))
    assert [(row["number"], row["state"]) for row in pulls.rows()] == [(7, "")]
    asyncio.run(pulls.refresh())
    (row,) = pulls.rows()
    assert (row["title"], row["checks"], row["own"]) == ("Fix", "failed", True)
    count = len(asked)
    asyncio.run(pulls.refresh())
    assert len(asked) == count  # Not due yet.
    commit(tree.path, "two.py", "b\n")
    asyncio.run(pulls.refresh())
    assert len(asked) > count  # Another commit, so another answer.


def test_ci_is_asked_about_when_due_and_for_each_commit(repo, sessions, monkeypatch):
    """In a shared checkout, which leaves no record of its own."""
    session = SavedSession.create("test:local", repo)
    session.directory.mkdir(exist_ok=True)
    asked, answers = [], [[]]

    async def answer(project, env, *args):
        asked.append(args)
        return answers[-1]

    now = [1000.0]
    monkeypatch.setattr(mobile_changes, "_pcode", answer)
    monkeypatch.setattr("pcode.trust.is_folder_trusted", lambda project: True)
    monkeypatch.setattr("pcode.remote.workspace_env", lambda project: (None, ""))
    monkeypatch.setattr(mobile_changes.time, "monotonic", lambda: now[0])
    checks = CommitChecks(SessionChanges(session.directory, session.info))

    def refresh(later: float = 0.0) -> int:
        now[0] += later
        asyncio.run(checks.refresh())
        return len(asked)

    assert refresh() == 0  # Nothing committed.
    saved = session.directory / session_commits.FILE
    saved.write_text('{"commit": "a"}\n')
    assert refresh() == 1 and checks.said is None
    assert asked[0] == ("--commit-ci", repo, session.info.id)
    assert refresh(60) == 1  # Not pushed: that can take a while.
    answers.append([{"none": "a"}])
    with saved.open("a") as log:
        log.write('{"pushed": 1}\n')
    assert refresh() == 2 and refresh(10) == 2 and refresh(6) == 3
    running = {"sha": "a", "state": "running"}
    answers.append([running])
    assert refresh(16) == 4 and checks.said == running
    answers.append(None)
    assert refresh(21) == 5 and checks.said == running  # A failure says nothing new.
    answers.append([running | {"state": "passed"}])
    assert refresh(21) == 6 and refresh(500) == 6
    with saved.open("a") as log:
        log.write('{"commit": "b"}\n')
    answers.append([])
    assert refresh() == 7 and checks.said is None


def test_ci_is_not_asked_about_in_an_untrusted_folder(repo, saved, tree, monkeypatch):
    commit(tree.path, "one.py", "a\n")
    session_changes.record(saved.directory, tree.path)
    monkeypatch.setattr("pcode.trust.is_folder_trusted", lambda project: False)

    async def answer(*args):
        raise AssertionError("asked")

    monkeypatch.setattr(mobile_changes, "_pcode", answer)
    checks = CommitChecks(SessionChanges(saved.directory, saved.info))
    asyncio.run(checks.refresh())
    assert checks.said is None


def test_a_phone_gets_the_changes_of_the_session_it_opens(saved, tree, host_dir, monkeypatch):
    commit(tree.path, "one.py", "a\n")
    session_changes.record(saved.directory, tree.path)
    monkeypatch.setattr(mobile_changes, "POLL_SECONDS", 0.05)

    async def run():
        async with mobile.listen(0) as server:
            async with phone_connected(server) as socket:

                async def ask(**message) -> None:
                    await socket.send(json.dumps({"session": saved.info.id, **message}))

                await ask(type="open")
                found = await receive(socket, "changes")
                assert files(found) == {"one.py": ("added", 1, 0)} and found["pulls"] == []
                assert found["ci"] is None
                await ask(type="diff", tag="t", file=found["files"][0]["id"])
                done = await receive(socket, "done")
                assert (done["patch"], done["cut"]) == ("@@ -0,0 +1 @@\n+a", False)
                await ask(type="diff", tag="t", file="gone")
                assert (await receive(socket, "done"))["error"]
                # Sent again once there is more.
                commit(tree.path, "two.py", "b\n")
                session_changes.record(saved.directory, tree.path)
                assert (await receive(socket, "changes"))["count"] == 2

    asyncio.run(run())


def test_a_repository_that_is_gone_breaks_nothing(repo, saved, tree):
    commit(tree.path, "one.py", "a\n")
    session_changes.record(saved.directory, tree.path)
    shutil.rmtree(repo)
    shutil.rmtree(tree.path, ignore_errors=True)
    changes = SessionChanges(saved.directory, saved.info)
    found = changes.look()
    assert found["state"] == "" and found["count"] == 1
    with pytest.raises(OSError):
        changes.diff(found["files"][0]["id"])


def test_only_the_sessions_own_files_say_where_it_stands(repo, saved, tree, look_again):
    commit(tree.path, "one.py", "a\n")
    git(repo, "merge", "-q", "--ff-only", "feature")
    (tree.path / "junk.bin").write_bytes(b"\0")
    session_changes.record(saved.directory, tree.path)
    changes = SessionChanges(saved.directory, saved.info)
    assert changes.look()["state"] == "merged"
    # Never committed, and gone with the worktree: not all of it is merged.
    (tree.path / "new.txt").write_text("x\n")
    session_changes.record(saved.directory, tree.path)
    git(repo, "worktree", "remove", "--force", str(tree.path))
    assert changes.look()["state"] == ""


def test_commits_git_threw_away_show_nothing_else(repo, saved, tree):
    commit(tree.path, "one.py", "a\n")
    session_changes.record(saved.directory, tree.path)
    record = saved.directory / "changes.json"
    data = json.loads(record.read_text())
    record.write_text(json.dumps(data | {"commits": ["1" * 40]}))
    changes = SessionChanges(saved.directory, saved.info)
    (file,) = changes.look()["files"]
    assert changes.diff(file["id"]) == ("", False, [])


def test_unfinished_changes_stay_so_while_git_fails(repo, saved, tree, monkeypatch):
    (tree.path / "new.py").write_text("x = 1\n")
    session_changes.record(saved.directory, tree.path)
    record = session_changes.load(saved.directory)
    # Committed by the user, which the record doesn't say, and not merged.
    git(tree.path, "add", "-A")
    git(tree.path, "commit", "-qm", "by hand")
    assert mobile_changes.unfinished(record, ask=False) == "Has uncommitted changes"
    assert mobile_changes.unfinished(record) == "Not merged into main"

    def fail(*args, **kwargs):
        raise subprocess.TimeoutExpired("git", 1)

    with monkeypatch.context() as patched:
        patched.setattr(mobile_changes, "_git", fail)
        assert mobile_changes.unfinished(record) == "Has uncommitted changes"
    git(repo, "merge", "-q", "--no-ff", "--no-edit", "feature")
    assert mobile_changes.unfinished(record) == ""
    # Nothing is left to finish.
    record["uncommitted"] = True
    git(repo, "worktree", "remove", "--force", str(tree.path))
    assert mobile_changes.unfinished(record) == ""
