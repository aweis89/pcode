"""MCP setup failures retain useful causes without model advice or credentials."""

import asyncio
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from pcode.app import PreviewApp
from pcode.mcp_errors import error_message
from pcode.mcp_status import server_statuses
from pcode.sessions import SavedSession


def test_wrapped_mcp_failure_shows_redacted_cause(monkeypatch):
    monkeypatch.setenv("MCP_SECRET", "private-client-secret")
    cause = RuntimeError("OAuth registration rejected: private-client-secret")
    wrapper = RuntimeError("Client failed to connect")
    wrapper.__cause__ = ExceptionGroup("task group", [cause])
    message = error_message(wrapper)
    assert "OAuth registration rejected: [redacted]" in message
    assert "private-client-secret" not in message
    assert "Client failed to connect" in message
    assert "model string" not in message
    assert "provider credentials" not in message


def test_mcp_failure_is_bounded_and_handles_cycles():
    error = RuntimeError("x" * 5000)
    error.__cause__ = error
    message = error_message(error)
    assert len(message) < 2200
    assert "Check the MCP server" in message


def test_empty_mcp_failure_preserves_exception_type():
    assert "TimeoutError" in error_message(TimeoutError())


@pytest.mark.parametrize("storage", ["saved", "no-save", "write-failure"])
@pytest.mark.parametrize("startup", [False, True])
def test_mcp_failure_reports_redacted_frames(tmp_path, monkeypatch, storage, startup):
    monkeypatch.setenv("MCP_SECRET", "private-client-secret")
    saved = (
        SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
        if storage != "no-save"
        else None
    )
    if storage == "write-failure":
        # Existing logs must not be reported as containing a traceback when the
        # new write fails. Exercise record_error's real OSError handling.
        (saved.directory / "errors.log").mkdir()

    async def fail_initialize(*args, **kwargs):
        try:
            raise TimeoutError("Bearer private-client-secret")
        except TimeoutError as cause:
            raise RuntimeError("Failed to initialize server session") from cause

    app = PreviewApp(
        model="test:local",
        runtime=SimpleNamespace(
            session=saved, mcp=SimpleNamespace(enable=fail_initialize, statuses=server_statuses())
        ),
    )
    app.transcript = Mock()

    async def run():
        if startup:
            await app.controller.mcp_servers.enable_defaults(["remote"])
        else:
            try:
                await app.controller.mcp_servers.enable("remote")
            except Exception as error:
                app.controller.mcp_servers.report_error("remote", error)

    try:
        asyncio.run(run())
        notes = "\n".join(call.args[0] for call in app.transcript.note.call_args_list)
        if storage == "saved":
            path = saved.directory / "errors.log"
            assert str(path) in notes
            report = path.read_text()
            assert "mcp:remote" in report
            assert path.stat().st_mode & 0o777 == 0o600
        else:
            report = notes
            assert "MCP diagnostics:" not in notes
            if storage == "no-save":
                assert not (tmp_path / "sessions").exists()
        assert "in fail_initialize" in report
        assert "TimeoutError" in report
        assert "Failed to initialize server session" in report
        assert "private-client-secret" not in report
        assert "[redacted]" in report
        app.transcript.error.assert_called_once()
    finally:
        if saved:
            saved.close()


URL = "https://mcp.example.test/mcp"


def _failing_endpoint(status, challenge=None):
    """The real SDK and FastMCP stack against an endpoint that answers `status`."""
    import httpx2

    def http(request):
        headers = {"WWW-Authenticate": challenge} if challenge else {}
        return httpx2.Response(status, headers=headers, text="denied")

    def install(toolset):
        toolset.transport.httpx_client_factory = lambda **kwargs: httpx2.AsyncClient(
            transport=httpx2.MockTransport(http), **kwargs
        )
        return toolset

    return install


def _connect(toolset):
    async def run():
        await toolset.connect()

    with pytest.raises(Exception) as caught:
        asyncio.run(run())
    return caught.value


OAUTH_CHALLENGE = f'Bearer resource_metadata="{URL}/.well-known/oauth-protected-resource"'


@pytest.mark.parametrize(
    ("entry", "status", "challenge", "hint"),
    [
        # A server that offers OAuth, configured without it.
        ({"url": URL}, 401, OAUTH_CHALLENGE, '"auth": "oauth"'),
        # A wrong API key: the header, not OAuth, is what to fix.
        (
            {"url": URL, "headers": {"Authorization": "Token token=wrong"}},
            401,
            OAUTH_CHALLENGE,
            "credentials in the headers",
        ),
        ({"url": URL}, 401, None, "add an Authorization header"),
        ({"url": URL}, 502, None, "try again later"),
    ],
)
def test_http_failure_names_the_server_status_and_fix(entry, status, challenge, hint):
    from pcode.live import error_message as turn_error
    from pcode.mcp import MCPConnectError, config_path
    from pcode.mcp_server import build_server

    toolset = _failing_endpoint(status, challenge)(build_server("remote", entry))
    error = _connect(toolset)
    assert isinstance(error, MCPConnectError)
    message = turn_error(error)
    assert f"MCP server 'remote' failed to connect: HTTP {status}" in message
    assert hint in message
    if status == 401:
        # Config is captured at enable, so the fix names the file and the reload.
        assert str(config_path()) in message
        assert "`/mcp disable remote` and `/mcp enable remote`" in message
    # Nothing the server sent, and no credential from the config.
    assert "denied" not in message and "wrong" not in message


def test_failure_without_a_response_still_names_the_server():
    import httpx2

    from pcode.live import error_message as turn_error
    from pcode.mcp_server import build_server

    def refuse(request):
        raise httpx2.ConnectError("connection refused", request=request)

    toolset = build_server("remote", {"url": URL})
    toolset.transport.httpx_client_factory = lambda **kwargs: httpx2.AsyncClient(
        transport=httpx2.MockTransport(refuse), **kwargs
    )
    message = turn_error(_connect(toolset))
    assert "MCP server 'remote' failed to connect (" in message
    assert "HTTP" not in message


def test_registration_forbidden_omits_wrapper_and_body_even_without_saved_diagnostics():
    from mcp.client.auth.exceptions import OAuthRegistrationError

    from pcode.live import error_message as turn_error

    error = RuntimeError("private-wrapper")
    error.__cause__ = ExceptionGroup(
        "tasks", [OAuthRegistrationError("Registration failed: 403 Forbidden private-body")]
    )
    message = error_message(error)
    assert message == turn_error(error)
    assert "403" in message and "approve Pcode" in message and "Figma" not in message
    assert "private" not in message
    app = PreviewApp(model="test:local", runtime=SimpleNamespace(session=None, mcp=None))
    app.transcript = Mock()
    app.controller.mcp_servers.report_error("remote", error)
    assert app.transcript.error.call_args.args == (f"MCP 'remote' remains off: {message}",)
    app.transcript.note.assert_not_called()


def test_registration_refusal_says_to_add_a_client_id():
    from mcp.client.auth.exceptions import OAuthRegistrationError

    from pcode.live import error_message as turn_error
    from pcode.mcp import config_path

    # What Google's Drive server answers, wrapped as the SDK wraps it.
    error = RuntimeError("Client failed to connect")
    error.__cause__ = OAuthRegistrationError("Registration failed: 400 <html>private-body</html>")
    message = turn_error(error)
    assert "client_id" in message and "client_secret" in message
    assert str(config_path()) in message
    assert "private-body" not in message


def test_call_that_fails_sign_in_reports_the_sign_in_error_not_a_closed_connection():
    from mcp.client.auth.exceptions import OAuthRegistrationError
    from pydantic_ai.exceptions import ModelRetry

    from pcode.mcp_proxy import CachedTool
    from pcode.mcp_server import McpServer

    registration = OAuthRegistrationError("Registration failed: 400")
    auth = SimpleNamespace(failure=None)
    closed = ModelRetry("Connection closed")
    tool = CachedTool("read_file_content", None, {"type": "object"})

    class Inner:
        client = SimpleNamespace(transport=SimpleNamespace(auth=auth))
        calls = 0

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            pass

        async def get_tool_for_tool_def(self, tool_def, ctx):
            return None

        async def call_tool(self, name, args, ctx, tool):
            self.calls += 1
            if self.calls == 1:
                auth.failure = registration
            raise closed

    server = McpServer("gdrive", Inner())

    async def run():
        with pytest.raises(OAuthRegistrationError) as caught:
            await server.call(tool, {}, None)
        assert caught.value is registration and caught.value.__cause__ is closed
        # Concurrent calls closed by the same failure all see it.
        with pytest.raises(OAuthRegistrationError):
            await server.call(tool, {}, None)
        # A network error during the flow is not a sign-in failure: still a retry.
        auth.failure = TimeoutError("refresh timed out")
        with pytest.raises(ModelRetry):
            await server.call(tool, {}, None)
        auth.failure = None
        with pytest.raises(ModelRetry):
            await server.call(tool, {}, None)

    asyncio.run(run())


def test_stdio_server_stderr_goes_to_its_log_not_the_terminal(tmp_path, capfd):
    import sys

    from pcode.live import error_message as turn_error
    from pcode.mcp import MCPConnectError
    from pcode.mcp_server import build_server, stderr_log_path

    # What `uvx` prints when it cannot download the server, then exits.
    script = tmp_path / "broken.py"
    script.write_text(
        "import sys; print('error: Failed to fetch: 403', file=sys.stderr); sys.exit(2)"
    )
    error = _connect(build_server("local", {"command": sys.executable, "args": [str(script)]}))

    assert isinstance(error, MCPConnectError)
    log = stderr_log_path("local")
    # Stamped by the connect itself, so each attempt is findable in a shared log.
    assert log.read_text().startswith("--- ")
    assert "Failed to fetch: 403" in log.read_text()
    assert "Failed to fetch" not in capfd.readouterr().err
    message = turn_error(error)
    assert f"Its output is in {log}." in message
    # Only the path: what the server printed could carry terminal escapes.
    assert "Failed to fetch" not in message


def test_stdio_log_is_bounded_and_marks_each_connect(tmp_path):
    from pcode.mcp_server import STDERR_LOG_MAX_BYTES, _prepare_log

    log = tmp_path / "mcp" / "local.log"
    assert _prepare_log(log) == log
    assert log.read_text().startswith("--- ")
    log.write_text("x" * (STDERR_LOG_MAX_BYTES + 1))
    _prepare_log(log)
    assert log.with_name("local.log.1").stat().st_size > STDERR_LOG_MAX_BYTES
    assert log.read_text().startswith("--- ")


def test_unwritable_log_discards_stderr_instead_of_failing(tmp_path):
    import os

    from pcode.mcp_server import _prepare_log

    blocker = tmp_path / "mcp"
    blocker.write_text("a file where the directory should be")
    assert _prepare_log(blocker / "local.log") == Path(os.devnull)
