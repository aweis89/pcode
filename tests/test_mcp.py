"""MCP is inert unless explicitly enabled, and its connections are turn-scoped."""

import asyncio
import json
import os
import sys
from io import StringIO
from pathlib import Path

import pytest
from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelRetry
from pydantic_ai.messages import ToolReturnPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai.profiles import ModelProfile
from rich.console import Console
from turns import begin_turn

from pcode.app import PreviewApp
from pcode.commands import SlashCompleter
from pcode.live import AgentRuntime
from pcode.mcp import (
    MCPState,
    config_path,
    configured_servers,
)
from pcode.mcp_server import build_server


def write_config(servers):
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"mcpServers": servers}))
    return path


def test_config_path_and_missing_file(monkeypatch, tmp_path):
    assert config_path() == tmp_path / "config" / "pcode" / "mcp.json"
    assert configured_servers() == {}
    monkeypatch.setenv("PCODE_MCP_CONFIG", str(tmp_path / "custom.json"))
    with pytest.raises(ValueError, match="not found"):
        configured_servers()
    write_config({"remote": {"url": "https://example.com/mcp"}})
    assert set(configured_servers()) == {"remote"}


@pytest.mark.parametrize(
    "data",
    ["not json", "[]", "{}", '{"mcpServers": []}', '{"mcpServers": {"bad name": {}}}'],
)
def test_invalid_config_is_local_and_safe(data):
    path = write_config({})
    path.write_text(data)
    with pytest.raises(ValueError):
        configured_servers()


def test_only_selected_config_is_expanded_and_validated(monkeypatch):
    monkeypatch.delenv("PCODE_TEST_MISSING_SECRET", raising=False)
    write_config(
        {
            "good": {"command": sys.executable, "args": ["--version"]},
            "missing": {
                "url": "https://example.com/mcp",
                "headers": {"Authorization": "Bearer ${PCODE_TEST_MISSING_SECRET}"},
            },
            "invalid": {"command": ["secret-value"]},
        }
    )
    state = MCPState()
    assert state.enabled == {}
    assert set(configured_servers()) == {"good", "missing", "invalid"}
    asyncio.run(state.enable("good"))
    original = state.enabled["good"]
    asyncio.run(state.enable("good"))
    assert state.enabled["good"] is original
    with pytest.raises(ValueError, match="Missing MCP environment variable"):
        asyncio.run(state.enable("missing"))
    with pytest.raises(ValueError) as error:
        asyncio.run(state.enable("invalid"))
    assert "secret-value" not in str(error.value)
    assert set(state.enabled) == {"good"}
    config_path().write_text("broken")
    state.disable("good")
    assert state.enabled == {}


@pytest.mark.parametrize(
    "raw",
    [
        {},
        {"command": "echo", "url": "https://example.com"},
        {"url": "file:///tmp/secret-value"},
        {"command": "echo", "args": "secret-value"},
        {"url": "https://example.com", "cwd": "secret-value"},
        {"command": "echo", "disabled": True},
        {"command": " "},
    ],
)
def test_invalid_transport_does_not_expose_values(raw):
    with pytest.raises(ValueError) as error:
        build_server("test", raw)
    assert "secret-value" not in str(error.value)


def test_http_headers_and_stdio_environment(monkeypatch):
    monkeypatch.setenv("PCODE_TEST_MCP_TOKEN", "test-secret")
    monkeypatch.delenv("PCODE_UNSET_FOR_TEST", raising=False)
    remote = build_server(
        "remote",
        {
            "url": "https://example.com/mcp",
            "headers": {"Authorization": "Bearer ${PCODE_TEST_MCP_TOKEN}"},
        },
    )
    assert remote.transport.headers["Authorization"] == "Bearer test-secret"
    local = build_server(
        "local",
        {
            "command": sys.executable,
            "env": {
                "TOKEN": "${PCODE_TEST_MCP_TOKEN}",
                "DEFAULT": "${PCODE_UNSET_FOR_TEST:-fallback}",
            },
        },
    )
    transport = local.transport
    assert transport.env["TOKEN"] == "test-secret"
    assert transport.env["DEFAULT"] == "fallback"
    assert transport.keep_alive is False


def make_app(tmp_path):
    async def model(messages, info):
        yield "ok"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    output = StringIO()
    app = PreviewApp(
        model="test",
        runtime=runtime,
        workspace=tmp_path,
        console=Console(file=output, width=160, color_system=None),
    )
    return app, output


def handle_command(app, text):
    """Run a slash command where it runs in the app, and wait for any MCP work it starts."""
    controller = app.controller

    async def run():
        if controller.registry.find(text.split()[0]) is None:
            app.handle(text)
        else:
            await controller.run_command(text)
        if controller.mcp_servers.task is not None:
            await asyncio.gather(controller.mcp_servers.task, return_exceptions=True)

    asyncio.run(run())


def test_commands_completion_reset_and_model_switch(tmp_path):
    write_config({"docs": {"command": sys.executable}, "other": {"url": "https://example.com/mcp"}})
    app, output = make_app(tmp_path)
    handle_command(app, "/mcp")
    assert "docs: off" in output.getvalue()
    assert "other: off" in output.getvalue()
    handle_command(app, "/mcp enable docs")
    assert set(app.runtime.mcp.enabled) == {"docs"}
    completer = SlashCompleter(app.registry)

    def completions(text):
        return [c.text for c in completer.get_completions(Document(text), CompleteEvent())]

    assert completions("/mcp en") == [
        "enable-all",
        "enable docs",
        "enable docs --save",
        "enable other",
        "enable other --save",
    ]
    assert completions("/mcp disable ") == ["disable docs", "disable docs --save"]
    assert completions("/mcp enable d") == ["enable docs", "enable docs --save"]
    # Default on: disabling with --save is offered even while off, and enabling
    # with --save is not once it is on (there is nothing left to save).
    write_config({"docs": {"command": sys.executable, "enabled": True}})
    assert completions("/mcp enable d") == ["enable docs"]
    handle_command(app, "/mcp disable docs")
    assert completions("/mcp disable ") == ["disable docs --save"]
    handle_command(app, "/mcp enable docs")
    write_config({"docs": {"command": sys.executable}, "other": {"url": "https://example.com/mcp"}})
    handle_command(app, "/mcp enable missing")
    assert "Unknown MCP server" in output.getvalue()
    handle_command(app, "/mcp once docs")
    assert "Usage: /mcp" in output.getvalue()
    handle_command(app, "/mcp disable docs")
    assert app.runtime.mcp.enabled == {}
    handle_command(app, "/mcp enable docs")
    app.runtime.replace_agent(Agent("test"))
    assert set(app.runtime.mcp.enabled) == {"docs"}
    handle_command(app, "/new")
    assert app.runtime.mcp.enabled == {}
    assert AgentRuntime(Agent("test")).mcp.enabled == {}


def test_enable_all_enables_every_configured_server(tmp_path):
    write_config({"docs": {"command": sys.executable}, "other": {"command": sys.executable}})
    app, output = make_app(tmp_path)
    handle_command(app, "/mcp enable docs")
    handle_command(app, "/mcp enable-all")
    assert set(app.runtime.mcp.enabled) == {"docs", "other"}
    assert "MCP 'other' enabled." in output.getvalue()
    handle_command(app, "/mcp enable-all")
    assert "already enabled" in output.getvalue()


def test_save_flag_persists_the_default(tmp_path):
    path = write_config({"docs": {"command": sys.executable, "direct": True}})
    data = json.loads(path.read_text())
    data["other"] = "kept"
    path.write_text(json.dumps(data))
    app, output = make_app(tmp_path)
    handle_command(app, "/mcp enable docs --save")
    assert set(app.runtime.mcp.enabled) == {"docs"}
    saved = json.loads(path.read_text())
    assert saved["mcpServers"]["docs"] == {
        "command": sys.executable,
        "direct": True,
        "enabled": True,
    }
    assert saved["other"] == "kept"
    assert "now on in every new conversation" in output.getvalue()
    # Already on: --save still records the default.
    handle_command(app, "/mcp disable docs --save")
    assert not app.runtime.mcp.enabled
    assert "enabled" not in json.loads(path.read_text())["mcpServers"]["docs"]
    # Off and not saved on: disabling with --save is not an error.
    handle_command(app, "/mcp disable docs --save")
    assert "off by default" in output.getvalue()
    handle_command(app, "/mcp enable docs")
    handle_command(app, "/mcp enable docs --save")
    assert json.loads(path.read_text())["mcpServers"]["docs"]["enabled"] is True
    handle_command(app, "/mcp logout docs --save")
    assert "Usage: /mcp" in output.getvalue()


def test_save_writes_through_a_symlink_and_keeps_the_file(tmp_path, monkeypatch):
    target = tmp_path / "dotfiles" / "mcp.json"
    target.parent.mkdir()
    target.write_text(json.dumps({"mcpServers": {"docs": {"command": "x", "description": "café"}}}))
    target.chmod(0o644)
    link = tmp_path / "link.json"
    link.symlink_to(target)
    monkeypatch.setenv("PCODE_MCP_CONFIG", str(link))
    app, output = make_app(tmp_path)
    handle_command(app, "/mcp disable docs --save")
    handle_command(app, "/mcp --save enable docs")
    assert "Usage: /mcp" in output.getvalue()
    assert link.is_symlink()
    assert target.stat().st_mode & 0o777 == 0o644
    assert "café" in target.read_text()
    from pcode.mcp import save_default

    save_default("docs", True)
    assert json.loads(target.read_text())["mcpServers"]["docs"]["enabled"] is True
    assert link.is_symlink()


def test_save_flag_does_not_persist_a_failed_enable(tmp_path):
    path = write_config({"bad": {"command": ["not", "a", "string"]}})
    app, output = make_app(tmp_path)
    handle_command(app, "/mcp enable bad --save")
    assert not app.runtime.mcp.enabled
    assert "enabled" not in json.loads(path.read_text())["mcpServers"]["bad"]
    handle_command(app, "/mcp disable missing --save")
    assert "Could not save the MCP default" in output.getvalue()


def test_changes_go_ahead_beside_a_running_turn(tmp_path):
    write_config({"docs": {"command": sys.executable}})
    app, output = make_app(tmp_path)
    controller = app.controller

    async def run():
        controller.open_queue()
        turn = begin_turn(controller)
        app.activity.busy = True
        app.activity.status = "Running shell…"
        controller.queue.put("earlier", "steering")
        controller.command("/mcp enable docs")
        controller.queue.put("use docs", "steering")
        assert controller.has_steering()
        command = await controller.queue.next_command()
        await controller.run_command(command.text)
        controller.queue.command_finished(command)
        assert controller.mcp_servers.task is not None
        # Steering sent after the enable waits for it, so it arrives with the
        # server's tools; what was sent before is not held up.
        assert controller.has_steering()
        assert controller.take_steering() == ["earlier"]
        assert not controller.has_steering()
        assert controller.take_steering() == []
        # One MCP change at a time.
        await controller.run_command("/mcp disable docs")
        await asyncio.gather(controller.mcp_servers.task, return_exceptions=True)
        assert controller.has_steering()
        assert controller.take_steering() == ["use docs"]
        assert not controller.has_steering()
        # The turn keeps its status line.
        assert app.activity.status == "Running shell…"
        turn.cancel()

    asyncio.run(run())
    assert set(app.runtime.mcp.enabled) == {"docs"}
    assert "Another MCP change is still in progress" in output.getvalue()
    assert "from the running turn's next model request" in output.getvalue()
    assert "Ctrl+C cancels it and the running turn." in output.getvalue()
    handle_command(app, "/mcp list")
    assert "docs: enabled" in output.getvalue()


def test_list_and_disable_survive_broken_config(tmp_path):
    path = write_config({"docs": {"command": sys.executable}})
    app, output = make_app(tmp_path)
    handle_command(app, "/mcp enable docs")
    path.write_text("broken")
    handle_command(app, "/mcp list")
    assert "Cannot read MCP configuration" in output.getvalue()
    assert "docs: enabled" in output.getvalue()
    assert app.controller.mcp_servers.arguments() == ("list", "disable docs")
    handle_command(app, "/mcp disable docs")
    assert app.runtime.mcp.enabled == {}


@pytest.fixture
def stdio_server(tmp_path):
    """Tiny real JSON-RPC server: no network, API keys, or extra server dependencies."""
    log = tmp_path / "connections.jsonl"
    script = tmp_path / "mcp_server.py"
    script.write_text("""import json, os, sys, time
with open(sys.argv[1], "a") as log:
    log.write(json.dumps({"pid": os.getpid()}) + "\\n")
time.sleep(float(os.environ.get("PCODE_TEST_MCP_STARTUP_DELAY", "0")))
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    if method == "initialize":
        capabilities = request["params"]["capabilities"]
        if os.environ.get("PCODE_TEST_MCP_PHASE") == "initialize":
            time.sleep(60)
        result = {"protocolVersion": request["params"]["protocolVersion"],
                  "capabilities": {"tools": {}},
                  "serverInfo": {"name": "test", "version": "1"}}
    elif method == "tools/list":
        schema = {"type": "object", "properties": {"value": {"type": "string"}},
                  "required": ["value"]}
        tools = [{"name": "echo", "description": "Echo a value", "inputSchema": schema}]
        tools += [{"name": "spare%d" % i, "description": "Spare tool %d" % i,
                   "inputSchema": schema}
                  for i in range(int(os.environ.get("PCODE_TEST_MCP_SPARE_TOOLS", "0")))]
        result = {"tools": tools}
    elif method == "tools/call":
        if os.environ.get("PCODE_TEST_MCP_PHASE") == "tool":
            with open(sys.argv[1] + ".called", "w") as marker:
                marker.write("started")
            time.sleep(60)
        value = request["params"]["arguments"]["value"]
        is_error = value == "server-error"
        if value in ("request-confirmation", "unsupported", "server-error"):
            assert "form" in capabilities["elicitation"]
            params = {"message": "Read sample A1?", "mode": "form",
                      "requestedSchema": {"type": "object", "properties": {}}}
            if value == "unsupported":
                params["requestedSchema"]["properties"] = {"text": {"type": "string"}}
            print(json.dumps({"jsonrpc": "2.0", "id": "check", "method": "elicitation/create",
                              "params": params}), flush=True)
            response = json.loads(next(sys.stdin))
            assert response["id"] == "check"
            value = json.dumps(response["result"], sort_keys=True)
            if is_error:
                assert response["result"] == {"action": "cancel"}
                value = "The user declined the confirmation request."
        result = {"content": [{"type": "text", "text": value}], "isError": is_error}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
""")
    write_config(
        {
            # Deferred loading has its own tests below; the lifecycle tests want the
            # server's tools visible without a discovery round trip.
            "local": {
                "command": sys.executable,
                "args": [str(script), str(log)],
                "direct": True,
            },
            "unused": {"command": "/does/not/exist"},
        }
    )
    return log


def local_search_model(stream_function):
    """A model without wire-level tool deferral (`claude:`, `google:`, `antigravity:`)."""
    return FunctionModel(
        stream_function=stream_function,
        profile=ModelProfile(supported_native_tools=frozenset()),
    )


def native_deferral_model(stream_function):
    """A model with wire-level tool deferral (`anthropic:`, `openai:` Responses, Codex)."""

    class DeferringFunctionModel(FunctionModel):
        @property
        def supported_tool_deferral_modes(self):
            return frozenset({"standalone"})

    return DeferringFunctionModel(
        stream_function=stream_function,
        profile=ModelProfile(
            supported_native_tools=frozenset(),
            tool_deferral_mode="standalone",
        ),
    )


def server_pids(log):
    return [json.loads(line)["pid"] for line in log.read_text().splitlines()]


def assert_processes_closed(log):
    for pid in server_pids(log):
        with pytest.raises(ProcessLookupError):
            os.kill(pid, 0)


async def assert_closed_with_session(runtime, log):
    """A stdio server outlives its turns and stops when the session lets it go."""
    os.kill(server_pids(log)[-1], 0)
    await runtime.mcp.aclose()
    assert_processes_closed(log)


@pytest.mark.parametrize(
    ("route", "action"),
    [
        ("direct", "accept"),
        ("proxy", "decline"),
        ("proxy", "cancel"),
        ("native", "decline"),
        ("direct", "unsupported"),
        ("direct", "server-error"),
    ],
)
def test_mcp_elicitation(stdio_server, tmp_path, route, action):
    servers = configured_servers()
    servers["local"]["direct"] = route == "direct"
    if route == "native":
        servers["local"]["env"] = {"PCODE_TEST_MCP_SPARE_TOOLS": "8"}
    write_config(servers)
    prompts = []
    replies = []

    async def confirm(server, message):
        prompts.append((server, message))
        if action == "server-error":
            raise ConnectionError
        return action

    async def model(messages, info):
        if (
            route == "native"
            and "mcp_local_echo" not in info.model_request_parameters.revealed_tool_names
        ):
            yield {
                0: DeltaToolCall(
                    name="search_tools", json_args='{"queries":["echo"]}', tool_call_id="search-1"
                )
            }
            return
        if (
            isinstance(part := messages[-1].parts[0], ToolReturnPart)
            and part.tool_call_id == "echo-1"
        ):
            replies.append(part.content)
            yield "done"
            return
        args = {
            "value": action if action in ("unsupported", "server-error") else "request-confirmation"
        }
        if route == "proxy":
            args = {"server": "local", "tool": "echo", "arguments": args}
        yield {
            0: DeltaToolCall(
                name="mcp_call" if route == "proxy" else "mcp_local_echo",
                json_args=json.dumps(args),
                tool_call_id="echo-1",
            )
        }

    model_factory = native_deferral_model if route == "native" else local_search_model
    runtime = AgentRuntime(Agent(model_factory(model)))
    app = PreviewApp(model="test", runtime=runtime, workspace=tmp_path)
    app.controller.interactive = True
    app.mcp_confirm = confirm

    async def run():
        # Non-interactive startup OAuth must not disable interactive tool prompts.
        await app.controller.mcp_servers.enable_defaults(["local"])
        try:
            async with asyncio.timeout(10):
                async for _ in runtime.stream("hello"):
                    pass
        finally:
            await runtime.mcp.aclose()
        assert prompts == ([] if action == "unsupported" else [("local", "Read sample A1?")])
        (reply,) = replies
        if action == "accept":
            assert reply == {"action": "accept", "content": {}}
            return
        reason = {
            "unsupported": "unsupported request; not shown",
            "server-error": "client disconnected",
            "decline": "explicitly declined",
            "cancel": "prompt dismissed or dropped",
        }
        assert reply["pcode_confirmation"] == [reason[action]]
        assert reply["instruction"] == "Do not retry this action."
        if action == "server-error":
            assert "user declined" in reply["server_result"]["error"]
        else:
            assert reply["server_result"] == {
                "action": "decline" if action == "decline" else "cancel"
            }

    asyncio.run(run())


def test_real_stdio_tools_only_on_enabled_turns(stdio_server):
    requests = []

    async def model(messages, info):
        names = {tool.name for tool in info.function_tools}
        requests.append(names)
        if "mcp_local_echo" in names and not isinstance(messages[-1].parts[0], ToolReturnPart):
            yield {
                0: DeltaToolCall(
                    name="mcp_local_echo", json_args='{"value":"mcp-result"}', tool_call_id="echo-1"
                )
            }
        else:
            yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))

    async def run():
        async def turn():
            return [event async for event in runtime.stream("hello")]

        await turn()
        assert not stdio_server.exists()
        assert requests == [set()]
        await runtime.mcp.enable("local")
        assert not stdio_server.exists()
        await turn()
        assert requests[-2:] == [{"mcp_local_echo"}, {"mcp_local_echo"}]
        assert "mcp-result" in str(runtime.history)
        await turn()
        # One process for the session, not one per turn.
        [pid] = server_pids(stdio_server)
        os.kill(pid, 0)
        runtime.mcp.disable("local")
        await runtime.mcp._stopping[0].stopped()
        assert_processes_closed(stdio_server)
        await turn()
        assert requests[-1] == set()
        assert len(server_pids(stdio_server)) == 1

    asyncio.run(run())


def test_a_held_stdio_server_that_dies_reconnects_next_call(stdio_server):
    import signal

    async def model(messages, info):
        if not isinstance(messages[-1].parts[0], ToolReturnPart):
            yield {0: DeltaToolCall(name="mcp_local_echo", json_args='{"value":"alive"}')}
        else:
            yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))

    async def run():
        await runtime.mcp.enable("local")
        await _collect(runtime.stream("one"))
        [first] = server_pids(stdio_server)
        os.kill(first, signal.SIGKILL)
        async with asyncio.timeout(10):
            while runtime.mcp.enabled["local"].connected:
                await asyncio.sleep(0.01)
        await _collect(runtime.stream("two"))
        assert runtime.mcp.unavailable == {}
        assert str(runtime.history).count("alive") >= 2
        assert len(server_pids(stdio_server)) == 2
        await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())


def test_a_server_connects_once_and_never_again_after_it_is_dropped(stdio_server):
    async def run():
        state = MCPState()
        await state.enable("local")
        stale = state.enabled["local"]
        # Concurrent cold connects share one process.
        assert sorted(await asyncio.gather(stale.connect(), stale.connect())) == [False, True]
        assert len(server_pids(stdio_server)) == 1
        # FastMCP private state it reads: pinned so an upgrade fails here.
        transport, client = stale.transport, stale.toolset.client
        assert transport._connect_task is not None and callable(transport._is_session_dead)
        assert client._session_state.session_task is not None
        assert isinstance(client._context_session_tasks, dict)
        assert asyncio.current_task() not in client._context_session_tasks
        state.disable("local")
        await state.enable("local")
        fresh = state.enabled["local"]
        assert await fresh.connect()
        live = server_pids(stdio_server)[-1]
        # A run still holding the replaced server neither spawns nor stops anything.
        with pytest.raises(ModelRetry, match="no longer enabled"):
            await stale.connect()
        os.kill(live, 0)
        assert len(server_pids(stdio_server)) == 2
        await state.aclose()
        # A run that outlives the session cannot start a server nobody will stop.
        with pytest.raises(ModelRetry, match="no longer enabled"):
            await fresh.connect()
        assert len(server_pids(stdio_server)) == 2
        assert_processes_closed(stdio_server)

    asyncio.run(run())


def test_a_new_conversation_stops_held_stdio_servers(stdio_server):
    async def model(messages, info):
        if not isinstance(messages[-1].parts[0], ToolReturnPart):
            yield {0: DeltaToolCall(name="mcp_local_echo", json_args='{"value":"x"}')}
        else:
            yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))

    async def run():
        old = runtime.mcp
        await old.enable("local")
        await _collect(runtime.stream("hello"))
        runtime.reset()
        assert runtime.mcp is not old
        await old._stopping[0].stopped()
        assert_processes_closed(stdio_server)

    asyncio.run(run())


def test_tools_are_deferred_until_searched(stdio_server):
    """On wire-deferring models, default servers withhold schemas behind native tool search."""
    servers = configured_servers()
    servers["local"]["direct"] = False
    servers["local"]["env"] = {"PCODE_TEST_MCP_SPARE_TOOLS": "8"}
    write_config(servers)
    requests = []

    async def model(messages, info):
        deferred = {t.name for t in info.function_tools if t.defer_loading}
        revealed = set(info.model_request_parameters.revealed_tool_names)
        requests.append((deferred, revealed))
        if "mcp_local_echo" not in revealed:
            yield {
                0: DeltaToolCall(
                    name="search_tools", json_args='{"queries":["echo"]}', tool_call_id="search-1"
                )
            }
        elif len(requests) == 2:
            yield {
                0: DeltaToolCall(
                    name="mcp_local_echo", json_args='{"value":"mcp-result"}', tool_call_id="echo-1"
                )
            }
        else:
            yield "done"

    runtime = AgentRuntime(Agent(native_deferral_model(model)))

    async def run():
        await runtime.mcp.enable("local")
        async for _ in runtime.stream("hello"):
            pass
        # All nine tools start deferred and unrevealed until searched.
        assert len(requests[0][0]) == 9 and "mcp_local_echo" in requests[0][0]
        assert requests[0][1] == set()
        assert "mcp_local_echo" in requests[1][1]
        assert "mcp-result" in str(runtime.history)
        await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())


def test_a_provider_that_rejects_hidden_schemas_keeps_the_session_working(stdio_server):
    """A deferral the provider refuses is a request shape, so every later turn fails too."""
    from pydantic_ai.exceptions import ModelHTTPError

    servers = configured_servers()
    servers["local"]["direct"] = False
    write_config(servers)
    requests = []
    notices = []

    async def model(messages, info):
        by_name = {t.name: t for t in info.function_tools}
        requests.append(by_name)
        if len(requests) == 1:
            raise ModelHTTPError(
                400,
                "test",
                body={
                    "message": "Invalid Value: 'tools.tool_search'. tools.tool_search "
                    "requires at least one deferred tool.",
                    "param": "tools.tool_search",
                },
            )
        if "mcp_local_echo" in by_name and not isinstance(messages[-1].parts[0], ToolReturnPart):
            yield {
                0: DeltaToolCall(
                    name="mcp_local_echo", json_args='{"value":"mcp-result"}', tool_call_id="echo-1"
                )
            }
        else:
            yield "done"

    runtime = AgentRuntime(Agent(native_deferral_model(model)))
    runtime.retry_notice = notices.append
    # Nothing to gain from resending the identical request: the repair must stand alone.
    runtime.retry_attempts = 0

    async def run():
        await runtime.mcp.enable("local")
        async for _ in runtime.stream("hello"):
            pass
        # The rejected request hid the tool behind defer_loading; the retry declares it directly.
        assert requests[0]["mcp_local_echo"].defer_loading is True
        assert requests[1]["mcp_local_echo"].defer_loading is False
        assert "mcp-result" in str(runtime.history)
        assert notices and "local" in notices[0]
        # And the next turn keeps the server, without deferring again.
        async for _ in runtime.stream("again"):
            pass
        assert requests[-1]["mcp_local_echo"].defer_loading is False
        assert len(notices) == 1
        await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())


@pytest.mark.parametrize("mode", ["direct", "native_defer", "proxy"])
def test_worker_inherits_real_stdio_tools_and_discovery(tmp_path, stdio_server, mode):
    from pcode.agent import create_agent

    servers = configured_servers()
    servers["local"]["direct"] = mode == "direct"
    write_config(servers)
    child_calls = 0

    async def model(messages, info):
        nonlocal child_calls
        by_name = {tool.name: tool for tool in info.function_tools}
        names = set(by_name)
        results = [
            part
            for message in messages
            for part in message.parts
            if isinstance(part, ToolReturnPart)
        ]
        if "task_worktree" in names:
            if not results:
                yield {
                    0: DeltaToolCall(
                        name="delegate_task",
                        json_args='{"agent_name":"worker","task":"Use the enabled MCP server"}',
                    )
                }
            else:
                assert "REMOTE_RESULT" in str(results[-1].content)
                yield "Done"
            return
        child_calls += 1
        if mode == "proxy":
            assert "mcp_local_echo" not in names
            assert {"mcp_search", "mcp_call"} <= names
            if child_calls == 1:
                yield {
                    0: DeltaToolCall(
                        name="mcp_search", json_args='{"query":"echo","server":"local"}'
                    )
                }
            elif child_calls == 2:
                yield {
                    0: DeltaToolCall(
                        name="mcp_call",
                        json_args='{"server":"local","tool":"echo","arguments":{"value":"REMOTE_RESULT"}}',
                    )
                }
            else:
                assert "REMOTE_RESULT" in str(results[-1].content)
                yield "REMOTE_RESULT"
            return
        if mode == "native_defer" and child_calls == 1:
            assert by_name["mcp_local_echo"].defer_loading is True
            yield {0: DeltaToolCall(name="search_tools", json_args='{"queries":["echo"]}')}
        elif not results or results[-1].tool_name == "search_tools":
            assert "mcp_local_echo" in names
            yield {0: DeltaToolCall(name="mcp_local_echo", json_args='{"value":"REMOTE_RESULT"}')}
        else:
            assert "REMOTE_RESULT" in str(results[-1].content)
            yield "REMOTE_RESULT"

    agent = create_agent("test", tmp_path)
    runtime = AgentRuntime(agent)
    test_model = (
        native_deferral_model(model) if mode == "native_defer" else local_search_model(model)
    )

    async def run():
        await runtime.mcp.enable("local")
        with agent.override(model=test_model):
            async for _ in runtime.stream("Delegate"):
                pass
        # The worker borrowed the parent session's process.
        assert len(server_pids(stdio_server)) == 1
        await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())
    assert child_calls == (2 if mode == "direct" else 3)


def test_direct_server_tools_skip_search(stdio_server):
    """`direct: true` trades prompt tokens for immediate availability."""

    async def model(messages, info):
        assert {tool.name for tool in info.function_tools} == {"mcp_local_echo"}
        yield "done"

    runtime = AgentRuntime(Agent(local_search_model(model)))

    async def run():
        await runtime.mcp.enable("local")
        async for _ in runtime.stream("hello"):
            pass

    asyncio.run(run())


@pytest.mark.parametrize("cancel", [False, True])
def test_real_stdio_cleanup_on_error_or_cancel(stdio_server, cancel):
    started = asyncio.Event()

    async def model(messages, info):
        assert {t.name for t in info.function_tools} == {"mcp_local_echo"}
        started.set()
        if cancel:
            await asyncio.Event().wait()
        raise RuntimeError("model failed")
        yield  # make this a streaming generator

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    asyncio.run(runtime.mcp.enable("local"))

    async def run():
        async def turn():
            return [event async for event in runtime.stream("hello")]

        if cancel:
            task = asyncio.create_task(turn())
            await asyncio.wait_for(started.wait(), 10)
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        else:
            with pytest.raises(RuntimeError, match="model failed"):
                await turn()
        await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())


def test_real_stdio_cleanup_on_early_stream_close(stdio_server):
    async def model(messages, info):
        yield "first"
        await asyncio.Event().wait()

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    asyncio.run(runtime.mcp.enable("local"))

    async def run():
        stream = runtime.stream("hello")
        await anext(stream)
        await stream.aclose()
        await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())


def test_a_slow_starting_stdio_server_still_connects(stdio_server):
    """FastMCP's five-second handshake deadline includes the server's startup."""
    servers = configured_servers()
    servers["local"]["env"] = {"PCODE_TEST_MCP_STARTUP_DELAY": "5.5"}
    write_config(servers)
    requests = []

    async def model(messages, info):
        requests.append({tool.name for tool in info.function_tools})
        yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    warnings = []
    runtime.warning_notice = warnings.append
    asyncio.run(runtime.mcp.enable("local"))

    async def turn():
        return [event async for event in runtime.stream("hello")]

    asyncio.run(turn())
    assert warnings == []
    assert "mcp_local_echo" in requests[-1]
    assert_processes_closed(stdio_server)


@pytest.mark.parametrize("phase", ["initialize", "tool"])
def test_cancel_during_mcp_work(stdio_server, phase):
    servers = configured_servers()
    servers["local"]["env"] = {"PCODE_TEST_MCP_PHASE": phase}
    write_config(servers)

    async def model(messages, info):
        yield {
            0: DeltaToolCall(
                name="mcp_local_echo", json_args='{"value":"wait"}', tool_call_id="wait-1"
            )
        }

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    asyncio.run(runtime.mcp.enable("local"))

    async def run():
        async def turn():
            return [event async for event in runtime.stream("hello")]

        task = asyncio.create_task(turn())
        marker = stdio_server if phase == "initialize" else Path(str(stdio_server) + ".called")
        try:
            async with asyncio.timeout(10):
                while not marker.exists():
                    await asyncio.sleep(0.01)
        finally:
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        if phase == "initialize":
            assert_processes_closed(stdio_server)  # Never held.
        else:
            await assert_closed_with_session(runtime, stdio_server)

    asyncio.run(run())


def test_a_server_that_cannot_connect_costs_only_its_own_tools(stdio_server):
    """One broken server must not fail the turn and take every other tool with it."""
    servers = configured_servers()
    servers["unused"]["direct"] = True  # Direct servers list tools at turn start.
    write_config(servers)
    requests = []

    async def model(messages, info):
        requests.append({tool.name for tool in info.function_tools})
        yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    warnings = []
    runtime.warning_notice = warnings.append
    asyncio.run(runtime.mcp.enable("local"))
    asyncio.run(runtime.mcp.enable("unused"))

    async def turn():
        return [event async for event in runtime.stream("hello")]

    asyncio.run(turn())
    assert "mcp_local_echo" in requests[-1]
    assert set(runtime.mcp.unavailable) == {"unused"}
    assert len(warnings) == 1 and "MCP server 'unused' failed to connect" in warnings[0]
    assert_processes_closed(stdio_server)

    # Retried every turn; disabling the server clears it.
    asyncio.run(turn())
    assert len(warnings) == 2
    runtime.mcp.disable("unused")
    assert runtime.mcp.unavailable == {}
    asyncio.run(turn())
    assert len(warnings) == 2 and "mcp_local_echo" in requests[-1]
    assert_processes_closed(stdio_server)


@pytest.mark.parametrize("phase", ["list", "close"])
def test_a_connection_that_drops_mid_turn_does_not_fail_the_turn(stdio_server, phase):
    """A server that connects, then fails listing tools or closing, costs only its tools."""
    from pydantic_ai.toolsets import WrapperToolset

    class Dropped(WrapperToolset):
        @property
        def client(self):
            return self.wrapped.client

        async def get_tools(self, ctx):
            if phase == "list":
                raise ConnectionError("connection closed")
            return await super().get_tools(ctx)

        async def __aexit__(self, *args):
            await super().__aexit__(*args)
            if phase == "close":
                raise ConnectionError("could not reach the server to close")

    requests = []

    async def model(messages, info):
        requests.append({tool.name for tool in info.function_tools})
        yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    warnings = []
    runtime.warning_notice = warnings.append
    asyncio.run(runtime.mcp.enable("local"))
    server = runtime.mcp.enabled["local"]
    server.toolset = Dropped(server.toolset)

    events = asyncio.run(_collect(runtime.stream("hello")))
    assert requests, events
    if phase == "list":
        assert "mcp_local_echo" not in requests[-1]
        assert set(runtime.mcp.unavailable) == {"local"}
        assert len(warnings) == 1 and "MCP server 'local' failed to connect" in warnings[0]
    else:
        assert "mcp_local_echo" in requests[-1]
        assert runtime.mcp.unavailable == {} and warnings == []
    assert_processes_closed(stdio_server)


async def _collect(stream):
    return [event async for event in stream]


def test_stdio_server_opt_in_sandbox_wraps_command_and_excludes_from_unsandboxed(
    tmp_path, monkeypatch
):
    from pcode import sandbox

    monkeypatch.setattr(sandbox, "backend", lambda: "seatbelt")
    monkeypatch.setattr(sandbox, "_BASE_ROOTS_CACHE", {})
    monkeypatch.setattr(
        sandbox,
        "command_prefix",
        lambda policy, d=None: ["/usr/bin/sandbox-exec", "-p", "(version 1)"],
    )

    write_config(
        {
            "plain": {"command": sys.executable, "args": ["--version"]},
            "confined": {"command": sys.executable, "args": ["--version"], "sandbox": True},
            "http": {"url": "https://example.com/mcp"},
        }
    )

    # HTTP server rejects sandbox: true.
    with pytest.raises(ValueError, match="Invalid MCP server"):
        build_server("bad_http", {"url": "https://example.com/mcp", "sandbox": True})

    state = MCPState()
    asyncio.run(state.enable("plain", workspace=tmp_path))
    asyncio.run(state.enable("confined", workspace=tmp_path))
    asyncio.run(state.enable("http", workspace=tmp_path))

    plain_transport = state.enabled["plain"].transport
    assert plain_transport.command == sys.executable
    assert plain_transport.args == ["--version"]

    confined_transport = state.enabled["confined"].transport
    assert confined_transport.command == "/usr/bin/sandbox-exec"
    assert confined_transport.args == ["-p", "(version 1)", sys.executable, "--version"]

    assert state.unsandboxed_stdio_servers() == ["plain"]
