"""The pre-warmed spare host (`pcode.spare_host`)."""

import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import pytest

from pcode import spare_host
from pcode.host_protocol import list_hosts
from pcode.remote import exit_message, spawn_host


@pytest.fixture
def host_dir(monkeypatch):
    # macOS caps a Unix socket path at 104 bytes, and pytest's tmp_path is longer.
    directory = Path(tempfile.mkdtemp(prefix="pcs-", dir="/tmp"))
    monkeypatch.setenv("PCODE_HOST_DIR", str(directory))
    monkeypatch.delenv(spare_host.ENV_SWITCH)
    yield directory
    for process in list(spare_host._started.values()):
        if process.poll() is None:
            process.terminate()
            process.wait(10)
    spare_host._started.clear()
    shutil.rmtree(directory, ignore_errors=True)


def _wait_for(predicate, what: str, timeout: float = 60) -> None:
    deadline = time.monotonic() + timeout
    while not predicate():
        assert time.monotonic() < deadline, what
        time.sleep(0.05)


def _waiting_spare(host_dir: Path):
    spare_host.start(host_dir)
    (process,) = spare_host._started.values()
    sock, _, log = spare_host._paths(host_dir)
    _wait_for(sock.exists, f"no spare: {log.read_text() if log.exists() else ''}")
    return process, sock


def _parent(pid: int) -> int:
    out = subprocess.run(["ps", "-o", "ppid=", "-p", str(pid)], capture_output=True, text=True)
    return int(out.stdout.strip() or 0)


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def _job(**overrides) -> dict:
    job = {
        "argv": [],
        "env": {},
        "cwd": "/",
        "log": "/dev/null",
        "python": sys.executable,
        "code": spare_host._fingerprint(),
    }
    return {**job, **overrides}


def test_refuses_a_claim_it_cannot_serve_faithfully(tmp_path):
    code = spare_host._fingerprint()
    assert spare_host._refusal(_job(), code) == ""
    assert spare_host._refusal(_job(cwd=str(tmp_path / "gone")), code) == "no such directory"
    assert spare_host._refusal(_job(log=str(tmp_path / "gone" / "x.log")), code) == (
        "cannot write the log"
    )
    assert spare_host._refusal(_job(blocked="SIGINT"), code) == "malformed"
    assert spare_host._refusal(_job(code="older"), code) == "stale"
    assert spare_host._refusal(_job(), "older") == "stale"
    assert spare_host._refusal(_job(python="/other/python"), code) == "another interpreter"
    assert spare_host._refusal(_job(env={"PYTHONPATH": "/x"}), code) == (
        "another interpreter environment"
    )
    assert spare_host._refusal(_job(argv="--id"), code) == "malformed"
    assert spare_host._refusal(["not", "a", "dict"], code) == "malformed"


def test_off_means_no_claim_and_no_spare(host_dir, monkeypatch):
    monkeypatch.setenv(spare_host.ENV_SWITCH, "0")
    spare_host.start(host_dir)
    assert not spare_host._started
    assert spare_host.claim([], {}, host_dir, host_dir / "x.log", host_dir) is None


def test_python_variables_keep_a_claimer_away_from_spares(host_dir, monkeypatch):
    """A running interpreter cannot take on PYTHONPATH and the like."""
    monkeypatch.setenv("PYTHONPATH", "/somewhere")
    spare_host.start(host_dir)
    assert not spare_host._started
    claimed = spare_host.claim([], {"PYTHONPATH": "/x"}, host_dir, host_dir / "x.log", host_dir)
    assert claimed is None


def test_an_adopted_host_is_signalled_only_while_it_runs():
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
    adopted = spare_host.AdoptedProcess(child.pid)
    assert adopted.poll() is None
    adopted.terminate()
    child.wait(10)  # Reaped here, as its real parent would.
    # No spare to report it: gone, with no status anyone can read.
    assert adopted.wait(5) == -1
    assert not adopted.status_known
    assert "status" not in exit_message(adopted, None)
    adopted.kill()  # Gone: nothing is signalled.


def test_an_adopted_host_reports_the_status_its_spare_sends():
    ours, spares = socket.socketpair()
    adopted = spare_host.AdoptedProcess(os.getpid(), ours)
    with pytest.raises(subprocess.TimeoutExpired):
        adopted.wait(0.05)
    spares.sendall(b'{"exit": ')  # Split, as a stream may deliver it.
    assert adopted.poll() is None
    spares.sendall(b"3}\n")
    spares.close()
    assert adopted.wait(5) == 3 and adopted.status_known
    assert "(status 3)" in exit_message(adopted, None)


def test_each_new_session_is_forked_from_the_spare_with_its_own_environment(host_dir, tmp_path):
    spare, sock = _waiting_spare(host_dir)
    workspace = tmp_path / "ws"
    workspace.mkdir()
    hosts = []
    try:
        for _ in range(2):
            identity, process, log = spawn_host(
                model="test", workspace=workspace, no_worktree=True, no_save=True
            )
            hosts.append(process)
            assert process.pid != spare.pid
            assert _parent(process.pid) == spare.pid
            _wait_for(
                lambda: any(e.id == identity and e.socket.exists() for e in list_hosts()),
                f"host never listened: {log.read_text() if log.exists() else ''}",
            )
            (entry,) = [e for e in list_hosts() if e.id == identity]
            # Read from the environment the claim brought, not the spare's own.
            assert entry.log == str(log)
            assert entry.pid == process.pid
            assert Path(entry.workspace) == workspace.resolve()
            # The socket is up before `serving` is logged, so wait for the line too.
            _wait_for(lambda: "serving" in log.read_text(), "host never logged serving")
            # Its own session, so signals for the spare's group never reach it.
            assert os.getsid(process.pid) == process.pid
            # Told apart from the spare in `ps`, still matched as a host.
            command = subprocess.run(
                ["ps", "-o", "command=", "-p", str(process.pid)], capture_output=True, text=True
            ).stdout
            if sys.platform == "darwin":
                assert command.split()[1:] == ["-m", "pcode.host", identity]
        # The spare is still the one waiting, and nobody started another.
        assert spare.poll() is None and sock.exists()
        assert list(spare_host._started) == [spare.pid]
        # A host that exits is reaped, not left a zombie that looks alive, and
        # its claimer hears how it exited.
        hosts[0].kill()
        assert hosts[0].wait(10) == -signal.SIGKILL and hosts[0].status_known
        _wait_for(lambda: not _alive(hosts[0].pid), "stopped host still listed by the kernel")
    finally:
        for process in hosts:
            process.terminate()
            process.wait(10)


def test_a_new_spare_can_start_while_hosts_forked_from_the_old_one_run(host_dir, tmp_path):
    """No forked host may keep the spare's lock or socket once the spare has gone."""
    spare, sock = _waiting_spare(host_dir)
    workspace = tmp_path / "ws"
    workspace.mkdir()
    _, process, _ = spawn_host(model="test", workspace=workspace, no_worktree=True, no_save=True)
    try:
        spare.terminate()
        spare.wait(10)
        spare_host._started.clear()
        assert process.poll() is None
        _, lock, _ = spare_host._paths(host_dir)
        assert not spare_host._locked(lock)
        replacement, _ = _waiting_spare(host_dir)
        assert replacement.pid != spare.pid
    finally:
        process.terminate()
        process.wait(10)


def test_without_forking_the_spare_runs_the_first_claim_itself(tmp_path):
    """The fallback for a spare with a thread running after its imports."""
    import threading

    directory = Path(tempfile.mkdtemp(prefix="pcs-", dir="/tmp"))
    sock = directory / "spare.sock"
    released = []
    answers = []

    def claimer() -> None:
        _wait_for(sock.exists, "never listened")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(str(sock))
            client.sendall(spare_host._line(_job(argv=["--id", "abcd1234"])))
            answers.append(json.loads(client.makefile("rb").readline()))
            client.sendall(spare_host._line({"go": True}))

    thread = threading.Thread(target=claimer)
    thread.start()
    try:
        job = spare_host._wait_for_claim(
            sock, spare_host._fingerprint(), lambda: released.append(True), fork=False
        )
    finally:
        thread.join(10)
        shutil.rmtree(directory, ignore_errors=True)
    assert job["argv"] == ["--id", "abcd1234"]
    assert answers == [{"ok": True, "pid": os.getpid()}]
    assert released


def test_an_abandoned_claim_ends_its_child_rather_than_running_the_session(host_dir):
    spare, sock = _waiting_spare(host_dir)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.connect(str(sock))
        client.sendall(spare_host._line(_job(argv=["--id", "abcd1234"])))
        answer = json.loads(client.makefile("rb").readline())
        assert answer["ok"] is True and answer["pid"] != spare.pid
        # The claimer gives up here, without its go-ahead.
    _wait_for(lambda: not _alive(answer["pid"]), "the abandoned child kept running")
    assert not (host_dir / "abcd1234.json").exists()
    # The spare itself carries on waiting.
    assert spare.poll() is None and sock.exists()


def test_a_refused_claim_leaves_the_spare_waiting(host_dir):
    spare, sock = _waiting_spare(host_dir)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.connect(str(sock))
        client.sendall(spare_host._line(_job(python="/other/python")))
        answer = json.loads(client.makefile("rb").readline())
    assert answer == {"ok": False, "reason": "another interpreter"}
    time.sleep(0.2)
    assert spare.poll() is None and sock.exists()


def test_only_one_spare_waits_at_a_time(host_dir):
    first, _ = _waiting_spare(host_dir)
    # `start` sees the lock; a spare started anyway gives up at once.
    spare_host.start(host_dir)
    assert list(spare_host._started) == [first.pid]
    env = {**os.environ, "PCODE_HOST_DIR": str(host_dir)}
    second = subprocess.run([*spare_host.HOST_COMMAND, spare_host.SPARE_FLAG], env=env, timeout=30)
    assert second.returncode == 0
    assert first.poll() is None
