"""Slash enable authenticates independently of turns while the prompt stays usable."""

import asyncio
import json
from io import StringIO
from unittest.mock import patch

import pytest
from prompt_toolkit.input import create_pipe_input
from prompt_toolkit.output import DummyOutput
from rich.console import Console
from turns import begin_turn

from pcode.app import PreviewApp
from pcode.mcp import config_path
from pcode.mcp_status import server_statuses
from pcode.queue_holds import HoldKind
from pcode.runtime import Message
from pcode.ui import create_prompt


@pytest.mark.parametrize(
    "outcome",
    [
        "success",
        "burst",
        "failure",
        "cancel",
        "quit",
        "early-cancel",
        "early-cancel-queued",
        pytest.param(
            "slow-cancel",
            marks=pytest.mark.in_process("a hosted /quit detaches instead of waiting for cleanup"),
        ),
    ],
)
def test_enable_login_is_immediate_cancellable_and_gates_prompts(outcome):
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(
            {"mcpServers": {"remote": {"url": "https://example.invalid/mcp", "auth": "oauth"}}}
        )
    )

    async def run():
        started = asyncio.Event()
        finish = asyncio.Event()
        cleaned = asyncio.Event()
        cleanup_started = asyncio.Event()
        cleanup_finish = asyncio.Event()
        calls = []
        output = StringIO()

        class State:
            def __init__(self):
                self.enabled = {}
                self.statuses = server_statuses()

            async def enable(self, name, *, workspace=None):
                assert name == "remote"
                started.set()
                try:
                    await finish.wait()
                    if outcome == "failure":
                        raise RuntimeError("OAuth rejected")
                finally:
                    if outcome == "slow-cancel":
                        cleanup_started.set()
                        await cleanup_finish.wait()
                    cleaned.set()
                self.enabled[name] = object()
                self.statuses.pop(name, None)

            def unsandboxed_stdio_servers(self):  # Asked by a session host as it starts.
                return []

        class Runtime:
            session = None
            recovery_blocked = ""

            def __init__(self):
                self.mcp = State()

            async def stream(self, text):
                assert "remote" in self.mcp.enabled
                calls.append(text)
                yield Message("response")

        runtime = Runtime()
        app = PreviewApp(
            model="test:local",
            runtime=runtime,
            console=Console(file=output, color_system=None, width=140),
        )
        with create_pipe_input() as pipe:
            session = None

            def prompt(*args, **kwargs):
                nonlocal session
                session = create_prompt(*args, input=pipe, output=DummyOutput(), **kwargs)
                return session

            async def wait_for(predicate):
                async with asyncio.timeout(30):
                    while not predicate():
                        await asyncio.sleep(0.01)

            with patch("pcode.app.create_prompt", prompt):
                task = asyncio.create_task(app.run_async())
                try:
                    await wait_for(lambda: session is not None and session.app.is_running)
                    if outcome.startswith("early-cancel"):
                        pipe.send_text(
                            "/mcp enable remote\r"
                            + ("queued question\r" if outcome == "early-cancel-queued" else "")
                            + "\x03/mcp list\r"
                        )
                        await wait_for(lambda: "remote: off" in output.getvalue())
                        assert not started.is_set()
                        assert runtime.mcp.enabled == {}
                        assert calls == []
                        assert not app.activity.busy
                        pipe.send_text("/quit\r")
                        await asyncio.wait_for(task, 30)
                        return
                    pipe.send_text(
                        "/mcp enable remote\r" + ("queued question\r" if outcome == "burst" else "")
                    )
                    await asyncio.wait_for(started.wait(), 5)
                    assert calls == []
                    assert runtime.mcp.enabled == {}
                    await wait_for(lambda: "Enabling MCP" in app.activity.status)
                    assert app.activity.busy
                    # Slash commands remain responsive while a browser login waits.
                    pipe.send_text("/mcp list\r")
                    await wait_for(lambda: "remote: off" in output.getvalue())
                    if outcome == "slow-cancel":
                        pipe.send_text("\x03")
                        await asyncio.wait_for(cleanup_started.wait(), 5)
                        pipe.send_text("\x03/quit\r")
                        await wait_for(lambda: not app.running)
                        assert not task.done()
                        assert not cleaned.is_set()
                        cleanup_finish.set()
                        await asyncio.wait_for(task, 30)
                        assert cleaned.is_set()
                        assert runtime.mcp.enabled == {}
                        assert calls == []
                        return
                    if outcome == "quit":
                        pipe.send_text("/quit\r")
                        await asyncio.wait_for(task, 30)
                        assert cleaned.is_set()
                        assert calls == []
                        assert runtime.mcp.enabled == {}
                        return
                    pipe.send_text(
                        ("" if outcome == "burst" else "queued question\r")
                        + "draft text\x1b[D\x1b[D\x1b[D\x1b[D"
                    )
                    await wait_for(lambda: session.default_buffer.text == "draft text")
                    # A host reports the queue back a moment after the send.
                    await wait_for(lambda: app.activity.queued == 1)
                    assert calls == []
                    if outcome == "cancel":
                        # The draft absorbs the first Ctrl+C; the login keeps waiting.
                        pipe.send_text("\x03")
                        await wait_for(lambda: not session.default_buffer.text)
                        assert app.activity.busy
                        pipe.send_text("\x03")
                    else:
                        finish.set()
                    ran = ["queued question"] if outcome in {"success", "burst"} else []
                    await wait_for(
                        lambda: not app.activity.busy and not app.activity.queued and calls == ran
                    )
                    assert cleaned.is_set()
                    if outcome == "cancel":
                        pipe.send_text("draft text\x1b[D\x1b[D\x1b[D\x1b[D")
                        await wait_for(lambda: session.default_buffer.text == "draft text")
                    assert session.default_buffer.text == "draft text"
                    assert session.default_buffer.cursor_position == 6
                    if outcome in {"success", "burst"}:
                        assert calls == ["queued question"]
                        assert "remote" in runtime.mcp.enabled
                        assert "enabled for this conversation" in output.getvalue()
                    else:
                        assert calls == []
                        assert runtime.mcp.enabled == {}
                        await wait_for(lambda: "remains off" in " ".join(output.getvalue().split()))
                        if outcome == "failure":
                            # Frames wrap at the rendered width, so a deep enough
                            # checkout path splits "in enable" across two lines.
                            report = " ".join(output.getvalue().split())
                            assert "OAuth rejected" in report
                            assert "in enable" in report
                            assert "Traceback" in report
                            assert "model string" not in report
                    pipe.send_text("\x03\x04")
                    await asyncio.wait_for(task, 30)
                finally:
                    if not task.done():
                        task.cancel()
                        await asyncio.gather(task, return_exceptions=True)
        assert "No model request is made" in " ".join(output.getvalue().split())

    asyncio.run(run())


def test_default_servers_enable_at_startup_and_new_without_a_browser():
    from pcode.mcp_oauth import SignInRequired

    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "local": {"command": "echo", "enabled": True},
                    "remote": {
                        "url": "https://example.invalid/mcp",
                        "auth": "oauth",
                        "enabled": True,
                    },
                    "manual": {"command": "echo"},
                }
            }
        )
    )

    async def run():
        calls = []
        output = StringIO()
        saved = {"remote": False}  # The credential file, surviving /new like the real one.

        class State:
            def __init__(self):
                self.enabled = {}
                self.statuses = server_statuses()

            async def enable(self, name, *, interactive=True, workspace=None):
                calls.append((name, interactive))
                if name == "remote" and not interactive and not saved["remote"]:
                    raise SignInRequired("needs browser")
                self.enabled[name] = object()
                self.statuses.pop(name, None)

            async def forget(self, name):
                calls.append(("forget", name))
                self.enabled.pop(name, None)
                saved[name] = False

            def unsandboxed_stdio_servers(self):  # Asked by a session host as it starts.
                return []

        class Runtime:
            session = None
            recovery_blocked = ""

            def __init__(self):
                self.mcp = State()

            def reset(self):
                self.mcp = State()

            async def stream(self, text):
                calls.append(("prompt", sorted(self.mcp.enabled)))
                yield Message("response")

        runtime = Runtime()
        app = PreviewApp(
            model="test:local",
            runtime=runtime,
            console=Console(file=output, color_system=None, width=140),
        )
        with create_pipe_input() as pipe:
            session = None

            def prompt(*args, **kwargs):
                nonlocal session
                session = create_prompt(*args, input=pipe, output=DummyOutput(), **kwargs)
                return session

            async def wait_for(predicate):
                async with asyncio.timeout(30):
                    while not predicate():
                        await asyncio.sleep(0.01)

            with patch("pcode.app.create_prompt", prompt):
                task = asyncio.create_task(app.run_async())
                try:
                    await wait_for(lambda: session is not None and session.app.is_running)
                    # A prompt typed immediately still sees the startup-enabled server.
                    pipe.send_text("first question\r")
                    await wait_for(lambda: ("prompt", ["local"]) in calls)
                    # From a host, the sign-in warning arrives a moment after the calls,
                    # while default-on servers that succeeded stay quiet in the transcript.
                    await wait_for(
                        lambda: (
                            "MCP 'remote' needs a browser sign-in; run /mcp enable remote"
                            in " ".join(output.getvalue().split())
                        )
                    )
                    assert "MCP 'local' enabled (default on)" not in " ".join(
                        output.getvalue().split()
                    )
                    assert calls[:2] == [("local", False), ("remote", False)]
                    pipe.send_text("/mcp list\r")
                    await wait_for(lambda: "manual: off" in output.getvalue())
                    text = " ".join(output.getvalue().split())
                    assert "local: enabled (default on)" in text
                    assert "remote: off (default on)" in text
                    # Interactive enable may browse; /new re-applies the defaults silently.
                    saved["remote"] = True
                    pipe.send_text("/mcp enable remote\r")
                    await wait_for(lambda: ("remote", True) in calls)
                    await wait_for(lambda: not app.activity.busy)
                    assert sorted(runtime.mcp.enabled) == ["local", "remote"]
                    pipe.send_text("/new\r")
                    await wait_for(lambda: calls.count(("remote", False)) == 2)
                    await wait_for(lambda: not app.activity.busy)
                    assert sorted(runtime.mcp.enabled) == ["local", "remote"]
                    pipe.send_text("/mcp logout remote\r")
                    await wait_for(
                        lambda: "signed out and disabled" in " ".join(output.getvalue().split())
                    )
                    await wait_for(lambda: not app.activity.busy)
                    assert ("forget", "remote") in calls
                    assert sorted(runtime.mcp.enabled) == ["local"]
                    pipe.send_text("/quit\r")
                    await asyncio.wait_for(task, 30)
                finally:
                    if not task.done():
                        task.cancel()
                        await asyncio.gather(task, return_exceptions=True)

    asyncio.run(run())


def test_mcp_session_state_and_quiet_ui_controls():
    from pcode.mcp import default_servers
    from pcode.mcp_oauth import SignInRequired

    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "atlassian": {
                        "url": "https://mcp.atlassian.com/v1/mcp",
                        "auth": "oauth",
                        "enabled": True,
                        "description": "Jira & Confluence",
                    },
                    "datadog": {
                        "url": "https://mcp.datadoghq.com/mcp",
                        "auth": "oauth",
                        "enabled": True,
                    },
                    "glean": {"command": "echo", "enabled": True},
                    "local": {"command": "echo"},
                }
            }
        )
    )

    async def run():
        output = StringIO()
        saved_oauth = {"atlassian": True, "datadog": False}

        class State:
            def __init__(self):
                self.enabled = {}
                self.statuses = server_statuses()
                self.descriptions = {}

            async def enable(self, name, *, interactive=True, workspace=None):
                if name == "datadog" and not interactive and not saved_oauth["datadog"]:
                    raise SignInRequired("needs browser")
                if name == "datadog" and interactive:
                    saved_oauth["datadog"] = True
                self.enabled[name] = object()
                self.statuses.pop(name, None)

            def disable(self, name):
                self.enabled.pop(name, None)
                self.statuses[name].clear()

            async def forget(self, name):
                self.enabled.pop(name, None)
                saved_oauth[name] = False

            def unsandboxed_stdio_servers(self):
                return []

        class Runtime:
            session = None
            recovery_blocked = ""

            def __init__(self):
                self.mcp = State()

        runtime = Runtime()
        app = PreviewApp(
            model="test:local",
            runtime=runtime,
            console=Console(file=output, color_system=None, width=140),
        )
        ctrl = app.controller

        # Startup defaults stay silent for succeeding servers, while recording sign-in issues.
        await ctrl.mcp_servers.enable_defaults(["atlassian", "datadog", "glean"])
        transcript = " ".join(output.getvalue().split())
        assert "enabled (default on)" not in transcript
        assert "MCP 'datadog' needs a browser sign-in" in transcript

        mcp_state = ctrl.session_state()["mcp"]
        assert mcp_state["available"] is True
        assert mcp_state["busy"] is False
        by_name = {item["name"]: item for item in mcp_state["servers"]}
        assert by_name["atlassian"]["enabled"] is True
        assert by_name["atlassian"]["default_on"] is True
        assert by_name["atlassian"]["description"] == "Jira & Confluence"
        assert by_name["atlassian"]["oauth"] is True
        assert by_name["glean"]["enabled"] is True
        assert by_name["glean"]["transport"] == "stdio"
        assert by_name["datadog"]["enabled"] is False
        assert by_name["datadog"]["needs_sign_in"] is True
        assert by_name["local"]["enabled"] is False
        assert by_name["local"]["default_on"] is False

        # Terminal toolbar surfaces enabled MCP count quietly.
        assert app._mcp_enabled_count() == 2

        # Quiet UI enable/disable/default/logout update state without adding transcript notes.
        before_len = len(output.getvalue())
        ctrl.mcp_servers.set_enabled("datadog", True)
        assert ctrl.mcp_servers.task is not None
        await ctrl.mcp_servers.task
        assert "datadog" in runtime.mcp.enabled
        by_name = {item["name"]: item for item in ctrl.session_state()["mcp"]["servers"]}
        assert by_name["datadog"]["enabled"] is True
        assert by_name["datadog"]["needs_sign_in"] is False

        ctrl.mcp_servers.set_enabled("glean", False)
        assert "glean" not in runtime.mcp.enabled

        ctrl.mcp_servers.set_default("local", True)
        assert "local" in default_servers()

        ctrl.mcp_servers.logout_ui("atlassian")
        assert ctrl.mcp_servers.task is not None
        await ctrl.mcp_servers.task
        assert "atlassian" not in runtime.mcp.enabled

        ctrl.mcp_servers.enable_all_ui()
        assert ctrl.mcp_servers.task is not None
        await ctrl.mcp_servers.task
        assert sorted(runtime.mcp.enabled) == ["atlassian", "datadog", "glean", "local"]
        assert len(output.getvalue()) == before_len

        # Quiet UI enable failure stores redacted error in mcp state without transcript spam.
        async def fail_enable(name, *, interactive=True, workspace=None):
            raise RuntimeError("boom")

        runtime.mcp.disable("local")
        runtime.mcp.enable = fail_enable
        ctrl.mcp_servers.set_enabled("local", True)
        assert ctrl.mcp_servers.task is not None
        await ctrl.holds.until_free(HoldKind.MCP)
        by_name = {item["name"]: item for item in ctrl.session_state()["mcp"]["servers"]}
        assert by_name["local"]["enabled"] is False
        assert "boom" in by_name["local"]["error"]
        assert len(output.getvalue()) == before_len

        # Unknown / empty names over RPC never leak into _errors.
        ctrl.mcp_servers.set_enabled("", True)
        ctrl.mcp_servers.set_enabled("ghost", True)
        if ctrl.mcp_servers.task is not None:
            await ctrl.holds.until_free(HoldKind.MCP)
        assert not runtime.mcp.statuses["ghost"].error
        assert not runtime.mcp.statuses[""].error

        # Retrying an enabled server marked unavailable re-enables it cleanly.
        runtime.mcp.enable = State.enable.__get__(runtime.mcp, State)
        runtime.mcp.enabled["glean"] = object()
        runtime.mcp.statuses["glean"].error = "connect timeout"
        ctrl.mcp_servers.set_enabled("glean", True)
        assert ctrl.mcp_servers.task is not None
        await ctrl.holds.until_free(HoldKind.MCP)
        assert "glean" in runtime.mcp.enabled
        assert not runtime.mcp.statuses["glean"].error

    asyncio.run(run())


def test_mcp_cancel_only_cancels_mcp_and_preserves_needs_sign_in():
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "defaults": {
                        "url": "https://example.invalid/mcp",
                        "auth": "oauth",
                        "enabled": True,
                    }
                }
            }
        )
    )

    async def run():
        started = asyncio.Event()
        turn_alive = True

        class State:
            def __init__(self):
                self.enabled = {}
                self.statuses = server_statuses()
                self.descriptions = {}

            async def enable(self, name, *, interactive=True, workspace=None):
                started.set()
                await asyncio.sleep(60)

            def unsandboxed_stdio_servers(self):
                return []

        class Runtime:
            session = None
            recovery_blocked = ""

            def __init__(self):
                self.mcp = State()

        app = PreviewApp(
            model="test:local",
            runtime=Runtime(),
            console=Console(file=StringIO(), color_system=None, width=140),
        )
        ctrl = app.controller
        ctrl.runtime.mcp.statuses["defaults"].needs_sign_in = True

        async def fake_turn():
            nonlocal turn_alive
            try:
                await asyncio.sleep(60)
            except asyncio.CancelledError:
                turn_alive = False
                raise

        turn = begin_turn(ctrl, fake_turn())
        try:
            ctrl.mcp_servers.set_enabled("defaults", True)
            await asyncio.wait_for(started.wait(), 5)
            # A server literally named "defaults" is NOT enabling_defaults.
            mcp_state = ctrl.session_state()["mcp"]
            assert mcp_state["busy"] is True
            assert mcp_state["enabling_defaults"] is False

            # cancel stops only MCP, leaving the active model turn untouched
            # and preserving needs_sign_in so the Sign In button returns.
            ctrl.mcp_servers.cancel()
            await ctrl.holds.until_free(HoldKind.MCP)
            assert turn_alive is True
            assert not turn.cancelled()
            by_name = {item["name"]: item for item in ctrl.session_state()["mcp"]["servers"]}
            assert by_name["defaults"]["needs_sign_in"] is True
            assert by_name["defaults"]["enabled"] is False
        finally:
            turn.cancel()
            await asyncio.gather(turn, return_exceptions=True)

    asyncio.run(run())


def test_mcp_host_client_enforces_remote_profile_and_handles_broken_config():
    from pcode import remote_profile
    from pcode.host import SessionHost, _Client
    from pcode.host_protocol import HostEntry

    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("{not json")

    async def run():
        entry = HostEntry(
            id="host-mcp-test",
            workspace="/tmp",
            model="",
            pid=0,
            started="2026-01-01T00:00:00",
        )
        host = SessionHost(entry)
        client = _Client(host, 1)

        # Broken mcp.json surfaces config_error in session_state without crashing.
        mcp_state = host.controller.session_state()["mcp"]
        assert mcp_state["config_error"] != ""
        assert mcp_state["servers"] == []

        # RemoteProfile(mcp=False) blocks MCP enable/default/logout over RPC.
        prev = remote_profile.active()
        remote_profile.activate(remote_profile.RemoteProfile(mcp=False))
        try:
            state = host.controller.session_state()["mcp"]
            assert state["locked"] is True
            assert state["available"] is False
            assert state["can_edit_defaults"] is False
            with pytest.raises(PermissionError):
                client.set_mcp_enabled("local", True)
            with pytest.raises(PermissionError):
                client.enable_all_mcp()
            with pytest.raises(PermissionError):
                client.set_mcp_default("local", True)
            with pytest.raises(PermissionError):
                client.mcp_logout("local")
        finally:
            remote_profile.activate(prev)

    asyncio.run(run())
