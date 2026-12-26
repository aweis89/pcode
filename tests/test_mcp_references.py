"""`op://` references in an MCP server's `env` and `headers`."""

import asyncio
import json
import os
import sys
from types import SimpleNamespace

import httpx2
import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode import op_refs
from pcode.diagnostics import error_report
from pcode.mcp import MCPConnectError
from pcode.mcp_proxy import CachedTool
from pcode.mcp_server import build_server

KEY = "op://Agents/mail/credential"
HEADERS = {"Authorization": "Bearer {{ %s }}" % KEY, "X-Key": KEY, "X-Plain": "plain"}


@pytest.fixture
def op(tmp_path, monkeypatch):
    """A fake `op` that logs what it was asked and answers from `values.json`."""
    folder = tmp_path / "bin"
    folder.mkdir()
    values, log = folder / "values.json", folder / "log"
    script = folder / "op"
    script.write_text(
        f"#!{sys.executable}\n"
        "import json, sys, time\n"
        f"open({str(log)!r}, 'a').write(json.dumps(sys.argv[1:]) + '\\n')\n"
        f"value = json.load(open({str(values)!r})).get(sys.argv[-1])\n"
        "if value == 'hang': time.sleep(60)\n"
        "if value is None: sys.exit('[ERROR] no such item')\n"
        "sys.stdout.write(value)\n"
    )
    script.chmod(0o755)
    monkeypatch.setenv("PATH", f"{folder}{os.pathsep}{os.environ['PATH']}")

    class Op:
        def set(self, **changes):
            values.write_text(json.dumps({KEY: "s3cret-one"} | changes.get("values", {})))

        @property
        def calls(self):
            return [json.loads(x) for x in log.read_text().splitlines()] if log.exists() else []

    fake = Op()
    fake.set()
    return fake


def http_server():
    return build_server("mail", {"url": "https://tools.example/mcp", "headers": HEADERS})


def test_nothing_is_read_until_the_server_connects(op):
    async def run():
        server = http_server()
        assert op.calls == []
        await server._fill_references()
        return server

    server = asyncio.run(run())
    assert op.calls == [["read", "--no-newline", KEY]]  # Once, though used twice.
    assert server.transport.headers == {
        "Authorization": "Bearer s3cret-one",
        "X-Key": "s3cret-one",
        "X-Plain": "plain",
    }
    assert "s3cret" not in repr(server.config)


def test_a_failed_connection_reads_the_value_again(op, monkeypatch):
    async def run():
        server = http_server()

        async def refuse():
            raise ConnectionError("refused")

        monkeypatch.setattr(type(server.toolset), "__aenter__", lambda self: refuse())
        for value in ("s3cret-one", "s3cret-two"):
            op.set(values={KEY: value})
            with pytest.raises(MCPConnectError) as error:
                await server.connect()
            assert value not in str(error.value)
            assert server.transport.headers["X-Key"] == value

    asyncio.run(run())
    assert len(op.calls) == 2


@pytest.mark.parametrize(
    ("value", "says"),
    [(None, "no such item"), ("", "empty"), ("hang", "did not answer"), ("a\nb", "line break")],
)
def test_a_value_that_cannot_be_used_costs_only_the_server(op, monkeypatch, value, says):
    monkeypatch.setattr(op_refs, "READ_TIMEOUT", 0.8 if value == "hang" else 30.0)
    op.set(values={KEY: value})
    with pytest.raises(MCPConnectError, match=says) as error:
        asyncio.run(http_server().connect())
    assert "a\nb" not in str(error.value)


def test_outer_spaces_are_dropped_from_a_header(op):
    op.set(values={KEY: " s3cret-one \n"})
    server = http_server()
    asyncio.run(server._fill_references())
    assert server.transport.headers["Authorization"] == "Bearer s3cret-one"
    assert server.transport.headers["X-Key"] == "s3cret-one"


def test_a_library_error_that_quotes_a_value_is_redacted_in_reports(op):
    asyncio.run(http_server()._fill_references())
    error = MCPConnectError("mail", "failed")
    error.__cause__ = ValueError("Illegal header value b's3cret-one'")
    report = error_report(error)
    assert "Illegal header value" in report and "s3cret-one" not in report


def test_a_key_refused_by_a_call_is_read_again(op):
    accepted = "s3cret-one"

    async def answer(request):
        if request.method != "POST":
            return httpx2.Response(405)
        message = json.loads(request.content)
        if "id" not in message:
            return httpx2.Response(202)
        if message["method"] == "initialize":  # Lets anyone in, as some servers do.
            result = {
                "protocolVersion": message["params"]["protocolVersion"],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake", "version": "1"},
            }
        elif message["method"] == "tools/call":
            if request.headers["x-key"] != accepted:
                return httpx2.Response(401)
            result = {"content": [{"type": "text", "text": "sent"}]}
        elif message["method"] == "tools/list":
            result = {"tools": [{"name": "send", "inputSchema": {"type": "object"}}]}
        else:
            error = {"code": -32601, "message": "Method not found"}
            return httpx2.Response(
                200, json={"jsonrpc": "2.0", "id": message["id"], "error": error}
            )
        return httpx2.Response(200, json={"jsonrpc": "2.0", "id": message["id"], "result": result})

    async def run():
        nonlocal accepted
        server = http_server()
        server.transport.httpx_client_factory = lambda **kw: httpx2.AsyncClient(
            transport=httpx2.MockTransport(answer), **kw
        )
        send = CachedTool("send", None, {"type": "object"})
        ctx = SimpleNamespace(max_retries=1)
        assert await server.call(send, {}, ctx) == "sent"
        accepted = "s3cret-two"
        op.set(values={KEY: accepted})
        with pytest.raises(ModelRetry, match="refused its credentials"):
            await server.call(send, {}, ctx)
        assert await server.call(send, {}, ctx) == "sent"
        await server.aclose()

    asyncio.run(run())
    assert len(op.calls) == 2


def test_calls_waiting_on_a_failed_read_share_the_failure(op):
    op.set(values={KEY: None})

    async def run():
        server = http_server()
        return await asyncio.gather(*(server.connect() for _ in range(4)), return_exceptions=True)

    errors = asyncio.run(run())
    assert all(isinstance(error, MCPConnectError) for error in errors)
    assert len(op.calls) == 1


def test_disabling_the_server_stops_the_read_and_the_launch(op, tmp_path):
    op.set(values={KEY: "hang"})
    seen = tmp_path / "seen"

    async def run():
        server = build_server(
            "local",
            {
                "command": sys.executable,
                "args": ["-c", f"open({str(seen)!r}, 'w')"],
                "env": {"API_KEY": KEY},
            },
        )
        connecting = asyncio.create_task(server.connect())
        async with asyncio.timeout(20):
            while not op.calls:
                await asyncio.sleep(0.01)
            await server.aclose()
            with pytest.raises(ModelRetry, match="no longer enabled"):
                await connecting

    asyncio.run(run())
    assert not seen.exists()


def test_a_missing_cli_says_so(monkeypatch, tmp_path):
    monkeypatch.setenv("PATH", str(tmp_path))
    with pytest.raises(MCPConnectError, match="not installed"):
        asyncio.run(http_server().connect())


def test_a_stdio_server_gets_the_value_in_its_environment(op, tmp_path):
    seen = tmp_path / "seen"
    code = f"import os; open({str(seen)!r}, 'w').write(os.environ['API_KEY'])"

    async def run():
        server = build_server(
            "local", {"command": sys.executable, "args": ["-c", code], "env": {"API_KEY": KEY}}
        )
        with pytest.raises(MCPConnectError):  # It exits instead of answering.
            await server.connect()

    asyncio.run(run())
    assert seen.read_text() == "s3cret-one"


def test_a_client_secret_cannot_be_a_reference():
    with pytest.raises(ValueError, match="env and headers only"):
        build_server(
            "mail",
            {
                "url": "https://tools.example/mcp",
                "auth": "oauth",
                "client_id": "x",
                "client_secret": KEY,
            },
        )


def test_references_may_hold_spaces_and_queries():
    text = "op://app/db/one-time password?attribute=otp"
    assert op_refs.references(text) == [text]
    assert op_refs.references("Bearer {{%s}}" % text) == [text]
    assert op_refs.references("see op://app/db/x") == []
