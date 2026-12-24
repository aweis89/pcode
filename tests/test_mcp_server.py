"""An HTTP server's connection lasts the conversation, whatever happens to it meanwhile."""

import asyncio
import json
from types import SimpleNamespace

import httpx2
import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode.mcp_live import ServerTools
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
        self.listed = 0
        self.fail = None  # What the next tool call meets, before or after it runs.
        self.forgotten = set()  # Session IDs.
        self.explains = False  # An MCP error in the 404, as the SDK's own server sends.
        self.refuse = False  # Every new session.

    async def http(self, request):
        if request.method != "POST":
            return httpx2.Response(405)
        message = json.loads(request.content)
        if "id" not in message:
            return httpx2.Response(202)
        method, headers = message["method"], {}
        if method == "initialize":
            if self.refuse:
                return httpx2.Response(503)
            self.sessions += 1
            headers = {"mcp-session-id": f"s{self.sessions}"}
            result = {
                "protocolVersion": message["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake", "version": "1"},
            }
        elif method == "tools/list":
            self.listed += 1
            result = {"tools": [{"name": "send", "inputSchema": {"type": "object"}}]}
        elif method == "tools/call":
            fail, self.fail = self.fail, None
            if request.headers["mcp-session-id"] in self.forgotten:
                error = {"code": -32600, "message": "Session not found"}
                answer = {"jsonrpc": "2.0", "id": None, "error": error}
                return httpx2.Response(404, json=answer) if self.explains else httpx2.Response(404)
            if fail == "refused":
                raise httpx2.ConnectError("refused")
            self.sent += 1
            if fail == "no answer":
                raise httpx2.ReadTimeout("no answer")
            if fail == "gateway":
                return httpx2.Response(504)
            if fail == "protocol error":
                error = {"code": -32602, "message": "Unknown tool: send"}
                answer = {"jsonrpc": "2.0", "id": message["id"], "error": error}
                return httpx2.Response(200, json=answer)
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


@pytest.mark.parametrize("explains", [False, True])
def test_a_forgotten_session_is_opened_again_without_the_model_noticing(explains):
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.call(SEND, {}, CTX)
        endpoint.explains = explains
        endpoint.forgotten = {"s1"}
        assert await server.call(SEND, {}, CTX) == "sent 2"
        assert (endpoint.sessions, endpoint.sent) == (2, 2)
        await server.aclose()

    asyncio.run(run())


@pytest.mark.parametrize("fail", ["refused", "no answer", "gateway"])
def test_a_dropped_call_is_never_repeated_but_the_next_one_works(fail):
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.call(SEND, {}, CTX)
        endpoint.fail = fail
        with pytest.raises(ModelRetry, match="may or may not have taken effect"):
            await server.call(SEND, {}, CTX)
        assert endpoint.sent == (1 if fail == "refused" else 2)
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


def test_parallel_calls_on_a_forgotten_session_are_all_sent_again():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.call(SEND, {}, CTX)
        endpoint.forgotten = {"s1"}
        results = await asyncio.gather(*(server.call(SEND, {}, CTX) for _ in range(3)))
        assert sorted(results) == ["sent 2", "sent 3", "sent 4"]
        assert endpoint.sessions == 2
        await server.aclose()

    asyncio.run(run())


def test_a_session_that_cannot_be_reopened_costs_the_call_not_the_turn():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        view = ServerTools(server)
        await view.call(SEND, {}, CTX)
        endpoint.forgotten, endpoint.refuse = {"s1"}, True
        with pytest.raises(ModelRetry, match="failed to connect"):
            await view.call(SEND, {}, CTX)
        assert "failed to connect" in server.status.error
        # The next turn finds it back.
        endpoint.refuse = False
        assert await ServerTools(server).call(SEND, {}, CTX) == "sent 2"
        assert server.status.error == ""
        await server.aclose()

    asyncio.run(run())


def test_an_error_the_server_answers_with_keeps_the_connection_and_relists():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        view = ServerTools(server)
        await view.catalog(CTX)
        listed = endpoint.listed
        await view.catalog(CTX)
        assert endpoint.listed == listed
        endpoint.fail = "protocol error"
        with pytest.raises(ModelRetry, match="Unknown tool"):
            await view.call(SEND, {}, CTX)
        await view.catalog(CTX)
        assert endpoint.listed > listed
        assert endpoint.sessions == 1
        await server.aclose()

    asyncio.run(run())


def test_a_failed_listing_is_forgotten_once_the_same_connection_answers():
    async def run():
        endpoint = Endpoint()
        server = endpoint.server()
        await server.connect()
        server.failed(ConnectionError("listing failed"))
        assert server.status.error
        await server.catalog(CTX)
        assert server.status.error == ""
        assert endpoint.sessions == 1
        await server.aclose()

    asyncio.run(run())


def test_a_listing_that_outlives_its_server_is_not_saved():
    async def run():
        server = Endpoint().server()
        await server.connect()
        get_tools = server.toolset.get_tools

        async def closed_meanwhile(ctx):
            tools = await get_tools(ctx)
            server.closed = True
            return tools

        server.toolset.get_tools = closed_meanwhile
        await server.catalog(CTX)
        server._catalog = None  # Leaves only what was saved.
        assert server.known_catalog() is None
        await server.aclose()

    asyncio.run(run())
