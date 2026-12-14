import json
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

import pytest

from pcode import app_ui


@pytest.fixture
def state(monkeypatch):
    # tmp_path is too long for a Unix socket path on macOS.
    root = Path(tempfile.mkdtemp(prefix="pui", dir="/tmp"))
    monkeypatch.setenv("XDG_STATE_HOME", str(root))
    (root / "pcode").mkdir()
    yield root
    shutil.rmtree(root, ignore_errors=True)


class FakeApp:
    """Answers the debug-socket protocol: one JSON line each way per request."""

    def __init__(self, path: Path):
        self.requests: list[dict] = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(str(path))
        self.server.listen(4)
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.server.accept()
            except OSError:
                return
            with conn, conn.makefile("rwb") as stream:
                for line in stream:
                    request = json.loads(line)
                    self.requests.append(request)
                    if request["cmd"] == "key":
                        reply = {"ok": False, "error": "key needs full access"}
                    else:
                        reply = {"ok": True, "access": "view"}
                    stream.write(json.dumps(reply).encode() + b"\n")
                    stream.flush()

    def close(self):
        # Linux keeps a listener that a thread is blocked in accept on alive
        # through close(); shutdown wakes that accept first.
        try:
            self.server.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass  # macOS: a listener isn't connected.
        self.server.close()


@pytest.fixture
def app(state):
    fake = FakeApp(app_ui.socket_path())
    yield fake
    fake.close()


def test_off_exits_3_with_a_message_for_the_user(state, capsys):
    assert app_ui.main(["ping"]) == app_ui.OFF_EXIT
    assert json.loads(capsys.readouterr().out)["error"] == app_ui.OFF_MESSAGE


def test_commands_pass_arguments_and_report_refusals(app, capsys):
    assert app_ui.main(["ping"]) == 0
    assert json.loads(capsys.readouterr().out)["access"] == "view"

    assert app_ui.main(["key", '{"keys": "cmd+q"}']) == 1
    assert "full access" in json.loads(capsys.readouterr().out)["error"]
    assert app.requests[-1] == {"cmd": "key", "keys": "cmd+q"}

    app_ui.main(["wait", '{"pattern": "x", "timeout": 1e9}'])
    assert app.requests[-1]["timeout"] == app_ui.MAX_WAIT_SECONDS
    app_ui.main(["wait", '{"pattern": "x", "timeout": true}'])
    assert app.requests[-1]["timeout"] is True  # Not a number: passed on as is.


def test_socket_path_matches_the_app(monkeypatch):
    default = app_ui.DEFAULT_STATE / "pcode" / "app-debug.sock"
    monkeypatch.setenv("XDG_STATE_HOME", "relative/state")
    assert app_ui.socket_path() == default
    monkeypatch.setenv("XDG_STATE_HOME", "~/state")
    assert app_ui.socket_path() == Path.home() / "state" / "pcode" / "app-debug.sock"
    # Pcode Dev.app's own socket is guarded too (PCodeModelAccess.socketPath).
    assert app_ui.socket_paths() == {
        app_ui.socket_path(),
        default,
        app_ui.socket_path().with_name("app-debug-dev.sock"),
        default.with_name("app-debug-dev.sock"),
    }


def test_ghostty_socket_paths_and_sandbox_message(monkeypatch):
    default = app_ui.DEFAULT_STATE / "pcode" / "ghostty-debug.sock"
    monkeypatch.delenv("GHOSTTY_DEBUG_SOCKET", raising=False)
    monkeypatch.setenv("XDG_STATE_HOME", "~/custom-state")
    assert app_ui.ghostty_socket_paths() == {
        Path.home() / "custom-state" / "pcode" / "ghostty-debug.sock",
        default,
    }
    monkeypatch.setenv("GHOSTTY_DEBUG_SOCKET", "relative/ignored.sock")
    assert Path("relative/ignored.sock") not in app_ui.ghostty_socket_paths()
    monkeypatch.setenv("GHOSTTY_DEBUG_SOCKET", "~/tilde-ghostty.sock")
    assert Path.home() / "tilde-ghostty.sock" in app_ui.ghostty_socket_paths()
    monkeypatch.setenv("GHOSTTY_DEBUG_SOCKET", "/tmp/abs-ghostty.sock")
    assert Path("/tmp/abs-ghostty.sock") in app_ui.ghostty_socket_paths()
    assert '"allow_app_ui": true' in app_ui.SANDBOX_MESSAGE
    assert "sandbox.json" in app_ui.SANDBOX_MESSAGE


def test_arguments_must_be_a_json_object(state):
    with pytest.raises(SystemExit) as exit:
        app_ui.main(["snap", "[1]"])
    assert exit.value.code == 2  # argparse's usage error, never OFF_EXIT


def test_pcode_dispatches_app_ui_and_help_is_the_guide():
    result = subprocess.run(
        [sys.executable, "-m", "pcode.cli", "app-ui", "--help"],
        capture_output=True,
        text=True,
        timeout=60,
    )
    assert result.returncode == 0
    assert "Model Access" in result.stdout and "Full Control only" in result.stdout
