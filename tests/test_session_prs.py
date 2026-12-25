"""Pull requests found in finished commands. `gh` here is a script, never GitHub's."""

import json
import os
import time

import pytest
from conftest import written

from pcode import session_prs
from pcode.jobs import JobRegistry, isolated_registry
from pcode.pr_history import created

URL = "https://github.com/other/repo/pull/8"
LAST = "gh pr create --fill 2>&1 | tail -1"


@pytest.mark.parametrize(
    "command, confirmed",
    [
        ("gh pr create --fill", True),
        ("cd ../other && direnv exec . gh pr create --title 'a; b' --body x", True),
        ("gh api repos/other/repo/pulls -f title=a -f head=b -f base=c --jq .html_url", True),
        (LAST, False),
        ("cd ../other && git push -u origin x && direnv exec . " + LAST, False),
        ("GH_HOST=github.com gh pr create --fill", False),
        (f"direnv exec ~/c sh -c 'git push -q 2>&1 | tail -2; {LAST}'", False),
        ("gh pr list --head x; gh pr create --fill", False),
        ('url="$(gh pr create --fill)"; echo "$url"', False),
        ("gh -R other/repo pr new --fill", False),
        ("if git push; then gh pr create --fill; fi", False),
        ("gh pr create --fill 2>&1 | tail -1; gh pr view --json url", False),
    ],
)
def test_creating_commands(command, confirmed):
    assert created(command, URL + "\n", 0) == ("other/repo", 8, confirmed)


@pytest.mark.parametrize(
    "command",
    [
        "gh pr view --json url --jq .url",
        "gh pr list | tail -1",
        "gh pr view --json url || gh pr create --fill 2>&1 | tail -1",
        "./lookup || gh pr create --fill",
        './lookup || url="$(gh pr create --fill)"',
        'url="$(gh pr view --json url --jq .url)"; echo "$url"',
        "gh pr create --help",
        "gh pr create --fill --dry-run 2>&1 | tail -1",
        "echo 'gh pr create'",
        f"sh -c 'gh pr view || {LAST}'",
        "grep -r 'gh pr create' docs | tail -1",
        "cat <<'EOF'\ngh pr create\nEOF",
        f"gh pr create --fill 2>&1 | tail -1; echo {URL}",
        "gh api repos/other/repo/pulls/8 --jq .html_url",
    ],
)
def test_other_commands(command):
    assert created(command, URL + "\n", 0) is None


def test_output_that_proves_nothing():
    existing = f'a pull request for branch "x" into branch "main" already exists:\n{URL}\n'
    assert created("gh pr create --fill 2>&1", existing, 0) is None
    assert created("gh pr create --fill", existing, 1) is None
    assert created(LAST, URL, 1) is None
    assert created(LAST, URL, None) is None
    assert created(LAST, "", 0) is None
    assert created(LAST, URL + "\n" + URL + "2", 0) is None


@pytest.fixture
def gh(tmp_path, monkeypatch):
    path = tmp_path / "bin/gh"
    path.parent.mkdir()
    path.write_text(f"#!/bin/sh\necho 'Creating pull request' >&2\necho {URL}\n")
    path.chmod(0o755)
    monkeypatch.setenv("PATH", f"{path.parent}{os.pathsep}{os.environ['PATH']}")


@pytest.fixture
def session(tmp_path):
    directory = tmp_path / "session"
    directory.mkdir()
    return directory


def rows(session):
    path = session / session_prs.FILE
    deadline = time.monotonic() + 10
    while not written(path) and time.monotonic() < deadline:
        time.sleep(0.02)
    return [json.loads(line) for line in path.read_text().splitlines()]


def finish(registry, job):
    deadline = time.monotonic() + 10
    while job.running and time.monotonic() < deadline:
        registry.refresh()
        time.sleep(0.02)
    assert job.exit_code == 0


@pytest.mark.parametrize("isolated", [False, True])
def test_a_finished_job_is_saved_with_the_session(gh, session, tmp_path, isolated):
    """Outside any repository, and for an isolated worker's own jobs."""

    def run(registry):
        # Finishes after the turn that launched it.
        command = "gh pr create --fill"
        return registry.launch(command, cwd=tmp_path, pulls=session_prs.owner(command))

    with session_prs.capture(session):
        if isolated:
            with isolated_registry() as registry:
                job = run(registry)
                finish(registry, job)
        else:
            registry = JobRegistry()
            job = run(registry)
    if not isolated:
        finish(registry, job)
    (row,) = rows(session)
    assert (row["repo"], row["number"], row["confirmed"]) == ("other/repo", 8, True)
    assert row["startedAt"] == job.started_at <= row["endedAt"]


def test_only_commands_that_could_create_one_are_looked_at(session):
    assert session_prs.owner("gh pr create") is None  # No session.
    with session_prs.capture(session):
        assert session_prs.owner("direnv exec . gh pr create") == session
        assert session_prs.owner("gh pr view 8") is None
        assert session_prs.owner("make test") is None


def test_a_job_handed_over_keeps_its_session(gh, session, tmp_path):
    """/detach, or a host that stopped: another pcode sees the command finish."""
    before, after = JobRegistry(), JobRegistry()
    job = before.launch("sleep 1; gh pr create --fill", cwd=tmp_path, pulls=session)
    taken = after._adopt(json.loads(json.dumps(job.record())), job.id)
    finish(after, taken)
    assert [row["number"] for row in rows(session)] == [8]
    ordinary = before.launch("true", cwd=tmp_path)
    assert ordinary.record()["pulls"] == ""


def test_a_job_that_finished_with_no_pcode_running(gh, session, tmp_path):
    state = tmp_path / "jobs"
    before = JobRegistry(state=lambda: state)
    job = before.launch("gh pr create --fill", cwd=tmp_path, pulls=session)
    while not job.status_path.exists() or '"exit_code": 0' not in job.status_path.read_text():
        time.sleep(0.02)
    # Its host died: the record names a process that is gone.
    (record,) = [p for p in state.rglob("*.json") if "owner_pid" in p.read_text()]
    data = json.loads(record.read_text()) | {"owner_pid": None}
    home = record.parent.rename(state / "999999-gone")
    entry = data["jobs"][job.id]
    entry["directory"] = str(home / job.id)
    (home / record.name).write_text(json.dumps(data))
    assert JobRegistry(state=lambda: state).adopt_orphans() == []
    assert [row["number"] for row in rows(session)] == [8]


def test_an_isolated_workers_last_job_is_not_lost(gh, session, tmp_path):
    with session_prs.capture(session), isolated_registry() as registry:
        job = registry.launch("gh pr create --fill", cwd=tmp_path, pulls=session)
        while not job.status_path.exists() or '"exit_code": 0' not in job.status_path.read_text():
            time.sleep(0.02)
    assert [row["number"] for row in rows(session)] == [8]


def test_a_long_log_is_read_from_its_end(tmp_path, monkeypatch):
    monkeypatch.setattr(session_prs, "MAX_OUTPUT", 100)
    log = tmp_path / "log"
    log.write_text("é" * 200 + "\n" + URL + "\n")
    assert session_prs._output(log) == URL + "\n"
