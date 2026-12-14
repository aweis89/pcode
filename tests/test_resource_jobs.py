"""Integration tests with real standalone runners, without invoking real builds."""

import asyncio
import json
import os
import shlex
import signal
import subprocess
import sys
import time
from types import SimpleNamespace
from unittest.mock import AsyncMock

import psutil
import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode import operation_worker, resources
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


def _pid_dead(pid: int) -> bool:
    try:
        return psutil.Process(pid).status() == psutil.STATUS_ZOMBIE
    except psutil.NoSuchProcess:
        return True


def test_owner_death_with_term_immune_direct_child_finishes_ticket_and_status(tmp_path):
    # Direct child (exec) ignores SIGTERM: supervisor must kill the child
    # without self-killing before resources.finish() and publish().
    child = (
        "import os,signal,time,pathlib; signal.signal(signal.SIGTERM,signal.SIG_IGN); "
        "pathlib.Path('direct').write_text(str(os.getpid())); time.sleep(60)"
    )
    command = f"exec {shlex.quote(sys.executable)} -c {shlex.quote(child)}"
    owner_code = """
import os,sys,time
from pathlib import Path
from pcode.jobs import JobRegistry
jobs = JobRegistry(state=lambda: Path.cwd() / 'jobs')
jobs.launch(sys.argv[1], cwd=Path.cwd(), resource='build', owner_pid=os.getpid())
time.sleep(60)
"""
    owner = subprocess.Popen([sys.executable, "-c", owner_code, command], cwd=tmp_path)
    status = tmp_path / "jobs" / str(owner.pid) / "j1" / "status.json"
    marker = tmp_path / "direct"
    try:
        wait(registry(), lambda: status.exists() and marker.exists())
        snapshot = json.loads(status.read_text())
        child_pid = int(marker.read_text())
    finally:
        owner.kill()
        owner.wait()
    ticket = snapshot["ticket"]
    wait(registry(), lambda: json.loads(status.read_text()).get("exit_code") is not None)
    final = json.loads(status.read_text())
    assert final["exit_code"] == -signal.SIGKILL
    assert final["ended_at"] is not None
    assert resources.describe(ticket)["status"] == "cancelled"
    wait(registry(), lambda: _pid_dead(child_pid))


def test_untargeted_operation_reaps_crashed_supervisor(tmp_path):
    jobs = registry()
    job = jobs.launch("exec sleep 60", cwd=tmp_path, resource="", owner_pid=os.getpid())
    wait(jobs, lambda: job.pid is not None)
    child_pid = job.pid
    os.kill(job.supervisor_pid, signal.SIGKILL)
    try:
        wait(jobs, lambda: not job.running)
        assert job.exit_code == -signal.SIGKILL
        assert job.ended_at is not None
    finally:
        try:
            os.kill(child_pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


@pytest.mark.skipif(os.name != "posix", reason="POSIX process groups")
@pytest.mark.parametrize("new_group", [False, True])
def test_stopping_resource_holder_waits_for_term_immune_grandchild(tmp_path, new_group):
    # Shell exits immediately on SIGTERM while a TERM-immune grandchild lives on
    # (in the same or a new process group). Resource must not release early.
    jobs = registry()
    grandchild = (
        "import os,signal,time,pathlib; signal.signal(signal.SIGTERM,signal.SIG_IGN); "
        f"{'os.setpgrp(); ' if new_group else ''}"
        "pathlib.Path('grand').write_text(str(os.getpid())); time.sleep(60)"
    )
    spawner = (
        "import subprocess,sys,time; "
        f"subprocess.Popen([sys.executable,'-c',{grandchild!r}]); time.sleep(60)"
    )
    holder = jobs.launch(
        f"{shlex.quote(sys.executable)} -c {shlex.quote(spawner)}", cwd=tmp_path, resource="build"
    )
    marker = tmp_path / "grand"
    wait(jobs, lambda: marker.exists() and holder.pid is not None)
    grand_pid = int(marker.read_text())
    waiter = jobs.launch("echo next", cwd=tmp_path, resource="build")
    wait(jobs, lambda: waiter.position == 1)
    assert jobs.stop(holder)
    # Give the shell a moment to exit on SIGTERM; while grandchild is alive,
    # the resource lease must stay held and waiter must stay queued.
    time.sleep(0.2)
    jobs.refresh()
    assert not _pid_dead(grand_pid)
    assert resources.describe(holder.ticket)["status"] == "running"
    assert waiter.queued
    wait(jobs, lambda: not waiter.running)
    assert _pid_dead(grand_pid)
    assert resources.describe(holder.ticket)["status"] == "cancelled"
    assert waiter.exit_code == 0 and jobs.read_output(waiter)[0].strip() == "next"


def test_resource_holder_waits_for_background_descendant_on_clean_exit(tmp_path):
    jobs = registry()
    gate = tmp_path / "release"
    grandchild = (
        "import os,time,pathlib; "
        "pathlib.Path('bg').write_text(str(os.getpid())); "
        f"gate = pathlib.Path({str(gate)!r})\n"
        "while not gate.exists(): time.sleep(0.02)\n"
    )
    cmd = f"{shlex.quote(sys.executable)} -c {shlex.quote(grandchild)} &"
    holder = jobs.launch(cmd, cwd=tmp_path, resource="build")
    marker = tmp_path / "bg"
    wait(jobs, lambda: marker.exists())
    waiter = jobs.launch("echo after", cwd=tmp_path, resource="build")
    wait(jobs, lambda: waiter.position == 1)
    # Shell exited immediately, yet the background descendant still holds the lease.
    time.sleep(0.2)
    jobs.refresh()
    assert holder.running and waiter.queued
    assert resources.describe(holder.ticket)["status"] == "running"
    gate.write_text("go")
    wait(jobs, lambda: not holder.running and not waiter.running)
    assert holder.exit_code == 0 and waiter.exit_code == 0
    assert resources.describe(holder.ticket)["status"] == "succeeded"


def test_traditional_non_owned_job_handles_term_immune_child_without_refresh(tmp_path):
    jobs = registry()
    child = (
        "import os,signal,time,pathlib; signal.signal(signal.SIGTERM,signal.SIG_IGN); "
        "pathlib.Path('imm').write_text(str(os.getpid())); time.sleep(60)"
    )
    job = jobs.launch(f"exec {shlex.quote(sys.executable)} -c {shlex.quote(child)}", cwd=tmp_path)
    marker = tmp_path / "imm"
    wait(jobs, lambda: marker.exists())
    child_pid = int(marker.read_text())
    # Send SIGTERM directly without calling jobs.refresh() to verify the
    # supervisor itself escalates and cleans up the TERM-immune child.
    os.killpg(job.supervisor_pid, signal.SIGTERM)
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        status = json.loads(job.status_path.read_text())
        if status.get("exit_code") is not None:
            break
        time.sleep(0.05)
    else:
        pytest.fail("supervisor did not escalate and publish exit status")
    assert status["exit_code"] == -signal.SIGKILL
    wait(jobs, lambda: _pid_dead(child_pid))


@pytest.mark.skipif(os.name != "posix", reason="POSIX process groups")
def test_operation_stop_kills_separate_process_group_and_fails_closed(tmp_path, monkeypatch):
    jobs = registry()
    child = (
        "import os,signal,time,pathlib; signal.signal(signal.SIGTERM,signal.SIG_IGN); "
        "os.setpgrp(); pathlib.Path('sep').write_text(str(os.getpid())); time.sleep(60)"
    )
    spawner = f"import subprocess,sys; subprocess.Popen([sys.executable,'-c',{child!r}])"
    job = jobs.launch(
        f"{shlex.quote(sys.executable)} -c {shlex.quote(spawner)}",
        cwd=tmp_path,
        resource="",
        owner_pid=os.getpid(),
    )
    marker = tmp_path / "sep"
    wait(jobs, lambda: marker.exists() and not job.running)
    child_pid = int(marker.read_text())
    # Supervisor and shell already exited, leaving child alive in its own pgrp.
    assert not _pid_dead(child_pid)
    monkeypatch.setattr(operation_worker, "STOP_GRACE_SECONDS", 0.2)
    operation_worker._stop(job)
    assert _pid_dead(child_pid)
    # Fail closed if a session child cannot be killed within the grace window.
    monkeypatch.setattr(resources, "session_pids", lambda leader, include_leader=False: [999999])
    monkeypatch.setattr(resources, "signal_session", lambda *a, **kw: True)
    with pytest.raises(OSError, match="executor remains bound"):
        operation_worker._stop(job)


def test_nonprintable_resource_names_rejected(tmp_path):
    for bad in ("a\tb", "a\nb", "\x1b", "foo\x00bar"):
        with pytest.raises(ValueError):
            resources.canonical_target(tmp_path, bad)
        with pytest.raises(ValueError):
            resources.register_resource(tmp_path, bad, [])
        with pytest.raises(ValueError):
            resources.enqueue(tmp_path, bad, "s", "j", "")


def test_linux_create_time_drift_tolerance(tmp_path, monkeypatch):
    ticket = resources.enqueue(tmp_path, "build", "s", "j1", "")
    assert resources.try_acquire(ticket)
    real_process = psutil.Process
    recorded = resources.describe(ticket)["process_started"]

    class DriftedProcess:
        def __init__(self, pid):
            self._inner = real_process(pid)

        def create_time(self):
            return recorded + drift

        def status(self):
            return self._inner.status()

    monkeypatch.setattr(resources.psutil, "Process", DriftedProcess)
    # Small btime rounding drift (~1s on Linux) must NOT reap a live lease.
    drift = 1.0
    assert resources.describe(ticket)["status"] == "running"
    # Large mismatch indicates PID reuse and must reap the stale lease.
    drift = 10.0
    assert resources.describe(ticket)["status"] == "cancelled"
