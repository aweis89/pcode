"""Integration tests with real standalone runners, without invoking real builds."""

import asyncio
import json
import os
import shlex
import subprocess
import sys
import time
from types import SimpleNamespace
from unittest.mock import AsyncMock

import psutil
import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode import resources
from pcode.jobs import COMMAND_SANDBOX, JobRegistry, _app_build, registry
from pcode.shell_tools import JobShell


def wait(jobs, predicate):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        jobs.refresh()
        if predicate():
            return
        time.sleep(0.02)
    pytest.fail(str([(j.summary(), jobs.read_output(j)) for j in jobs.jobs.values()]))


@pytest.fixture
def held(tmp_path):
    ticket = resources.enqueue(tmp_path, "build", "owner", "j7", "building")
    assert resources.try_acquire(ticket)
    try:
        yield ticket
    finally:
        resources.finish(ticket, "succeeded")


def test_foreground_returns_queue_handle_and_explicit_wait_collects_result(tmp_path, held):
    ctx = SimpleNamespace(emit=AsyncMock(), tool_call_id="call", capabilities={})
    tool = JobShell(workdir=tmp_path)._make_toolset()
    jobs = registry()
    result = asyncio.run(tool.shell(ctx, "echo done", resource="build", timeout=10))
    assert "waiting for build" in result and "held by owner/j7" in result
    job = jobs.get("j1")
    assert job.queued and jobs.announceable(job)
    assert "position 1" in asyncio.run(tool.job_output(job.id))
    assert "waiting for build" in asyncio.run(tool.list_jobs())
    assert not job.waiting and job.pid is None
    assert json.loads(job.status_path.read_text())["started_at"] is None
    resources.finish(held, "succeeded")
    result = asyncio.run(tool.wait_for_job(ctx, job.id, timeout=10))
    assert "done" in result and "exit 0" in result
    assert job.submitted_at < job.started_at <= job.ended_at
    assert resources.describe(job.ticket)["status"] == "succeeded"


def test_resource_never_bypasses_shell_policy_or_launches_on_invalid_name(tmp_path):
    ctx = SimpleNamespace(emit=AsyncMock(), tool_call_id="call", capabilities={})
    tool = JobShell(workdir=tmp_path, denied_commands=["touch"])._make_toolset()
    with pytest.raises(ModelRetry):
        asyncio.run(tool.shell(ctx, "touch forbidden", resource="build"))
    with pytest.raises(ModelRetry, match="Resource name"):
        asyncio.run(tool.shell(ctx, "echo safe", resource="  "))
    assert not registry().jobs


def test_stopping_waiter_cancels_without_starting(tmp_path, held):
    jobs = registry()
    job = jobs.launch("touch should-not-run", cwd=tmp_path, resource="build")
    wait(jobs, lambda: job.position == 1)
    assert jobs.stop(job)
    wait(jobs, lambda: resources.describe(job.ticket)["status"] == "cancelled")
    assert resources.describe(job.ticket)["started_at"] is None
    assert not (tmp_path / "should-not-run").exists()


def test_stop_running_holder_releases_to_waiter(tmp_path):
    jobs = registry()
    job = jobs.launch("exec sleep 60", cwd=tmp_path, resource="build")
    wait(jobs, lambda: job.pid is not None)
    assert "running" in job.summary() and "build" in job.summary()
    next_job = jobs.launch("exit 4", cwd=tmp_path, resource="build")
    wait(jobs, lambda: next_job.position == 1)
    assert jobs.stop(job)
    wait(jobs, lambda: not next_job.running)
    assert resources.describe(job.ticket)["status"] == "cancelled"
    assert resources.describe(next_job.ticket)["status"] == "failed"
    assert next_job.exit_code == 4
    with pytest.raises(ProcessLookupError):
        os.kill(job.pid, 0)


def test_adopt_waiter_with_sandbox_and_filtered_environment(tmp_path, held, monkeypatch):
    root = tmp_path / "registry"
    terminal = JobRegistry(state=lambda: root)
    terminal._home = root / "99999"
    terminal.session = "session"
    host = JobRegistry(state=lambda: root)
    monkeypatch.setenv("PCODE_PROFILE_ID", "test-profile")
    token = COMMAND_SANDBOX.set(lambda directory: ["env", "SANDBOXED=yes"])
    try:
        job = terminal.launch(
            'echo "${SANDBOXED}:${PCODE_PROFILE_ID-unset}"',
            cwd=tmp_path,
            env={"PATH": os.defpath},
            resource="build",
            purpose="testing",
        )
    finally:
        COMMAND_SANDBOX.reset(token)
    try:
        wait(terminal, lambda: job.position == 1)
        record = json.loads((job.directory.parent / "registry.json").read_text())
        assert record["jobs"][job.id]["ticket"] == job.ticket
        assert terminal.release()
        (adopted,) = host.adopt_orphans()
        assert adopted.queued and adopted.ticket == job.ticket
        row = resources.describe(job.ticket)
        assert row["pid"] == job.supervisor_pid and row["profile_id"] == "TEST-PROFILE"
        assert row["session_id"] == "session" and row["purpose"] == "testing"
        resources.finish(held, "succeeded")
        wait(host, lambda: not adopted.running)
        assert host.read_output(adopted)[0] == "yes:unset\n"
    finally:
        host.reset()
        terminal.reset()


@pytest.mark.parametrize("queued", [True, False])
def test_owner_death_cancels_operation_without_orphaning_children(tmp_path, held, queued):
    if not queued:
        resources.finish(held, "succeeded")
    # A real parent process disappearing, not an artificial PID. Leave a
    # TERM-immune grandchild behind the shell to exercise group cleanup.
    child = (
        "import os,signal,time,pathlib; signal.signal(signal.SIGTERM,signal.SIG_IGN); "
        "pathlib.Path('child').write_text(str(os.getpid())); time.sleep(60)"
    )
    command = f"{shlex.quote(sys.executable)} -c {shlex.quote(child)} & wait"
    owner_code = """
import os,sys,time
from pathlib import Path
from pcode.jobs import JobRegistry
jobs = JobRegistry(state=lambda: Path.cwd() / 'jobs')
job = jobs.launch(sys.argv[1], cwd=Path.cwd(), resource='build', owner_pid=os.getpid())
time.sleep(60)
"""
    owner = subprocess.Popen([sys.executable, "-c", owner_code, command], cwd=tmp_path)
    directory = tmp_path / "jobs" / str(owner.pid) / "j1"
    status = directory / "status.json"
    marker = tmp_path / "child"
    try:
        wait(registry(), lambda: status.exists() and (queued or marker.exists()))
        snapshot = json.loads(status.read_text())
        assert (snapshot["pid"] is None) == queued
    finally:
        owner.kill()
        owner.wait()
    ticket = snapshot["ticket"]
    wait(registry(), lambda: resources.describe(ticket)["status"] == "cancelled")
    if queued:
        assert not marker.exists()
    else:
        pid = int(marker.read_text())
        wait(
            registry(),
            lambda: (
                not psutil.pid_exists(pid) or psutil.Process(pid).status() == psutil.STATUS_ZOMBIE
            ),
        )


def test_app_build_recognition_is_narrow_and_adds_system_path(tmp_path):
    assert not _app_build(tmp_path, "make app")
    (tmp_path / "app/scripts").mkdir(parents=True)
    (tmp_path / "app/scripts/build.sh").touch()
    (tmp_path / "app/ghostty.lock").touch()
    for cmd in ["make app", "make app-check", "make app-test ONLY='Foo/test\\(\\)'"]:
        assert _app_build(tmp_path, cmd)
    for cmd in [
        "make app-build",
        "echo make app",
        "make app\nid",
        "make app | cat",
        "make app-test ONLY=$(id)",
    ]:
        assert not _app_build(tmp_path, cmd)
    (tmp_path / "make").write_text('#!/bin/sh\necho "$PATH"\n')
    (tmp_path / "make").chmod(0o755)
    jobs = registry()
    job = jobs.launch("make app-test", cwd=tmp_path, env={"PATH": f"{tmp_path}:{os.defpath}"})
    wait(jobs, lambda: not job.running)
    assert job.resource == "app-build" and job.ticket
    assert "/usr/sbin" in jobs.read_output(job)[0].strip().split(os.pathsep)
