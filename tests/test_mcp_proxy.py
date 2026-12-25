"""Fixed-schema MCP proxy (`mcp_search` + `mcp_call`) and cached lazy connections."""

import asyncio
import json
import os
import sys
import time

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import ToolReturnPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai.profiles import ModelProfile

from pcode.agent import create_agent
from pcode.live import AgentRuntime
from pcode.mcp import ServerConfig, config_path
from pcode.mcp_proxy import (
    CachedTool,
    ServerCatalog,
    catalog_dir,
    delete_disk_catalog,
    load_disk_catalog,
    save_disk_catalog,
    search_catalogs,
    validate_arguments,
)
from pcode.tool_display import label, target


def _write_config(servers):
    path = config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"mcpServers": servers}))
    return path


def _non_deferring_model(stream_function):
    return FunctionModel(
        stream_function=stream_function,
        profile=ModelProfile(supported_native_tools=frozenset()),
    )


def _deferring_model(stream_function):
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


def _make_stdio_script(tmp_path, *, name="mcp_server.py"):
    log = tmp_path / f"{name}.connections.jsonl"
    state_file = tmp_path / f"{name}.tools.json"
    script = tmp_path / name
    script.write_text(
        """import json, os, sys
with open(sys.argv[1], "a") as log:
    log.write(json.dumps({"pid": os.getpid()}) + "\\n")
state_path = sys.argv[2]
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    if method == "initialize":
        result = {
            "protocolVersion": request["params"]["protocolVersion"],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "test", "version": "1"},
            "instructions": os.environ.get("PCODE_TEST_MCP_INSTRUCTIONS", ""),
        }
    elif method == "tools/list":
        if os.path.exists(state_path):
            tools = json.loads(open(state_path).read())
        else:
            schema = {
                "type": "object",
                "properties": {
                    "value": {"type": "string"},
                    "count": {"type": "integer"},
                },
                "required": ["value"],
            }
            issue_schema = {"type": "object", "properties": {"team": {"type": "string"}}}
            tools = [
                {"name": "echo", "description": "Echo a string value", "inputSchema": schema},
                {
                    "name": "listIssues",
                    "description": "List tracker issues",
                    "inputSchema": issue_schema,
                },
            ]
        result = {"tools": tools}
    elif method == "tools/call":
        name = request["params"]["name"]
        args = request["params"].get("arguments") or {}
        if name == "echo":
            text = f"echo:{args['value']}"
        elif name == "listIssues":
            text = f"issues:{args.get('team', 'all')}"
        else:
            text = f"{name}:{json.dumps(args, sort_keys=True)}"
        result = {"content": [{"type": "text", "text": text}]}
    else:
        result = {}
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
"""
    )
    return script, log, state_file


def _connection_count(log) -> int:
    if not log.exists():
        return 0
    return len(log.read_text().splitlines())


async def _assert_processes_closed(log, *states):
    """Stdio servers run until their session lets go of them."""
    for state in states:
        await state.aclose()
    if not log.exists():
        return
    for line in log.read_text().splitlines():
        pid = json.loads(line)["pid"]
        with pytest.raises(ProcessLookupError):
            os.kill(pid, 0)


def _tool_signature(info) -> list[tuple[str, str, str]]:
    return sorted(
        (t.name, t.description or "", json.dumps(t.parameters_json_schema, sort_keys=True))
        for t in info.function_tools
    )


def test_proxy_keeps_tool_declarations_byte_identical_across_enable_search_call_disable(tmp_path):
    """Non-deferring providers keep `[tools]` byte-identical across the whole MCP lifecycle."""
    script, log, state_file = _make_stdio_script(tmp_path)
    _write_config(
        {
            "docs": {
                "command": sys.executable,
                "args": [str(script), str(log), str(state_file)],
                "env": {"PCODE_TEST_MCP_INSTRUCTIONS": "Always prefer exact team names."},
            }
        }
    )

    signatures: list[list[tuple[str, str, str]]] = []
    step = {"turn": 0, "req": 0}
    search_results = []
    call_results = []

    async def model(messages, info):
        signatures.append(_tool_signature(info))
        names = {t.name for t in info.function_tools}
        assert {"mcp_search", "mcp_call"} <= names
        assert not any(n.startswith("mcp_docs_") for n in names)
        step["req"] += 1

        if step["turn"] == 2 and step["req"] == 1:
            yield {
                0: DeltaToolCall(
                    name="mcp_search",
                    json_args='{"query":"issues","server":"docs"}',
                    tool_call_id="s1",
                )
            }
            return
        if step["turn"] == 2 and step["req"] == 2:
            ret = [
                p.content
                for m in messages
                for p in m.parts
                if isinstance(p, ToolReturnPart) and p.tool_call_id == "s1"
            ]
            search_results.extend(ret)
            yield {
                0: DeltaToolCall(
                    name="mcp_call",
                    json_args='{"server":"docs","tool":"listIssues","arguments":{"team":"eng"}}',
                    tool_call_id="c1",
                )
            }
            return
        if step["turn"] == 2 and step["req"] == 3:
            ret = [
                p.content
                for m in messages
                for p in m.parts
                if isinstance(p, ToolReturnPart) and p.tool_call_id == "c1"
            ]
            call_results.extend(ret)
        yield "ok"

    agent = create_agent("test", tmp_path)
    runtime = AgentRuntime(agent)

    async def run():
        with agent.override(model=_non_deferring_model(model)):
            # Turn 1: nothing enabled yet, still has mcp_search + mcp_call, 0 spawns.
            step["turn"], step["req"] = 1, 0
            async for _ in runtime.stream("turn 1"):
                pass
            assert _connection_count(log) == 0

            # Enable mid-session; Turn 2 searches & calls: connects ONCE for both.
            await runtime.mcp.enable("docs")
            step["turn"], step["req"] = 2, 0
            async for _ in runtime.stream("turn 2"):
                pass
            assert _connection_count(log) == 1
            await _assert_processes_closed(log, runtime.mcp)

            # Disable mid-session; Turn 3 keeps identical [tools], 0 spawns.
            runtime.mcp.disable("docs")
            step["turn"], step["req"] = 3, 0
            async for _ in runtime.stream("turn 3"):
                pass
            assert _connection_count(log) == 1

    asyncio.run(run())
    # Every request across all 3 turns had byte-identical tool declarations.
    assert len(signatures) == 5
    assert all(sig == signatures[0] for sig in signatures)
    assert search_results and search_results[0]["tools"][0]["tool"] == "listIssues"
    assert search_results[0]["server_instructions"]["docs"] == "Always prefer exact team names."
    assert call_results == ["issues:eng"]


def test_no_proxy_tools_when_unconfigured_or_on_wire_deferring_models(tmp_path):
    script, log, state_file = _make_stdio_script(tmp_path)
    seen = []

    async def model(messages, info):
        seen.append({t.name for t in info.function_tools})
        yield "ok"

    # 1. No mcp.json at all -> no mcp_search / mcp_call.
    agent = create_agent("test", tmp_path)
    runtime = AgentRuntime(agent)

    async def run_empty():
        with agent.override(model=_non_deferring_model(model)):
            async for _ in runtime.stream("hi"):
                pass

    asyncio.run(run_empty())
    assert "mcp_search" not in seen[-1] and "mcp_call" not in seen[-1]

    # 2. Wire-deferring models (`anthropic:`, `openai:` Responses, Codex) use native deferral.
    _write_config(
        {"docs": {"command": sys.executable, "args": [str(script), str(log), str(state_file)]}}
    )
    agent2 = create_agent("test", tmp_path)
    runtime2 = AgentRuntime(agent2)

    async def run_deferring():
        await runtime2.mcp.enable("docs")
        with agent2.override(model=_deferring_model(model)):
            async for _ in runtime2.stream("hi"):
                pass
        await _assert_processes_closed(log, runtime2.mcp)

    asyncio.run(run_deferring())
    assert "mcp_search" not in seen[-1] and "mcp_call" not in seen[-1]
    assert "search_tools" in seen[-1]


def test_lazy_connect_and_disk_catalog_cache_avoid_spawning_unused_servers(tmp_path):
    """Enabled servers stay idle on unused turns, and cached catalogs survive restarts."""
    script, log, state_file = _make_stdio_script(tmp_path)
    _write_config(
        {
            "docs": {"command": sys.executable, "args": [str(script), str(log), str(state_file)]},
            "direct_srv": {
                "command": sys.executable,
                "args": [str(script), str(log), str(state_file)],
                "direct": True,
            },
        }
    )

    async def idle_model(messages, info):
        yield "nothing to call"

    async def search_only_model(messages, info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield {
                0: DeltaToolCall(
                    name="mcp_search",
                    json_args='{"query":"echo","server":"docs"}',
                    tool_call_id="s",
                )
            }
        else:
            yield "searched"

    async def call_direct_model(messages, info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield {
                0: DeltaToolCall(
                    name="mcp_direct_srv_echo", json_args='{"value":"hello"}', tool_call_id="d1"
                )
            }
        else:
            yield "called"

    async def run():
        # Session 1: enable proxied `docs`; idle turn connects 0 times!
        r1 = AgentRuntime(Agent(_non_deferring_model(idle_model)))
        await r1.mcp.enable("docs")
        async for _ in r1.stream("just chatting"):
            pass
        assert _connection_count(log) == 0

        # Search populates memory + disk cache (1 connection), closes cleanly.
        r1_search = AgentRuntime(Agent(_non_deferring_model(search_only_model)))
        r1_search.mcp = r1.mcp
        async for _ in r1_search.stream("find echo"):
            pass
        assert _connection_count(log) == 1
        await _assert_processes_closed(log, r1_search.mcp)

        # Session 2 (fresh MCPState simulating restart): `mcp_search` hits disk cache -> 0 spawns!
        r2 = AgentRuntime(Agent(_non_deferring_model(search_only_model)))
        await r2.mcp.enable("docs")
        async for _ in r2.stream("find echo again"):
            pass
        assert _connection_count(log) == 1

        # Direct server: Turn 1 cold cache -> 1 connection to list tools;
        # Session 3 idle turn -> hits disk cache -> 0 connections!
        # Session 3 tool call -> lazily connects once to execute!
        r3 = AgentRuntime(Agent(_non_deferring_model(idle_model)))
        await r3.mcp.enable("direct_srv")
        async for _ in r3.stream("warm direct"):
            pass
        assert _connection_count(log) == 2
        await _assert_processes_closed(log, r1_search.mcp, r3.mcp)

        r4 = AgentRuntime(Agent(_non_deferring_model(idle_model)))
        await r4.mcp.enable("direct_srv")
        async for _ in r4.stream("idle direct"):
            pass
        assert _connection_count(log) == 2  # Zero new spawns!

        r5 = AgentRuntime(Agent(_non_deferring_model(call_direct_model)))
        await r5.mcp.enable("direct_srv")
        async for _ in r5.stream("call direct"):
            pass
        assert _connection_count(log) == 3  # Connected lazily on call_tool.
        assert "echo:hello" in str(r5.history)
        await _assert_processes_closed(log, r2.mcp, r4.mcp, r5.mcp)

        # Disabling invalidates the disk cache so the next enable refreshes.
        r2.mcp.disable("docs")
        r6 = AgentRuntime(Agent(_non_deferring_model(search_only_model)))
        await r6.mcp.enable("docs")
        async for _ in r6.stream("fresh search"):
            pass
        assert _connection_count(log) == 4
        await _assert_processes_closed(log, r2.mcp, r6.mcp)

    asyncio.run(run())


def test_stale_disk_cache_refreshes_automatically_when_new_tool_is_called(tmp_path):
    script, log, state_file = _make_stdio_script(tmp_path)
    _write_config(
        {"docs": {"command": sys.executable, "args": [str(script), str(log), str(state_file)]}}
    )

    async def warm_model(messages, info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield {
                0: DeltaToolCall(name="mcp_search", json_args='{"server":"docs"}', tool_call_id="s")
            }
        else:
            yield "ok"

    async def call_new_tool(messages, info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield {
                0: DeltaToolCall(
                    name="mcp_call",
                    json_args='{"server":"docs","tool":"brandNew","arguments":{"x":"1"}}',
                    tool_call_id="c",
                )
            }
        else:
            yield "done"

    async def run():
        r1 = AgentRuntime(Agent(_non_deferring_model(warm_model)))
        await r1.mcp.enable("docs")
        async for _ in r1.stream("warm"):
            pass
        assert _connection_count(log) == 1

        # Server now offers `brandNew` which wasn't in the disk cache.
        state_file.write_text(
            json.dumps(
                [
                    {
                        "name": "brandNew",
                        "description": "Added after caching",
                        "inputSchema": {"type": "object", "properties": {"x": {"type": "string"}}},
                    }
                ]
            )
        )
        r2 = AgentRuntime(Agent(_non_deferring_model(call_new_tool)))
        await r2.mcp.enable("docs")
        async for _ in r2.stream("call new"):
            pass
        assert 'brandNew:{"x": "1"}' in str(r2.history)
        assert _connection_count(log) == 2
        await _assert_processes_closed(log, r1.mcp, r2.mcp)

    asyncio.run(run())


def test_mcp_call_validates_arguments_and_accepts_prefixed_tool_name(tmp_path):
    script, log, state_file = _make_stdio_script(tmp_path)
    _write_config(
        {"docs": {"command": sys.executable, "args": [str(script), str(log), str(state_file)]}}
    )
    step = 0

    async def model(messages, info):
        nonlocal step
        step += 1
        if step == 1:
            # Missing required `value` field -> rejected locally before calling server!
            yield {
                0: DeltaToolCall(
                    name="mcp_call",
                    json_args='{"server":"docs","tool":"echo","arguments":{"count":3}}',
                    tool_call_id="bad",
                )
            }
        elif step == 2:
            # Prefixed name `mcp_docs_echo` is tolerated cleanly.
            yield {
                0: DeltaToolCall(
                    name="mcp_call",
                    json_args='{"server":"docs","tool":"mcp_docs_echo","arguments":{"value":"ok"}}',
                    tool_call_id="good",
                )
            }
        else:
            yield "done"

    async def run():
        r = AgentRuntime(Agent(_non_deferring_model(model)))
        await r.mcp.enable("docs")
        async for _ in r.stream("go"):
            pass
        part_contents = [
            str(p.content)
            for m in r.history
            for p in getattr(m, "parts", ())
            if hasattr(p, "content")
        ]
        assert any("Invalid arguments for docs/echo" in c for c in part_contents)
        assert any("'value' is a required property" in c for c in part_contents)
        assert any("echo:ok" in c for c in part_contents)
        await _assert_processes_closed(log, r.mcp)

    asyncio.run(run())


def test_broken_proxied_server_is_lazy_and_isolated_during_search(tmp_path):
    script, log, state_file = _make_stdio_script(tmp_path)
    _write_config(
        {
            "docs": {"command": sys.executable, "args": [str(script), str(log), str(state_file)]},
            "broken": {"command": "/does/not/exist"},
        }
    )
    warnings = []
    search_payload = []

    async def idle(messages, info):
        yield "idle"

    async def search_all(messages, info):
        if not any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            yield {
                0: DeltaToolCall(name="mcp_search", json_args='{"query":"echo"}', tool_call_id="s")
            }
        else:
            search_payload.extend(
                p.content for m in messages for p in m.parts if isinstance(p, ToolReturnPart)
            )
            yield "done"

    async def run():
        r = AgentRuntime(Agent(_non_deferring_model(idle)))
        r.warning_notice = warnings.append
        await r.mcp.enable("docs")
        await r.mcp.enable("broken")
        # Unused turn: broken server isn't even touched -> no warning!
        async for _ in r.stream("hi"):
            pass
        assert warnings == []

        # Search across all servers: broken server warns & is listed unavailable; docs matches.
        r2 = AgentRuntime(Agent(_non_deferring_model(search_all)))
        r2.mcp = r.mcp
        r2.warning_notice = warnings.append
        async for _ in r2.stream("search"):
            pass
        assert len(warnings) == 1 and "broken" in warnings[0]
        assert search_payload[0]["tools"][0]["server"] == "docs"
        assert "broken" in search_payload[0]["unavailable"]
        await _assert_processes_closed(log, r.mcp)

    asyncio.run(run())


def test_disk_catalog_never_persists_secrets_and_isolates_profiles():
    cfg = ServerConfig(
        url="https://mcp.example.com/mcp",
        headers={"Authorization": "Bearer super-secret-token"},
    )
    cat = ServerCatalog(
        tools=(CachedTool("ping", "Ping", {"type": "object", "properties": {}}),),
        cached_at=time.time(),
    )
    save_disk_catalog("svc", cfg, "DEFAULT", cat)
    files = list(catalog_dir().glob("*.json"))
    assert len(files) == 1
    assert files[0].stat().st_mode & 0o777 == 0o600
    assert "super-secret-token" not in files[0].name
    assert "super-secret-token" not in files[0].read_text()
    assert load_disk_catalog("svc", cfg, "DEFAULT") is not None
    assert load_disk_catalog("svc", cfg, "WORK-PROFILE") is None
    delete_disk_catalog("svc", cfg, "DEFAULT")
    assert load_disk_catalog("svc", cfg, "DEFAULT") is None


def test_search_catalogs_ranks_camelcase_exact_and_validates_schemas():
    catalogs = {
        "linear": ServerCatalog(
            tools=(
                CachedTool("listIssues", "List workspace issues", {"type": "object"}),
                CachedTool("createComment", "Add a comment", {"type": "object"}),
            )
        ),
        "gdrive": ServerCatalog(
            tools=(CachedTool("search_files", "Search files in Drive", {"type": "object"}),)
        ),
    }
    res = search_catalogs(catalogs, query="issues")
    assert [t["tool"] for t in res["tools"]] == ["listIssues"]
    res_all = search_catalogs(catalogs, query="", limit=2)
    assert res_all["shown"] == 2 and res_all["total_matches"] == 3
    assert "Showing 2 of 3" in res_all["note"]

    # Broken schema does not block calls; real validation errors are formatted cleanly.
    assert validate_arguments({"type": "not-a-valid-type"}, {"a": 1}) is None
    err = validate_arguments(
        {"type": "object", "properties": {"n": {"type": "integer"}}, "required": ["n"]},
        {"n": "nope"},
    )
    assert err is not None and "n:" in err


def test_tool_display_labels_and_summaries_for_mcp_proxy():
    assert label("mcp_search") == "Search MCP"
    assert label("mcp_call") == "MCP"
    assert target("mcp_search", {"server": "gdrive", "query": "budget"}) == "gdrive: budget"
    assert target("mcp_search", {"server": "gdrive"}) == "gdrive"
    assert target("mcp_search", {"query": "issues"}) == "issues"
    assert target("mcp_search", {}) == "all enabled"
    assert target("mcp_call", {"server": "gdrive", "tool": "search_files"}) == "gdrive/search_files"


def test_mcp_call_accepts_null_arguments_and_latches_proxy_used(tmp_path):
    """Gemini/Antigravity send `arguments: null` for zero-arg tools; proxy stays latched."""
    script, log, state_file = _make_stdio_script(tmp_path)
    _write_config(
        {"docs": {"command": sys.executable, "args": [str(script), str(log), str(state_file)]}}
    )
    seen_tools: list[set[str]] = []
    step = 0

    async def model(messages, info):
        nonlocal step
        seen_tools.append({t.name for t in info.function_tools})
        step += 1
        if step == 1:
            yield {
                0: DeltaToolCall(
                    name="mcp_call",
                    json_args='{"server":"docs","tool":"listIssues","arguments":null}',
                    tool_call_id="null-args",
                )
            }
        else:
            yield "ok"

    async def run():
        # Bare Agent (no MCPServers(proxy=True)): enabling then disabling still latches proxy_used.
        r = AgentRuntime(Agent(_non_deferring_model(model)))
        await r.mcp.enable("docs")
        async for _ in r.stream("turn 1"):
            pass
        assert "issues:all" in str(r.history)
        r.mcp.disable("docs")
        async for _ in r.stream("turn 2"):
            pass
        await _assert_processes_closed(log, r.mcp)

    asyncio.run(run())
    assert {"mcp_search", "mcp_call"} <= seen_tools[-1]


def test_a_server_dropped_while_connecting_is_disconnected():
    from pydantic_ai.exceptions import ModelRetry

    from pcode.mcp_server import McpServer

    started = asyncio.Event()
    proceed = asyncio.Event()
    events: list[str] = []

    class SlowConnect:
        async def __aenter__(self):
            events.append("enter_start")
            started.set()
            await proceed.wait()
            events.append("enter_done")
            return self

        async def __aexit__(self, *args):
            events.append("exit")

    async def run():
        server = McpServer("slow", SlowConnect())
        connecting = asyncio.create_task(server.connect())
        await started.wait()
        closing = asyncio.create_task(server.aclose())
        await asyncio.sleep(0.01)
        proceed.set()
        await closing
        with pytest.raises(ModelRetry, match="no longer enabled"):
            await connecting

    asyncio.run(run())
    assert events == ["enter_start", "enter_done", "exit"]


def test_review_edge_cases_catalog_key_cached_at_failover_and_oauth_warm():
    from types import SimpleNamespace

    from pcode.mcp import _withholds_schemas
    from pcode.mcp_oauth import SignInRequired
    from pcode.mcp_proxy import CATALOG_VERSION, catalog_key
    from pcode.mcp_server import McpServer

    # 1. URL query/userinfo secrets do not enter catalog_key; templates survive key rotation.
    raw = {"url": "https://api.example.com/mcp?key=${K}"}
    cfg1 = ServerConfig(url="https://user:s1@api.example.com/mcp?key=secret1")
    cfg2 = ServerConfig(url="https://user:s2@api.example.com/mcp?key=secret2")
    assert catalog_key("svc", cfg1, "DEFAULT") == catalog_key("svc", cfg2, "DEFAULT")
    assert catalog_key("svc", cfg1, "DEFAULT", raw_entry=raw) == catalog_key(
        "svc", cfg2, "DEFAULT", raw_entry=raw
    )

    # 2. ServerCatalog.from_dict rejects bool and NaN cached_at.
    assert (
        ServerCatalog.from_dict({"version": CATALOG_VERSION, "cached_at": True, "tools": []})
        is None
    )
    assert (
        ServerCatalog.from_dict(
            {"version": CATALOG_VERSION, "cached_at": float("nan"), "tools": []}
        )
        is None
    )

    # 3. _withholds_schemas checks active_model before models[0].
    deferring = SimpleNamespace(tool_deferral_mode="standalone")
    non_deferring = SimpleNamespace(tool_deferral_mode=None)
    failover = SimpleNamespace(models=[deferring, non_deferring], active_model=non_deferring)
    assert not _withholds_schemas(failover)

    # 4. Signing in fails when only listing the tools shows it is needed.
    class OAuthListingToolset:
        async def __aenter__(self):
            return self

        async def list_tools(self):
            raise SignInRequired("sign in required")

    with pytest.raises(SignInRequired):
        asyncio.run(McpServer("remote", OAuthListingToolset()).sign_in())


def test_a_long_search_result_keeps_the_best_schema_and_names_the_rest():
    def tool(name, size):
        schema = {"type": "object", "properties": {"a": {"description": "x" * size}}}
        return CachedTool(name, f"Edit an event. {name} " + "words " * 100, schema)

    catalogs = {
        "calendar": ServerCatalog(
            tools=(tool("create_event", 20_000), tool("delete_event", 3_000), tool("event", 10)),
            instructions="Use RFC 3339 times.",
        )
    }
    result = search_catalogs(catalogs, query="create event")
    best, *others = result["tools"]
    # Whole however long, or nothing could be called.
    assert best["tool"] == "create_event" and best["input_schema"]
    assert {entry["tool"] for entry in others} == {"delete_event", "event"}
    assert all("input_schema" not in entry and len(entry["summary"]) <= 160 for entry in others)
    assert "2 have only a summary" in result["note"]
    assert result["server_instructions"] == {"calendar": "Use RFC 3339 times."}

    # Its exact name gets the schema of one that was only named.
    found = search_catalogs(catalogs, query="delete_event")["tools"][0]
    assert found["tool"] == "delete_event" and found["input_schema"]


@pytest.mark.parametrize("name", ["get_item", "getItem", "検索", "a_b_c_d_e_f_g_h_i_j_k_l_m"])
def test_an_exact_name_always_gets_its_schema(name):
    schema = {"type": "object", "properties": {"a": {"description": "x" * 9_000}}}
    names = ["aaa", name, f"{name}_batch", name.swapcase() + "_", "getitem"]
    catalog = ServerCatalog(tools=tuple(CachedTool(n, "説明" * 200, schema) for n in names))
    first, *rest = search_catalogs({"s": catalog}, query=name)["tools"]
    assert first["tool"] == name and first["input_schema"] == schema
    assert all(entry["summary"].startswith("説明") for entry in rest)


def test_only_an_absurd_search_result_is_stored_away():
    from pcode.tool_output_limits import create_tool_output_limits

    [band] = create_tool_output_limits().per_tool["mcp_search"]
    assert band.over == 60_000
