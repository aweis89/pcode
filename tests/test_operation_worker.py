import asyncio
import os
import sqlite3
import subprocess
from contextlib import closing

import pytest
from conftest import written

from pcode import operation_worker as worker
from pcode.jobs import OUTPUT_TAIL_BYTES

pytestmark = pytest.mark.anyio


@pytest.fixture
def inbox(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setattr(worker.sandbox, "SESSION_ENABLED", False)
    store = worker.Coordination(
        worker.conductor_state_dir(worker.active_profile_id()) / "coordination.sqlite3"
    )
    subprocess.run(["git", "init", "-q", tmp_path], check=True)
    origin = tmp_path / "origin"
    origin.mkdir()
    request = store.submit("one", str(origin), "build", "shared")
    return store, store.claim([request["id"]])[0]


@pytest.mark.parametrize("selection", ["main", "origin"])
async def test_one_scoped_job_not_verification(inbox, tmp_path, monkeypatch, selection):
    store, row = inbox
    monkeypatch.setenv("OPENAI_API_KEY", "test-hidden")
    result = await worker.execute_operation(
        row["batch_id"], 'pwd; test -z "$OPENAI_API_KEY" || exit 9; exit 3', "building", selection
    )
    assert result["output"].strip() == row["workspace" if selection == "main" else "origin"]
    assert result["exit_code"] == 3 and not result["verified"]
    [updated] = store.list_requests()
    assert updated["status"] == "active" and updated["released_at"]
    with closing(sqlite3.connect(tmp_path / "pcode/resources.sqlite3")) as db:
        assert db.execute(
            "SELECT session_id, job_id, resource, purpose FROM resource_jobs"
        ).fetchall() == [(updated["executor_id"], result["job_id"], "shared", "building")]
    with pytest.raises(ValueError, match="already"):
        await worker.execute_operation(row["batch_id"], "exit 0")


async def test_sandbox_policy_and_bounded_output(inbox, monkeypatch):
    _, row = inbox
    monkeypatch.setattr(worker.sandbox, "SESSION_ENABLED", True)
    monkeypatch.setattr(worker.sandbox, "backend", lambda: None)
    with pytest.raises(ValueError, match="no OS sandbox"):
        await worker.execute_operation(row["batch_id"], "exit 1")
    monkeypatch.setattr(worker.sandbox, "backend", lambda: "seatbelt")
    monkeypatch.setattr(
        worker.sandbox, "command_prefix", lambda policy, directory: ["env", "PROBE=OK"]
    )
    result = await worker.execute_operation(
        row["batch_id"], f'printf "%{OUTPUT_TAIL_BYTES}s%s" x "$PROBE"'
    )
    assert result["truncated"] and result["output"].endswith("OK")
    assert len(result["output"]) == OUTPUT_TAIL_BYTES
    assert worker.COMMAND_SANDBOX.get() is None


async def test_no_arbitrary_workspace_or_profile(inbox, tmp_path, monkeypatch):
    store, row = inbox
    with pytest.raises(ValueError, match="main or origin"):
        await worker.execute_operation(row["batch_id"], "true", workspace=str(tmp_path))
    with pytest.raises(ValueError, match="active"):
        await worker.execute_operation("not-claimed", "true")
    monkeypatch.setattr(worker, "_matches_conductor_profile", lambda path, profile: False)
    with pytest.raises(ValueError, match="different profile"):
        await worker.execute_operation(row["batch_id"], "true")
    assert not store.list_requests()[0]["executor_id"]


async def test_trust_and_checkout_rechecked(inbox, tmp_path, shipped_folder_trust):
    _, row = inbox
    with pytest.raises(ValueError, match="not trusted"):
        await worker.execute_operation(row["batch_id"], "true")
    from pcode.trust import set_trust

    set_trust(tmp_path, True)
    subprocess.run(["git", "init", "-q", row["origin"]], check=True)
    with pytest.raises(ValueError, match="claimed project"):
        await worker.execute_operation(row["batch_id"], "true", workspace="origin")


@pytest.mark.parametrize("withdraw", [True, False])
async def test_waits_for_process_death_before_release(inbox, tmp_path, withdraw):
    store, row = inbox
    task = asyncio.create_task(
        worker.execute_operation(row["batch_id"], "echo $$ > pid; exec sleep 60")
    )
    async with asyncio.timeout(10):
        while not written(tmp_path / "pid"):
            if task.done():
                pytest.fail(str(task.result()))
            await asyncio.sleep(0.05)
        pid = int((tmp_path / "pid").read_text())
        if withdraw:
            assert store.cancel(row["id"], "one")["status"] == "cancelling"
            assert (await task)["cancelled"]
        else:
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)
    [updated] = store.list_requests(include_closed=True)
    assert updated["released_at"] and updated["job_id"]
    assert updated["status"] == ("cancelled" if withdraw else "active")


async def test_unverified_shutdown_keeps_live_owner(inbox, monkeypatch):
    store, row = inbox
    stop = worker._stop

    def uncertain(job):
        stop(job)
        raise OSError("unknown shutdown state")

    monkeypatch.setattr(worker, "_stop", uncertain)
    with pytest.raises(OSError, match="unknown shutdown state"):
        await worker.execute_operation(row["batch_id"], "true")
    [updated] = store.list_requests()
    assert updated["executor_id"] and not updated["released_at"]


async def test_multiple_origins_rejected(inbox, tmp_path):
    store, _ = inbox
    rows = [
        store.submit(str(i), str(path), "publish", "site", "pin")
        for i, path in enumerate((tmp_path, tmp_path / "origin"))
    ]
    ids = [row["id"] for row in rows]
    batch = store.claim(ids, "pin", "approved", dict.fromkeys(ids, "included"))
    with pytest.raises(ValueError, match="multiple origins"):
        await worker.execute_operation(batch[0]["batch_id"], "true", workspace="origin")


async def test_prelaunch_failure_can_be_retried(inbox, monkeypatch):
    store, row = inbox

    def failed_launch(*args, **kwargs):
        raise OSError("launch refused")

    with monkeypatch.context() as patch:
        patch.setattr(worker.JobRegistry, "launch", failed_launch)
        with pytest.raises(OSError, match="launch refused"):
            await worker.execute_operation(row["batch_id"], "true")
    assert not store.list_requests()[0]["executor_id"]
    assert (await worker.execute_operation(row["batch_id"], "true"))["exit_code"] == 0


async def test_attach_failure_cleans_up_before_release(inbox, monkeypatch):
    store, row = inbox
    bind = worker.Coordination.bind_executor
    launch = worker.JobRegistry.launch
    jobs = []

    def record(self, *args, **kwargs):
        jobs.append(launch(self, *args, **kwargs))
        return jobs[-1]

    def fail_attach(self, batch_id, executor_id, job_id=""):
        if job_id:
            raise OSError("attach failed")
        return bind(self, batch_id, executor_id)

    monkeypatch.setattr(worker.JobRegistry, "launch", record)
    monkeypatch.setattr(worker.Coordination, "bind_executor", fail_attach)
    with pytest.raises(OSError, match="attach failed"):
        await worker.execute_operation(row["batch_id"], "sleep 60")
    assert store.list_requests()[0]["released_at"]
    with pytest.raises(ProcessLookupError):
        os.killpg(jobs[0].supervisor_pid, 0)
