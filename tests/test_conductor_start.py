"""Focused startup tests. test_conductor_wake exercises the live app/agent race."""

import argparse
import asyncio
import os
import subprocess
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from filelock import FileLock

from pcode import app_spawn, host, remote, spare_host
from pcode import conductor_start as start
from pcode.conductor_tools import conductor_state_dir
from pcode.host_protocol import HostEntry, list_hosts, write_entry
from pcode.preferences import load_preferences, save_preferences
from pcode.profile_secrets import set_variable
from pcode.profiles import DEFAULT_PROFILE_ID, Profile, ProfilesConfig, save_profiles
from pcode.remote import HostError
from pcode.sessions import SavedSession, archive_session

WORK = "11111111-2222-3333-4444-555555555555"


@pytest.fixture(autouse=True)
def hosts(tmp_path, monkeypatch):
    with tempfile.TemporaryDirectory(prefix="pc-cs-", dir="/tmp") as raw:
        monkeypatch.setenv("PCODE_HOST_DIR", raw)
        monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
        yield Path(raw)


@pytest.fixture
def spawn(hosts, monkeypatch):
    process = SimpleNamespace(pid=os.getpid(), poll=Mock(return_value=None), terminate=Mock())
    mock = Mock(return_value=("1234abcd", process, hosts / "host.log"))
    monkeypatch.setattr(remote, "spawn_host", mock)
    monkeypatch.setattr(remote, "request_host", AsyncMock(return_value={"startup_pending": False}))
    return mock


def test_spawn_host_passes_explicit_env_and_profile_to_parser(tmp_path, monkeypatch):
    monkeypatch.setenv("PARENT_ONLY_SECRET", "parent")
    popen = Mock()
    monkeypatch.setattr(spare_host, "claim", lambda *args: None)
    monkeypatch.setattr(spare_host, "start", lambda *args: None)
    monkeypatch.setattr(subprocess, "Popen", popen)
    remote.spawn_host(
        workspace=tmp_path, conductor=True, conductor_profile=WORK, env={"HOME": str(tmp_path)}
    )
    argv = popen.call_args.args[0]
    parsed = host._parser().parse_args(argv[len(spare_host.HOST_COMMAND) :])
    assert parsed.conductor and parsed.conductor_profile == WORK
    assert "PARENT_ONLY_SECRET" not in popen.call_args.kwargs["env"]
    assert os.environ["PARENT_ONLY_SECRET"] == "parent"


@pytest.mark.anyio
async def test_agent_uses_profile_not_project_or_ui_and_leaves_other_hosts_alone(
    spawn, monkeypatch
):
    save_profiles(ProfilesConfig(profiles=[Profile(id=WORK, name="Work", directories=[])]))
    set_variable(WORK, "WORK_PROFILE_API_KEY", "work-value")
    save_preferences(conductor_profile=DEFAULT_PROFILE_ID)
    monkeypatch.setenv("PCODE_PROFILE_ID", DEFAULT_PROFILE_ID)
    for key in ("DATABASE_URL", "DIRENV_DIR", "PYTHONPATH", "ANTHROPIC_API_KEY", "PCODE_LLM_PROXY"):
        monkeypatch.setenv(key, "project")
    workspace = conductor_state_dir(WORK)
    other = HostEntry(
        "abcd1234", os.getpid(), "", str(workspace), conductor=True, profile_id=DEFAULT_PROFILE_ID
    )
    write_entry(other)
    monkeypatch.setattr(remote, "stop_entry", AsyncMock())
    entry = await start.ensure_conductor(WORK)
    assert entry.profile_id == WORK and Path(entry.workspace) == workspace.resolve()
    assert load_preferences()["conductor_profile"] == DEFAULT_PROFILE_ID
    assert os.environ["PCODE_PROFILE_ID"] == DEFAULT_PROFILE_ID
    assert "WORK_PROFILE_API_KEY" not in os.environ
    options = spawn.call_args.kwargs
    assert options["conductor_profile"] == WORK and options["no_worktree"]
    env = options["env"]
    assert env["PCODE_PROFILE_ID"] == WORK and env["WORK_PROFILE_API_KEY"] == "work-value"
    assert "project" not in env.values()
    remote.stop_entry.assert_not_called()


def test_lazy_resume_honors_pointer_lock_and_reset(tmp_path):
    workspace = conductor_state_dir(DEFAULT_PROFILE_ID).resolve()

    def save(path):
        session = SavedSession.create("test", path)
        session.close()
        return session.info.id

    older = save(workspace)
    latest = save(workspace)
    archive_session(save(workspace))
    save(tmp_path)
    assert start._resume(workspace, None) == (latest, "test")
    opened = SavedSession.open(latest, None, workspace)
    try:
        assert start._resume(workspace, None) == (older, "test")
    finally:
        opened.close()
    start.record_conductor_session(DEFAULT_PROFILE_ID, older)
    assert start._resume(workspace, None) == (older, "test")
    start.record_conductor_reset(DEFAULT_PROFILE_ID)
    assert start._resume(workspace, None) == (None, None)


@pytest.mark.parametrize("resume", [True, False])
def test_app_selection_sets_next_agent_resume(spawn, resume, monkeypatch):
    monkeypatch.setenv("PROJECT_ONLY", "ignored")
    monkeypatch.setenv("PATH", "/project/.venv/bin:" + os.environ["PATH"])
    workspace = conductor_state_dir(DEFAULT_PROFILE_ID).resolve()
    session = SavedSession.create("test", workspace)
    session.close()
    selector = session.info.id if resume else None
    args = argparse.Namespace(
        conductor=True,
        workspace=None,
        session_dir=None,
        resume=selector,
        fork=False,
        fork_turn=None,
        model="other",
        no_save=False,
        sandbox=False,
        no_sandbox=False,
    )
    assert not app_spawn.spawn_for_app(args)["existing"]
    env = spawn.call_args.kwargs["env"]
    assert "PROJECT_ONLY" not in env and "/project/.venv/bin" not in env["PATH"]
    assert spawn.call_args.kwargs["resume"] == selector
    assert spawn.call_args.kwargs["model"] == ("test" if resume else "other")
    assert start._resume(workspace, None) == ((selector, "test") if resume else (None, None))
    assert app_spawn.spawn_for_app(args)["existing"]
    spawn.assert_called_once()


@pytest.mark.anyio
async def test_invalid_profile_timeout_and_lock_contention(hosts, spawn):
    for profile in ("", "unknown"):
        with pytest.raises(HostError):
            await start.ensure_conductor(profile)
    with pytest.raises(HostError, match="positive"):
        await start.ensure_conductor(DEFAULT_PROFILE_ID, timeout=0)
    with FileLock(hosts / f"conductor-{DEFAULT_PROFILE_ID.lower()}.lock"):
        with pytest.raises(HostError, match="lock"):
            await start.ensure_conductor(DEFAULT_PROFILE_ID, timeout=0.05)
    spawn.assert_not_called()


@pytest.mark.anyio
async def test_child_registration_wins_and_transient_peek_retries(spawn):
    identity, process, log = spawn.return_value

    def register(**kwargs):
        write_entry(
            HostEntry(
                identity,
                process.pid,
                "test",
                str(kwargs["workspace"]),
                state="idle",
                conductor=True,
                profile_id=DEFAULT_PROFILE_ID,
            )
        )
        return identity, process, log

    spawn.side_effect = register
    remote.request_host.side_effect = [
        ConnectionRefusedError(),
        {"startup_pending": True},
        {"state": "idle", "session_id": "ready"},
    ]
    entry = await start.ensure_conductor(DEFAULT_PROFILE_ID)
    assert (entry.id, entry.state, entry.session_id) == (identity, "idle", "ready")
    assert list_hosts(include_conductor=True)[0].state == "idle"
    assert remote.request_host.await_count == 3


@pytest.mark.anyio
@pytest.mark.parametrize("failure", ["exit", "timeout", "startup_error"])
async def test_launch_failure_preserves_live_reservation_without_exposing_logs(spawn, failure):
    _, process, log = spawn.return_value
    log.write_text("private diagnostic")
    if failure == "exit":
        process.poll.return_value = 1
    elif failure == "timeout":

        async def hung(*args, **kwargs):
            await asyncio.Event().wait()

        remote.request_host.side_effect = hung
    else:
        remote.request_host.return_value = {"startup_error": "private diagnostic"}
    with pytest.raises(HostError) as exc:
        await start.ensure_conductor(DEFAULT_PROFILE_ID, timeout=0.2)
    assert "private diagnostic" not in str(exc.value)
    assert bool(list_hosts(include_conductor=True)) == (failure != "exit")
    process.terminate.assert_not_called()


@pytest.mark.anyio
async def test_unowned_startup_error_leaves_host_running(spawn):
    first = await start.ensure_conductor(DEFAULT_PROFILE_ID)
    remote.request_host.return_value = {"startup_error": "failure"}
    with pytest.raises(HostError):
        await start.ensure_conductor(DEFAULT_PROFILE_ID)
    assert list_hosts(include_conductor=True)[0].id == first.id
    spawn.assert_called_once()
    spawn.return_value[1].terminate.assert_not_called()
