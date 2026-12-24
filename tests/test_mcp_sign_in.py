"""A dead OAuth sign-in on an enabled MCP server costs its calls, never the turn."""

import asyncio
import json
import socket
from io import StringIO

import httpx2
import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import ToolReturnPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai.profiles import ModelProfile
from rich.console import Console
from test_mcp_oauth import ISSUER, URL, FakeMCPOAuthProvider, expire_stored_access_token

from pcode.app import PreviewApp
from pcode.live import AgentRuntime
from pcode.mcp import config_path
from pcode.mcp_oauth import Challenge
from pcode.mcp_server import build_server

HEALTHY_URL = "https://healthy.example/mcp"
ROUNDS = 6  # More than the tool retry limit.


def _reply(message, tool):
    """The healthy half of an MCP server with one tool, or `None` for a notification."""
    if "id" not in message:
        return httpx2.Response(202)
    if message["method"] == "initialize":
        result = {
            "protocolVersion": message["params"]["protocolVersion"],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "fake", "version": "1"},
        }
    elif message["method"] == "tools/list":
        result = {"tools": [{"name": tool, "inputSchema": {"type": "object"}}]}
    elif message["method"] != "tools/call":
        error = {"code": -32601, "message": "Method not found"}
        return httpx2.Response(200, json={"jsonrpc": "2.0", "id": message["id"], "error": error})
    else:
        result = {"content": [{"type": "text", "text": f"{tool} worked"}]}
    return httpx2.Response(200, json={"jsonrpc": "2.0", "id": message["id"], "result": result})


class DeadSignInProvider(FakeMCPOAuthProvider):
    """Google's shape: anyone may connect and list tools; only calls need a token.

    The saved refresh token is revoked. With `gate_all`, connecting needs one too.
    """

    gate_all = False
    refused_calls = 0

    async def http(self, request):
        if str(request.url) == URL:
            if request.method != "POST":
                return httpx2.Response(405)
            message = json.loads(request.content)
            gated = self.gate_all or message.get("method") == "tools/call"
            if gated and request.headers.get("Authorization") != f"Bearer {self.access_token}":
                self.refused_calls += 1
                challenge = f'Bearer resource_metadata="{ISSUER}/resource", scope="search.only"'
                return httpx2.Response(401, headers={"WWW-Authenticate": challenge})
            return _reply(message, "search")
        if request.url.path == "/oauth/token" and b"grant_type=refresh_token" in request.content:
            self.grants.append("refresh_token")
            return httpx2.Response(400, json={"error": "invalid_grant"})
        return await super().http(request)


async def _healthy(request):
    if request.method != "POST":
        return httpx2.Response(405)
    return _reply(json.loads(request.content), "lookup")


async def _save_dead_sign_in(*, expired=True):
    from mcp.shared.auth import OAuthClientInformationFull, OAuthToken

    storage = build_server(
        "mail", {"url": URL, "auth": "oauth"}
    ).transport.auth.token_storage_adapter
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    await storage.set_client_info(
        OAuthClientInformationFull(
            client_id="fake-client",
            token_endpoint_auth_method="none",
            redirect_uris=[f"http://127.0.0.1:{port}/callback"],
        )
    )
    await storage.set_tokens(
        OAuthToken(access_token="old", refresh_token="fake-refresh-token", expires_in=60)
    )
    if expired:
        await expire_stored_access_token()


def _configure(monkeypatch, provider, *, direct=False):
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    servers = {
        "mail": {"url": URL, "auth": "oauth", "enabled": True, "direct": direct},
        "docs": {"url": HEALTHY_URL, "enabled": True, "direct": direct},
    }
    path.write_text(json.dumps({"mcpServers": servers}))

    def build(name, raw, **kwargs):
        toolset = build_server(name, raw, **kwargs)
        if name == "mail":
            provider.install_toolset(toolset)
        else:
            toolset.transport.httpx_client_factory = lambda **kw: httpx2.AsyncClient(
                transport=httpx2.MockTransport(_healthy), **kw
            )
        return toolset

    monkeypatch.setattr("pcode.mcp.build_server", build)


def _call(server, tool, direct):
    if direct:
        return DeltaToolCall(name=f"mcp_{server}_{tool}", json_args="{}")
    return DeltaToolCall(name="mcp_call", json_args=json.dumps({"server": server, "tool": tool}))


def _app(direct, returned, *, rounds=ROUNDS):
    """A session whose model calls both servers in parallel, `rounds` times a turn."""
    asked = 0

    async def model(messages, info):
        nonlocal asked
        returned.extend(p for p in messages[-1].parts if p.part_kind != "user-prompt")
        asked += 1
        if asked % (rounds + 1):
            yield {0: _call("mail", "search", direct), 1: _call("docs", "lookup", direct)}
        else:
            yield "done"

    runtime = AgentRuntime(
        Agent(
            FunctionModel(
                stream_function=model, profile=ModelProfile(supported_native_tools=frozenset())
            ),
            retries=1,
        )
    )
    output = StringIO()
    app = PreviewApp(
        model="test:local",
        runtime=runtime,
        console=Console(file=output, color_system=None, width=400),
    )
    runtime.warning_notice = app.transcript.warning
    return app, runtime, output


async def _turn(runtime):
    async for _ in runtime.stream("go"):
        pass


def _mcp(app, name):
    servers = app.controller.session_state()["mcp"]["servers"]
    return next(server for server in servers if server["name"] == name)


@pytest.mark.parametrize("direct", [False, True])
def test_expired_sign_in_costs_only_its_call_until_enable_signs_in_again(monkeypatch, direct):
    async def run():
        provider = DeadSignInProvider()
        _configure(monkeypatch, provider, direct=direct)
        await _save_dead_sign_in()
        returned = []
        app, runtime, output = _app(direct, returned)
        mcp = app.controller.mcp_servers
        await mcp.enable_defaults(["mail", "docs"])
        # Connecting works without a token, so the dead sign-in goes unnoticed here.
        assert sorted(runtime.mcp.enabled) == ["docs", "mail"]

        await _turn(runtime)
        await _turn(runtime)
        assert len(returned) == 2 * 2 * ROUNDS
        assert all(isinstance(part, ToolReturnPart) for part in returned)
        for failed, healthy in zip(returned[::2], returned[1::2], strict=True):
            assert failed.outcome == "failed"
            assert "'mail'" in str(failed.content) and "`/mcp enable mail`" in str(failed.content)
            assert "Do not retry" in str(failed.content)
            assert healthy.outcome == "success" and healthy.content == "lookup worked"
        # The user hears about it once, not per call or turn.
        assert output.getvalue().count("'mail' needs a browser sign-in") == 1
        assert provider.browser_visits == 0
        assert provider.refused_calls == 2  # Once a turn; repeats fail without the network.
        state = _mcp(app, "mail")
        assert (state["enabled"], state["needs_sign_in"], state["error"]) == (True, True, "")
        assert not _mcp(app, "docs")["needs_sign_in"]
        mcp.manage("list")
        assert "mail: enabled (default on), needs sign-in: /mcp enable mail" in output.getvalue()

        # The advised command signs in there and then, asking for what the server's
        # own challenge named, though connecting alone would not have needed it.
        mcp.manage("enable mail")
        await mcp.task
        assert provider.browser_visits == 1
        assert provider.authorization["scope"] == ["search.only"]
        assert provider.grants[-1] == "authorization_code"
        assert not _mcp(app, "mail")["needs_sign_in"]
        assert runtime.mcp.unavailable == {}
        returned.clear()
        await _turn(runtime)
        assert [part.content for part in returned] == ["search worked", "lookup worked"] * ROUNDS
        assert provider.browser_visits == 1

        mcp.manage("enable mail")
        assert mcp.task is None and "'mail' is already enabled" in output.getvalue()

    asyncio.run(run())


def test_sign_in_needed_to_connect_costs_only_its_calls(monkeypatch):
    """The other place it fails: no cached tools, and the server refuses the handshake."""

    async def run():
        provider = DeadSignInProvider()
        _configure(monkeypatch, provider)
        await _save_dead_sign_in()
        returned = []
        app, runtime, output = _app(False, returned)
        await app.controller.mcp_servers.enable_defaults(["mail", "docs"])
        provider.gate_all = True
        server = runtime.mcp.enabled["mail"]
        server.forget_catalog()
        await server._disconnect_unused()  # As when idle.
        await _turn(runtime)
        assert [part.outcome for part in returned] == ["failed", "success"] * ROUNDS
        assert all("`/mcp enable mail`" in str(part.content) for part in returned[::2])
        await _turn(runtime)
        assert output.getvalue().count("'mail' needs a browser sign-in") == 1
        assert _mcp(app, "mail")["needs_sign_in"]

    asyncio.run(run())


def test_a_run_left_by_the_last_conversation_says_nothing_in_the_new_one(monkeypatch):
    app, runtime, output = _app(False, [])
    old = runtime.mcp
    runtime.reset()
    before = output.getvalue()
    old.on_connect_failure("mail", ConnectionError("gone"))
    assert output.getvalue() == before
    assert runtime.mcp.unavailable == {}


def test_other_oauth_failures_cost_only_the_call_and_keep_their_cause(monkeypatch):
    async def run():
        provider = DeadSignInProvider()
        provider.registration_status = 403
        _configure(monkeypatch, provider)
        returned = []
        app, runtime, output = _app(False, returned)
        await app.controller.mcp_servers.enable_defaults(["mail", "docs"])
        await _turn(runtime)
        assert [part.outcome for part in returned] == ["failed", "success"] * ROUNDS
        reason = "OAuth client registration forbidden (HTTP 403)"
        assert all(reason in str(part.content) for part in returned[::2])
        assert output.getvalue().count(reason) == 1
        assert "Connection closed" not in output.getvalue()
        assert "private-response" not in output.getvalue() + str(returned)
        # Signing in is not what fixes this one.
        assert not _mcp(app, "mail")["needs_sign_in"]

    asyncio.run(run())


def test_enable_signs_in_again_when_a_revoked_token_still_looks_valid(monkeypatch):
    """The server ignores the bad token until a call, so enabling must not trust it."""

    async def run():
        provider = DeadSignInProvider()
        _configure(monkeypatch, provider)
        await _save_dead_sign_in(expired=False)
        app, runtime, _ = _app(False, [], rounds=1)
        mcp = app.controller.mcp_servers
        await mcp.enable_defaults(["mail", "docs"])
        await _turn(runtime)
        assert "old" not in repr(runtime.mcp.statuses["mail"].challenge)  # The token itself.
        mcp.manage("enable mail")
        await mcp.task
        assert provider.browser_visits == 1
        assert provider.authorization["scope"] == ["search.only"]

    asyncio.run(run())


@pytest.mark.parametrize("direct", [False, True])
def test_browser_sign_in_denied_during_a_call_costs_only_the_call(monkeypatch, direct):
    async def run():
        provider = DeadSignInProvider()
        _configure(monkeypatch, provider, direct=direct)
        returned = []
        app, runtime, _ = _app(direct, returned)
        for name in ("mail", "docs"):
            await runtime.mcp.enable(name)  # Interactive: a call may open a browser.
        provider.callback_mode = "denied"
        await _turn(runtime)
        assert [part.outcome for part in returned] == ["failed", "success"] * ROUNDS
        assert _mcp(app, "mail")["needs_sign_in"]
        assert provider.browser_visits == 1  # Not reopened for every repeat.

        # Signing in after all (here at the next call) clears it.
        provider.callback_mode = "success"
        returned.clear()
        await _turn(runtime)
        assert [part.outcome for part in returned] == ["success", "success"] * ROUNDS
        assert not _mcp(app, "mail")["needs_sign_in"]
        # So turning it off and on has no old refusal to answer in a browser.
        assert runtime.mcp.statuses["mail"].challenge is None

    asyncio.run(run())


def test_replayed_challenge_outlives_a_retry_and_stays_with_its_server():
    async def run():
        auth = build_server("mail", {"url": URL, "auth": "oauth"}).transport.auth
        challenge = Challenge(URL, 401, 'Bearer scope="search.only"', "Bearer old")
        auth.replay(challenge)
        anonymous = httpx2.Request("POST", URL)
        for _ in range(2):  # FastMCP starts over when a registration has gone stale.
            response = auth._challenged(anonymous, httpx2.Response(200))
            assert response.status_code == 401
            assert response.headers["WWW-Authenticate"] == challenge.header
        signed_in = httpx2.Request("POST", URL, headers={"Authorization": "Bearer new"})
        assert auth._challenged(signed_in, httpx2.Response(200)).status_code == 200
        assert auth._challenged(anonymous, httpx2.Response(200)).status_code == 200

        moved = build_server("mail", {"url": HEALTHY_URL, "auth": "oauth"}).transport.auth
        moved.replay(challenge)
        elsewhere = httpx2.Request("POST", HEALTHY_URL)
        assert moved._challenged(elsewhere, httpx2.Response(200)).status_code == 200

    asyncio.run(run())


def test_failed_sign_in_from_the_popover_leaves_the_server_off(monkeypatch):
    async def run():
        provider = DeadSignInProvider()
        _configure(monkeypatch, provider)
        await _save_dead_sign_in()
        app, runtime, _ = _app(False, [], rounds=1)
        mcp = app.controller.mcp_servers
        await mcp.enable_defaults(["mail"])
        await _turn(runtime)
        assert _mcp(app, "mail")["needs_sign_in"]

        provider.callback_mode = "wait"
        mcp.set_enabled("mail", True)
        await asyncio.wait_for(provider.callback_started.wait(), 5)
        mcp.cancel()
        await asyncio.gather(mcp.task, return_exceptions=True)
        await asyncio.sleep(0)
        state = _mcp(app, "mail")
        assert (state["enabled"], state["needs_sign_in"]) == (False, True)

        provider.callback_mode = "success"
        mcp.set_enabled("mail", True)
        await mcp.task
        state = _mcp(app, "mail")
        assert (state["enabled"], state["needs_sign_in"]) == (True, False)
        assert provider.browser_visits == 2

    asyncio.run(run())
