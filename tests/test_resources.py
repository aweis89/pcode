import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

from pcode import resources


@pytest.fixture
def project(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    root = tmp_path / "project"
    root.mkdir()
    return root.resolve()


def test_builtin_shared_with_linked_worktree(project):
    subprocess.run(["git", "init", "-q", project], check=True)
    subprocess.run(
        [
            "git",
            "-c",
            "user.email=test@example.org",
            "-c",
            "user.name=Test",
            "commit",
            "-qm",
            "root",
            "--allow-empty",
        ],
        cwd=project,
        check=True,
    )
    linked = project.parent / "linked"
    subprocess.run(["git", "worktree", "add", "-q", "--detach", linked], cwd=project, check=True)
    (project / "app/scripts").mkdir(parents=True)
    (project / "app/scripts/build.sh").touch()
    (project / "app/ghostty.lock").touch()
    (project / "tmp").mkdir()
    (linked / "tmp").symlink_to(project / "tmp")
    for alias in [
        "app-build",
        "pcode/app-build",
        "tmp/ghosttykit.building",
        str(linked / "tmp/ghosttykit.building"),
        str(project / "tmp/ghosttykit.building"),
    ]:
        assert resources.canonical_target(linked, alias) == "app-build"
    assert resources.list_resources(linked)[0]["builtin"]
    a = resources.enqueue(project, "app-build", "a", "j1", "build")
    b = resources.enqueue(linked, "pcode/app-build", "b", "j2", "test")
    assert not resources.try_acquire(b)
    assert resources.describe(b)["workspace"] == str(project)
    assert resources.try_acquire(a)
    resources.finish(a, "failed")
    assert resources.try_acquire(b)


def test_registration_alias_collision_is_atomic(project):
    assert resources.list_resources(project) == []
    assert resources.canonical_target(project, "app-build") == "app-build"
    path = project / "cache"
    path.mkdir()
    (project / "link").symlink_to(path)
    lock = str(path / "test.lock")
    assert resources.canonical_target(project, "./link/test.lock") == lock
    entry = resources.register_resource(project, " test ", ["cache/test.lock", "ci"])
    assert resources.register_resource(project, "test", ["ci"]) == entry
    assert resources.canonical_target(project, "link/test.lock") == "test"
    assert resources.canonical_target(project, " ci ") == "test"
    assert resources.canonical_target(project.parent, "ci") == "ci"
    with pytest.raises(ValueError):
        resources.register_resource(project, "another", ["foo", lock])
    assert resources.list_resources(project) == [entry]
    with pytest.raises(ValueError):
        resources.register_resource(project, " ", [])
    a = resources.enqueue(project, "compile", "a", "j", "")
    with pytest.raises(ValueError):
        resources.register_resource(project, "test", ["compile"])
    resources.finish(a, "cancelled")
    resources.register_resource(project, "test", ["compile"])
    assert resources.canonical_target(project, "compile") == "test"


def test_logical_names_cannot_be_redirected(project):
    assert resources.canonical_target(project, "service/staging") == "service/staging"
    assert resources.canonical_target(project, "./service/staging") == str(
        project / "service/staging"
    )
    resources.register_resource(project, "service/staging", ["deploy"])
    resources.register_resource(project, "service/prod", [])
    for name, alias in [("service/prod", "service/staging"), ("deploy", "alias")]:
        with pytest.raises(ValueError):
            resources.register_resource(project, name, [alias])
    assert resources.canonical_target(project, "service/staging") == "service/staging"
    assert resources.canonical_target(project, "deploy") == "service/staging"


def test_fifo_cancellation_and_independent_queues(project):
    a, b, c = [resources.enqueue(project, "compile", s, "j", "build") for s in "abc"]
    assert len({a, b, c}) == 3
    assert resources.describe(c)["position"] == 3
    assert not resources.try_acquire(c)
    assert resources.try_acquire(a)
    start = resources.describe(a)["started_at"]
    assert start and resources.try_acquire(a)
    assert resources.describe(a)["started_at"] == start
    assert resources.describe(c)["holder"]["id"] == a
    assert resources.describe(c)["position"] == 2
    assert resources.try_acquire(resources.enqueue(project, "other", "a", "j", ""))
    assert resources.try_acquire(resources.enqueue(project.parent, "compile", "a", "j", ""))
    resources.finish(b, "cancelled")
    assert resources.describe(c)["queue_depth"] == resources.describe(c)["position"] == 1
    assert not resources.try_acquire(c)
    resources.finish(a, "succeeded")
    resources.finish(a, "cancelled")
    assert resources.describe(a)["status"] == "succeeded"
    assert not resources.try_acquire(b)
    assert resources.try_acquire(c)
    assert resources.describe(c)["position"] == 0
    with pytest.raises(ValueError):
        resources.finish(c, "running")


@pytest.mark.parametrize("acquire", [True, False])
def test_process_death_reaps_holder_or_waiter_across_profiles(project: Path, acquire):
    script = """
from pathlib import Path
import sys
from pcode import resources
workspace = Path(sys.argv[1])
resources.register_resource(workspace,'compile',['build'])
ticket = resources.enqueue(workspace,'compile','other','j','run')
if sys.argv[2] == 'True':
    assert resources.try_acquire(ticket)
print(ticket,flush=True)
sys.stdin.readline()
"""
    with subprocess.Popen(
        [sys.executable, "-c", script, str(project), str(acquire)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
        env={**os.environ, "PCODE_PROFILE_ID": "alternate"},
    ) as child:
        try:
            ticket = child.stdout.readline().strip()
            assert ticket
            assert resources.describe(ticket)["profile_id"] == "ALTERNATE"
            assert not resources.try_acquire(ticket)
            next_ticket = resources.enqueue(project, "build", "local", "j", "build")
            assert not resources.try_acquire(next_ticket)
            assert resources.describe(ticket)["purpose"] == ""
            assert resources.describe(next_ticket)["holder"] is None
            assert [row["id"] for row in resources.active_jobs(project)] == [next_ticket]
        finally:
            child.terminate()
            child.wait(timeout=5)
    assert resources.try_acquire(next_ticket)
    stale = resources.describe(ticket)
    assert stale["status"] == "cancelled" and stale["finished_at"]
    assert stale["position"] is None


@pytest.mark.skipif(os.name != "posix", reason="POSIX supervisor session")
@pytest.mark.parametrize("new_group", [True, False])
def test_orphaned_command_retains_lease_until_exit(project, new_group):
    # Child stays alive reading our pipe even when its supervisor is killed.
    script = """
import subprocess, sys
from pathlib import Path
from pcode import resources
ticket = resources.enqueue(Path(sys.argv[1]), 'test', 'owner', 'j', '')
assert resources.try_acquire(ticket)
subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'],
                 process_group=0 if sys.argv[2] == 'True' else None)
print(ticket, flush=True)
sys.stdin.read()
"""
    with subprocess.Popen(
        [sys.executable, "-c", script, str(project), str(new_group)],
        start_new_session=True,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    ) as supervisor:
        try:
            ticket = supervisor.stdout.readline().strip()
            assert ticket
        finally:
            supervisor.kill()
            supervisor.wait(timeout=5)
        next_ticket = resources.enqueue(project, "test", "local", "j", "")
        assert not resources.try_acquire(next_ticket)
        assert [row["id"] for row in resources.active_jobs(project)] == [ticket, next_ticket]
        supervisor.stdin.close()
    deadline = time.monotonic() + 5
    while len(resources.active_jobs(project)) > 1 and time.monotonic() < deadline:
        time.sleep(0.02)
    assert resources.describe(ticket)["status"] == "cancelled"
    assert resources.try_acquire(next_ticket)
