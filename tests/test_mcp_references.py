"""`op://` references in an MCP server's `env` and `headers`."""

import asyncio
import json
import os
import sys

import pytest

from pcode import op_refs
from pcode.mcp import MCPConnectError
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

        monkeypatch.setattr(server.toolset, "__aenter__", refuse, raising=False)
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
