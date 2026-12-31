"""Which commits in a shared checkout are the session's own."""

import asyncio
import json
import os
import subprocess
import threading
import time
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from test_worktree import git
from test_worktree import repo as repo

from pcode import change_events, commit_ci, session_commits, session_prs
from pcode.agent import create_coder
from pcode.board_git import _Checks
from pcode.jobs import Job, JobRegistry
from pcode.live import AgentRuntime
from pcode.sessions import SavedSession


@pytest.fixture
def session(tmp_path):
    directory = tmp_path / "session"
    directory.mkdir()
    return directory


def finish(registry, job):
    deadline = time.monotonic() + 20
    while job.running and time.monotonic() < deadline:
        registry.refresh()
        time.sleep(0.02)
    registry.finish_recording()


def run(session, repo, command, cwd=None):
    with session_prs.capture(session):
        commits = session_commits.owner(command)
    registry = JobRegistry()
    job = registry.launch(command, cwd=cwd or repo, commits=commits)
    finish(registry, job)
    return job


def rows(session):
    try:
        lines = (session / session_commits.FILE).read_text().splitlines()
    except FileNotFoundError:
        return []
    return [json.loads(line) for line in lines]


def head(repo):
    return git(repo, "rev-parse", "HEAD").strip()


ADD = "echo x >> a.txt; git add -A; "


@pytest.mark.parametrize(
    "command",
    [
        "git commit -m 'fix'",  # Git prints it.
        "git commit -q -m 'fix the thing'",
        'git -c user.name=\'A B\' --no-pager commit -qm "fix the \\"thing\\"" | tail -1',
        "git commit -q -F - <<'EOF'\nfix: the long thing\n\nWhy.\nEOF",
    ],
)
def test_a_commit_a_command_shows_it_made(repo, session, command):
    run(session, repo, ADD + command)
    (row,) = rows(session)
    assert row["commit"] == head(repo)
    assert row["root"] == row["main"] == str(repo.resolve())
    assert row["branch"] == row["base"] == git(repo, "branch", "--show-current").strip()


def test_nobody_elses_commit_is_claimed(repo, session, tmp_path):
    """Another session commits in the same checkout while this one's command runs."""
    other = tmp_path / "other"
    other.mkdir()
    for command in (
        "sleep 2; git log --oneline | grep commit",
        "sleep 2; false && git commit -qm 'fix the thing'",
        "sleep 2; git commit -qm 'nothing is staged here'",
        # Named in the command, or in part the same as its own.
        "git commit -q --allow-empty -m 'mine'; sleep 2; git log | grep 'somebody else did this'",
        "sleep 2; git commit -qm 'fix: somebody else did this too'",
        # Printed, by one that commits nothing.
        "sleep 2; git push; git log -1 --format='[main %h] %s'",
        "sleep 2; sh -c 'git commit -q --allow-empty -F /dev/null'",
    ):
        thread = threading.Thread(target=run, args=(session, repo, command))
        thread.start()
        time.sleep(0.5)
        run(other, repo, ADD + "git commit -qm 'somebody else did this'")
        thread.join()
    assert rows(session) == []
    assert len(rows(other)) == 7


def test_one_that_can_not_be_told_is_left_out(repo, session):
    # What a script or the user commits, and a subject that is anyone's.
    run(session, repo, "git add -A; echo 'git commit' -q --allow-empty -m 'by a script' | sh")
    run(session, repo, ADD + "git commit -qm wip")
    # Two with the same subject at once: one of them can be another session's.
    run(session, repo, ADD + "git commit -qm 'fix the thing'; sleep 1.1; " + ADD
        + "git commit -qm 'fix the thing'")  # fmt: skip
    run(session, repo, "make test")
    made = [row["commit"] for row in rows(session)]
    assert made == []


def test_an_amended_commit_is_still_its_own(repo, session):
    run(session, repo, ADD + "git commit -qm 'fix the thing'; git commit -q --amend --no-edit")
    assert rows(session)[-1]["commit"] == head(repo)


def test_the_marker_only_this_command_was_given(repo, session):
    """`git commit -qF file` says nothing, but its entry in the log has our own action."""
    message = session / "message"
    message.write_text("a subject the command has not\n")
    (repo / "a.txt").write_text("a\n")
    git(repo, "add", "-A")
    before = time.time()
    marker = "commit (job 0123)"
    env = {**os.environ, "GIT_REFLOG_ACTION": marker}
    subprocess.run(["git", "commit", "-qF", str(message)], cwd=repo, env=env, check=True)
    job = Job("j1", f"git commit -qF {message}", session, 0, before, False, cwd=repo)
    (session / "output.log").write_text("")
    job.exit_code, job.ended_at, job.commits = 0, time.time() + 1, session
    session_commits.record(job)
    assert rows(session) == []
    job.receipt = change_events.CommitReceipt(SimpleNamespace(), SimpleNamespace(), None, marker)
    session_commits.record(job)
    assert [row["commit"] for row in rows(session)] == [head(repo)]


def test_a_push_is_saved_once_there_is_a_commit(repo, session):
    run(session, repo, "git push origin main")
    assert rows(session) == []
    run(session, repo, ADD + "git commit -qm 'fix the thing'")
    run(session, repo, "git push origin main | tail -1")
    assert ["commit" in row for row in rows(session)] == [True, False]


def test_a_commit_elsewhere_and_one_after_a_handover(repo, session, tmp_path):
    before, after = JobRegistry(), JobRegistry()
    command = f"sleep 1; cd {repo}; {ADD} git commit -qm 'fix the thing'"
    job = before.launch(command, cwd=tmp_path, commits=session)
    finish(after, after._adopt(json.loads(json.dumps(job.record())), job.id))
    (row,) = rows(session)
    assert (row["commit"], row["root"]) == (head(repo), str(repo.resolve()))


def test_the_newest_commit_is_looked_up_where_it_was_pushed(repo, session, tmp_path):
    run(session, repo, ADD + "git commit -qm 'fix the thing'")
    mine = head(repo)
    found = session_commits.latest(session, repo, without=set())
    assert found["commits"] == [mine] and found["shared"]
    assert session_commits.latest(session, repo, without={found["root"]}) is None
    assert session_commits.latest(session, tmp_path, without=set()) is None
    checks = _Checks(repo)
    assert commit_ci.candidates(checks, found) == []

    # Another session's commit, pushed with it: CI ran on that one, and tested both.
    git(repo, "commit", "--allow-empty", "-m", "someone else's")
    theirs, base = head(repo), f"refs/remotes/origin/{found['base']}"
    git(repo, "update-ref", base, theirs)
    assert commit_ci.candidates(checks, found) == [mine, theirs]
    # On a branch of its own, too: not only the end of it, which can be much later.
    git(repo, "update-ref", "-d", base)
    git(repo, "update-ref", "refs/remotes/origin/topic", theirs)
    assert commit_ci.candidates(checks, found | {"branch": "topic"}) == [mine, theirs]


def test_a_commit_rebased_before_it_was_pushed(repo, session):
    start = head(repo)
    run(session, repo, ADD + "git commit -qm 'fix the thing'")
    found = session_commits.latest(session, repo, without=set())
    git(repo, "reset", "-q", "--hard", start)
    git(repo, "commit", "--allow-empty", "-m", "someone else's")
    base = f"refs/remotes/origin/{found['base']}"
    git(repo, "update-ref", base, "HEAD")
    assert commit_ci.candidates(_Checks(repo), found) == []
    git(repo, "cherry-pick", found["commits"][0])
    git(repo, "update-ref", base, "HEAD")
    assert commit_ci.candidates(_Checks(repo), found) == [head(repo)]


@pytest.mark.parametrize(
    ("command", "subjects"),
    [
        ("git commit -am 'fix it' -m 'why'", {"fix it"}),
        ('git commit --message="say \\"hi\\"" && git push', {'say "hi"'}),
        ("git commit -qm 'it'\"'\"'s here'", {"it's here"}),
        ('git add -A && git commit -q -m "$(cat <<\'EOF\'\na "b" c\n\nd\nEOF\n)"', {'a "b" c'}),
        ("git commit -qF - <<EOF\none\ntwo\n\nthree\nEOF\n", {"one two"}),
        ("git commit -qF message; cat <<EOF\nnot this\nEOF\n", set()),
        ("git commit -q --amend --no-edit; echo 'not this'", set()),
        ("git commit -qF message\ncat <<EOF\nnot this\nEOF", set()),
        ("git log --grep 'fix it' | grep commit", set()),
    ],
)
def test_the_subject_is_read_from_the_commits_own_message(command, subjects):
    assert session_commits._subjects(command) == subjects


def test_the_newest_commit_is_not_the_last_one_saved(repo, session):
    """A command that commits and then watches CI ends after a later one that commits."""
    where = dict.fromkeys(("root", "main"), str(repo)) | {"branch": "main", "base": "main"}
    saved = [{"commit": "b", "at": 20, **where}, {"commit": "a", "at": 10, **where}]
    (session / session_commits.FILE).write_text("".join(json.dumps(r) + "\n" for r in saved))
    assert session_commits.latest(session, repo, without=set())["commits"] == ["b"]


def test_a_job_nobody_saw_end_claims_nothing(repo, session):
    start = time.time()
    (repo / "a.txt").write_text("x")
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", "fix the thing by hand")
    job = Job("j1", "make && git commit -qm 'fix the thing by hand'", session, 0, start, False)
    (session / "output.log").write_text("")
    job.cwd, job.commits, job.exit_code = repo, session, -9
    session_commits.record(job)
    assert rows(session) == []


def test_a_strange_command_is_read_quickly(session):
    start = time.monotonic()
    with session_prs.capture(session):
        assert session_commits.owner("git " * 30_000) is None
    session_commits._MAKES.search("git" + " -c" * 60 + " x")
    session_commits._subjects("git commit " + "-c " * 5000 + '"' + "\\\\" * 5000)
    assert time.monotonic() - start < 2


def test_the_shell_tool_saves_what_a_turn_commits(repo, tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.delenv("GIT_REFLOG_ACTION", raising=False)
    saved = SavedSession.create("test:local", repo)
    message = tmp_path / "message"
    message.write_text("a subject the command has not\n")
    (repo / "a.txt").write_text("x")
    # Quiet, so only the action it was given in the log shows whose commit it is.
    calls = iter([f"git add -A && git commit -qF {message}"])

    async def model(messages, info):
        if command := next(calls, None):
            arguments = json.dumps({"command": command})
            yield {0: DeltaToolCall(name="shell", json_args=arguments, tool_call_id="c")}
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
    deadline = time.monotonic() + 10
    while not rows(saved.directory) and time.monotonic() < deadline:
        time.sleep(0.02)
    assert [row["commit"] for row in rows(saved.directory)] == [head(repo)]
    saved.close()
