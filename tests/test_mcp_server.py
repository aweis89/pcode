"""An HTTP server's connection lasts the conversation, whatever happens to it meanwhile."""

import asyncio
import json
from types import SimpleNamespace

import httpx2
import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode.mcp_proxy import CachedTool
from pcode.mcp_server import build_server

URL = "https://tools.example/mcp"
SEND = CachedTool("send", None, {"type": "object"})
CTX = SimpleNamespace(max_retries=1)


class Endpoint:
    """An MCP endpoint that counts what it ran, and can lose a session or a request."""

    def __init__(self):
        self.sessions = 0
        self.sent = 0
        self.fail = None  # What the next tool call meets, before or after it runs.

    async def http(self, request):
        if request.method != "POST":
            return httpx2.Response(405)
        message = json.loads(request.content)
        if "id" not in message:
            return httpx2.Response(202)
        method, headers = message["method"], {}
        if method == "initialize":
            self.sessions += 1
            headers = {"mcp-session-id": f"s{self.sessions}"}
            result = {
                "protocolVersion": message["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake", "version": "1"},
            }
        elif method == "tools/list":
            result = {"tools": [{"name": "send", "inputSchema": {"type": "object"}}]}
        elif method == "tools/call":
            fail, self.fail = self.fail, None
            if fail == "forgotten":
                return httpx2.Response(404)
            if fail == "refused":
                raise httpx2.ConnectError("refused")
            self.sent += 1
            if fail == "no answer":
                raise httpx2.ReadTimeout("no answer")
            if fail == "tool error":
                result = {"content": [{"type": "text", "text": "Session terminated"}]}
                result["isError"] = True
            else:
                result = {"content": [{"type": "text", "text": f"sent {self.sent}"}]}
        else:
            error = {"code": -32601, "message": "Method not found"}
            return httpx2.Response(
                200, json={"jsonrpc": "2.0", "id": message["id"], "error": error}
            )
        answer = {"jsonrpc": "2.0", "id": message["id"], "result": result}
        return httpx2.Response(200, json=answer, headers=headers)

    def server(self):
        server = build_server("mail", {"url": URL})
        server.transport.httpx_client_factory = lambda **kw: httpx2.AsyncClient(
            transport=httpx2.MockTransport(self.http), **kw
        )
        return server


def test_a_connection_is_kept_between_calls_and_dropped_when_idle(monkeypatch):
    monkeypatch.setattr("pcode.mcp_server.HTTP_IDLE_SECONDS", 0.05)

    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        assert await server.call(SEND, {}, CTX) == "sent 1"
        assert await server.call(SEND, {}, CTX) == "sent 2"
        assert endpoint.sessions == 1
        async with asyncio.timeout(5):
            while server.connected:
                await asyncio.sleep(0.01)
        # What it offers is still known, without connecting.
        assert (await server.catalog(CTX, refresh=True)).tools
        assert endpoint.sessions == 2
        assert await server.call(SEND, {}, CTX) == "sent 3"
        await server.aclose()
        assert not server.connected

    asyncio.run(run())


def test_a_forgotten_session_is_opened_again_without_the_model_noticing():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.call(SEND, {}, CTX)
        endpoint.fail = "forgotten"
        assert await server.call(SEND, {}, CTX) == "sent 2"
        assert (endpoint.sessions, endpoint.sent) == (2, 2)
        await server.aclose()

    asyncio.run(run())


@pytest.mark.parametrize("fail", ["refused", "no answer"])
def test_a_dropped_call_is_never_repeated_but_the_next_one_works(fail):
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.call(SEND, {}, CTX)
        endpoint.fail = fail
        with pytest.raises(ModelRetry, match="may or may not have taken effect"):
            await server.call(SEND, {}, CTX)
        assert endpoint.sent == (2 if fail == "no answer" else 1)
        assert (await server.call(SEND, {}, CTX)) == f"sent {endpoint.sent}"
        assert endpoint.sessions == 2
        await server.aclose()

    asyncio.run(run())


def test_an_error_the_tool_reports_is_its_own_and_keeps_the_connection():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.call(SEND, {}, CTX)
        endpoint.fail = "tool error"  # Worded like a lost session, but it ran.
        with pytest.raises(ModelRetry, match="Session terminated"):
            await server.call(SEND, {}, CTX)
        assert (endpoint.sent, endpoint.sessions) == (2, 1)
        await server.call(SEND, {}, CTX)
        assert endpoint.sessions == 1
        await server.aclose()

    asyncio.run(run())


def test_a_lost_connection_is_not_replaced_under_a_call_still_using_it():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.connect()
        async with server._connection():
            server._suspect = True
            assert not await server.connect()
        assert await server.connect()
        await server.aclose()

    asyncio.run(run())
