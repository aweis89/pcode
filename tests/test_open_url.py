"""Tests for `pcode open-url`, custom `$BROWSER` dispatch, and remote sandbox blocking."""

from __future__ import annotations

import json
import socket
import stat
import tempfile
import threading
import time
from contextlib import contextmanager
from pathlib import Path

from conftest import written

from pcode import open_url, profile_secrets, remote_profile, sandbox


@contextmanager
def _short_sock_dir():
    # macOS pytest tmp_path easily exceeds AF_UNIX's 104-byte sun_path limit.
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pcode-ou-") as d:
        yield Path(d)


def _start_mock_server(sock_path: Path, responder):
    """Run a single-request-loop AF_UNIX JSON-line server in a background thread."""
    received: list[dict] = []
    ready = threading.Event()
    stop = threading.Event()

    def serve():
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(str(sock_path))
        srv.listen(4)
        srv.settimeout(0.1)
        ready.set()
        try:
            while not stop.is_set():
                try:
                    conn, _ = srv.accept()
                except TimeoutError:
                    continue
                with conn:
                    raw = conn.recv(8192).split(b"\n", 1)[0]
                    req = json.loads(raw.decode("utf-8"))
                    received.append(req)
                    reply = responder(req)
                    conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))
        finally:
            srv.close()

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    assert ready.wait(timeout=2.0)
    return received, stop, thread


def test_open_url_sends_context_and_succeeds():
    with _short_sock_dir() as tmp_dir:
        sock_path = tmp_dir / "open-url.sock"
        received, stop, thread = _start_mock_server(
            sock_path, lambda req: {"ok": True, "profile": "Work", "space": "Work"}
        )
        try:
            env = {
                "PCODE_OPEN_URL_SOCKET": str(sock_path),
                "PCODE_PROJECT_PATH": "/tmp/work/repo",
                "PCODE_PROFILE_ID": "11111111-1111-1111-1111-111111111111",
                "PCODE_PROFILE_NAME": "Work",
                "PCODE_HOST_ID": "host-abc",
                "PCODE_PANE_ID": "22222222-2222-2222-2222-222222222222",
            }
            code = open_url.main(["https://accounts.google.com/o/oauth2/auth"], env=env)
            assert code == 0
            assert len(received) == 1
            req = received[0]
            assert req["url"] == "https://accounts.google.com/o/oauth2/auth"
            assert req["project_path"] == "/tmp/work/repo"
            assert req["profile_id"] == "11111111-1111-1111-1111-111111111111"
            assert req["profile_name"] == "Work"
            assert req["host_id"] == "host-abc"
            assert req["pane_id"] == "22222222-2222-2222-2222-222222222222"
            assert req["from_shim"] is False
        finally:
            stop.set()
            thread.join(timeout=2.0)


def test_open_url_profile_flag_parses_uuid_or_name():
    with _short_sock_dir() as tmp_dir:
        sock_path = tmp_dir / "open-url.sock"
        received, stop, thread = _start_mock_server(sock_path, lambda req: {"ok": True})
        try:
            # Explicit --profile omits inherited pane_id/host_id/project_path/cwd.
            env = {
                "PCODE_OPEN_URL_SOCKET": str(sock_path),
                "PCODE_PROJECT_PATH": "/tmp/current/project",
                "PCODE_HOST_ID": "host-1",
                "PCODE_PANE_ID": "22222222-2222-2222-2222-222222222222",
            }
            assert open_url.main(["--profile", "Work", "https://example.com"], env=env) == 0
            req = received[-1]
            assert req.get("profile_name") == "Work"
            assert "profile_id" not in req
            assert "host_id" not in req
            assert "pane_id" not in req
            assert "project_path" not in req
            assert "cwd" not in req

            uid = "33333333-3333-3333-3333-333333333333"
            assert open_url.main(["--profile", uid, "https://example.com"], env=env) == 0
            assert received[-1].get("profile_id") == uid
            assert "profile_name" not in received[-1]

            # Explicit --project also omits pane_id/host_id so it routes to that project.
            assert open_url.main(["--project", "/tmp/other", "https://example.com"], env=env) == 0
            proj_req = received[-1]
            assert proj_req.get("project_path") == "/tmp/other"
            assert "host_id" not in proj_req
            assert "pane_id" not in proj_req
        finally:
            stop.set()
            thread.join(timeout=2.0)


def test_from_shim_exits_2_when_disabled_or_unreachable():
    with _short_sock_dir() as tmp_dir:
        sock_path = tmp_dir / "open-url.sock"
        _, stop, thread = _start_mock_server(
            sock_path, lambda req: {"ok": False, "fallback": True, "error": "disabled"}
        )
        try:
            env = {"PCODE_OPEN_URL_SOCKET": str(sock_path)}
            code = open_url.main(["--from-shim", "https://example.com"], env=env)
            assert code == open_url.FALLBACK_EXIT_CODE
            # Direct call (without --from-shim) exits 1 even when server sets fallback=True.
            assert open_url.main(["https://example.com"], env=env) == 1
        finally:
            stop.set()
            thread.join(timeout=2.0)

        missing_env = {"PCODE_OPEN_URL_SOCKET": str(tmp_dir / "missing.sock")}
        code = open_url.main(["--from-shim", "https://example.com"], env=missing_env)
        assert code == open_url.FALLBACK_EXIT_CODE
        # Explicit call reports an error with exit code 1.
        assert open_url.main(["https://example.com"], env=missing_env) == 1


def test_rejects_non_web_schemes(tmp_path):
    env = {"PCODE_OPEN_URL_SOCKET": str(tmp_path / "missing.sock")}
    assert open_url.main(["file:///etc/passwd"], env=env) == 1
    assert open_url.main(["javascript:alert(1)"], env=env) == 1
    code = open_url.main(["--from-shim", "mailto:user@example.com"], env=env)
    assert code == open_url.FALLBACK_EXIT_CODE


def test_from_open_shim_respects_custom_browser_and_routing_toggle(tmp_path):
    marker = tmp_path / "browser-out.txt"
    fake_browser = tmp_path / "my-browser"
    fake_browser.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$*\" > '{marker}'\n", encoding="utf-8")
    fake_browser.chmod(stat.S_IRWXU)

    spaced_dir = tmp_path / "My Browser.app"
    spaced_dir.mkdir()
    spaced_browser = spaced_dir / "Launch Browser"
    spaced_marker = tmp_path / "spaced-out.txt"
    spaced_browser.write_text(
        f"#!/bin/sh\nprintf '%s\\n' \"$*\" > '{spaced_marker}'\n", encoding="utf-8"
    )
    spaced_browser.chmod(stat.S_IRWXU)

    helper = tmp_path / "pcode-browser"
    helper.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
    helper.chmod(stat.S_IRWXU)

    with _short_sock_dir() as sock_dir:
        sock_path = sock_dir / "open-url.sock"
        enabled = [True]

        def responder(req):
            if req.get("check_only"):
                return {"ok": enabled[0], "fallback": not enabled[0]}
            return {"ok": enabled[0], "fallback": not enabled[0]}

        received, stop, thread = _start_mock_server(sock_path, responder)
        try:
            # Custom BROWSER with %s runs when routing is enabled.
            env = {
                "BROWSER": f"{fake_browser} --profile=Work %s",
                "PCODE_BROWSER_HELPER": str(helper),
                "PCODE_OPEN_URL_SOCKET": str(sock_path),
            }
            assert open_url.main(["--from-open-shim", "https://example.com/login"], env=env) == 0
            assert received[-1].get("check_only") is True
            deadline = time.monotonic() + 10
            while not written(marker) and time.monotonic() < deadline:
                time.sleep(0.02)
            assert marker.read_text(encoding="utf-8").strip() == (
                "--profile=Work https://example.com/login"
            )

            # Unquoted executable path with spaces works too.
            spaced_env = {
                "BROWSER": str(spaced_browser),
                "PCODE_BROWSER_HELPER": str(helper),
                "PCODE_OPEN_URL_SOCKET": str(sock_path),
            }
            code = open_url.main(["--from-open-shim", "https://example.com/app"], env=spaced_env)
            assert code == 0
            deadline = time.monotonic() + 10
            while not written(spaced_marker) and time.monotonic() < deadline:
                time.sleep(0.02)
            assert spaced_marker.read_text(encoding="utf-8").strip() == "https://example.com/app"

            # Disabling terminal routing takes effect immediately even with custom BROWSER.
            enabled[0] = False
            code = open_url.main(["--from-open-shim", "https://example.com/off"], env=env)
            assert code == open_url.FALLBACK_EXIT_CODE
        finally:
            stop.set()
            thread.join(timeout=2.0)

    # Loop targets (helper, bare open, bare /usr/bin/open, pcode open-url) are skipped,
    # whereas `/usr/bin/open -a "Google Chrome" %s` is allowed.
    assert open_url._is_loop_target(
        "open", [], helper_path=str(helper), shim_dir=None, path_env="/usr/bin"
    )
    assert open_url._is_loop_target(
        "/usr/bin/open", ["%s"], helper_path=str(helper), shim_dir=None, path_env="/usr/bin"
    )
    assert open_url._is_loop_target(
        "pcode", ["open-url", "%s"], helper_path=str(helper), shim_dir=None, path_env="/usr/bin"
    )
    assert not open_url._is_loop_target(
        "/usr/bin/open",
        ["-a", "Google Chrome", "%s"],
        helper_path=str(helper),
        shim_dir=None,
        path_env="/usr/bin",
    )


def test_relative_xdg_state_home_is_ignored():
    path = open_url.default_socket_path(env={"XDG_STATE_HOME": "relative/dir"})
    assert path == Path.home() / ".local" / "state" / "pcode" / "open-url.sock"


def test_profile_secret_browser_overrides_pcode_default_helper(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path))
    pid = "11111111-1111-1111-1111-111111111111"
    profile_secrets.set_variable(pid, "BROWSER", "/custom/work-chrome", shell=True)

    helper = "/tmp/pcode-browser"
    env = {"BROWSER": helper, "PCODE_BROWSER_HELPER": helper}
    applied = profile_secrets.apply(pid, env)
    assert "BROWSER" in applied
    assert env["BROWSER"] == "/custom/work-chrome"

    # Withdrawing the profile variable restores Pcode's default helper.
    profile_secrets.withdraw(env)
    assert env["BROWSER"] == helper

    # A user-supplied BROWSER (not Pcode's helper) still wins over the profile variable.
    user_env = {"BROWSER": "/explicit/override", "PCODE_BROWSER_HELPER": helper}
    profile_secrets.apply(pid, user_env)
    assert user_env["BROWSER"] == "/explicit/override"


def test_remote_sandbox_blocks_open_url_socket(tmp_path, monkeypatch):
    sock = tmp_path / "open-url.sock"
    monkeypatch.setenv("PCODE_OPEN_URL_SOCKET", str(sock))
    monkeypatch.setattr(remote_profile, "active", lambda: remote_profile.RemoteProfile())
    policy = sandbox.Policy.build([tmp_path], config={})
    assert sock.resolve() in policy.deny_connect
