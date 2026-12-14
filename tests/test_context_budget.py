"""Regression guard for standard-session starting-context overhead.

Tracks pcode's own fixed prompt cost (instructions + wire-visible tool schemas)
in an isolated empty workspace so new bundled tools or guidance cannot silently
bloat every session and delegated worker. Infrequent capabilities should opt
into `defer_loading=True` behind `load_capability` rather than raising these
ceilings.
"""

from __future__ import annotations

import asyncio
from pathlib import Path

from pydantic_ai.messages import ModelResponse, TextPart, ToolCallPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode.agent import create_agent
from pcode.compaction import schema_tokens
from pcode.context_breakdown import instruction_rows, tool_rows
from pcode.ext import load_extensions

# Estimated-token ceilings (chars / 4) for pcode's own standard-session baseline
# with all default bundled extensions and no repo AGENTS.md or user MCP servers.
# Measured after deferring infrequent extensions: ~1,950 instructions, ~4,933
# tool schemas (~6,880 total) across 24 eager tools (down from ~12,513 / 46).
MAX_EAGER_TOOLS = 26
MAX_INSTRUCTION_TOKENS = 2_400
MAX_TOOL_SCHEMA_TOKENS = 5_600
MAX_BASELINE_TOKENS = 7_800

DEFERRED_CAPABILITY_IDS = frozenset(
    {
        "pcode_docs",
        "ext.conductor",
        "ext.notify",
        "ext.schedules",
        "ext.session_history",
        "ext.tasks",
    }
)
DEFERRED_SAMPLE_TOOLS = frozenset(
    {
        "search_pcode_docs",
        "read_pcode_docs",
        "list_hosts",
        "start_session",
        "request_conductor",
        "notify_user",
        "schedule_create",
        "search_sessions",
        "read_session",
        "task_create",
        "task_list",
    }
)


def _isolate_env(monkeypatch, tmp_path: Path) -> Path:
    home = tmp_path / "home"
    workspace = tmp_path / "workspace"
    config = tmp_path / "config"
    state = tmp_path / "state"
    for path in (home, workspace, config, state):
        path.mkdir(parents=True, exist_ok=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("XDG_CONFIG_HOME", str(config))
    monkeypatch.setenv("XDG_STATE_HOME", str(state))
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(config / "pcode"))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(state / "pcode" / "sessions"))
    return workspace


def _capture_standard_session(workspace: Path) -> tuple[object, list[str]]:
    exts = load_extensions(workspace)
    captured: dict = {}

    async def stream_model(messages, info):
        captured["params"] = info.model_request_parameters
        captured["wire_tools"] = [tool.name for tool in info.function_tools]
        yield "ok"

    agent = create_agent("test", workspace, extensions=exts.capabilities, subagents=exts.subagents)

    async def run() -> None:
        with agent.override(model=FunctionModel(stream_function=stream_model)):
            await agent.run("hello")

    asyncio.run(run())
    return captured["params"], captured["wire_tools"]


def test_standard_session_starting_context_stays_within_budget(tmp_path, monkeypatch):
    workspace = _isolate_env(monkeypatch, tmp_path)
    params, wire_tools = _capture_standard_session(workspace)

    irows = instruction_rows(params.instruction_parts or [])
    trows = tool_rows(params)
    instruction_total = sum(row.tokens for row in irows)
    tool_total = sum(row.tokens for row in trows)
    baseline_total = instruction_total + tool_total

    # Active tool accounting must match wire-visible tools (no unrevealed deferred schemas).
    assert {row.label for row in trows} == set(wire_tools)
    assert schema_tokens(params) <= MAX_TOOL_SCHEMA_TOKENS

    top_instructions = ", ".join(f"{r.label}={r.tokens}" for r in irows[:6])
    top_tools = ", ".join(f"{r.label}={r.tokens}" for r in trows[:8])
    detail = (
        f"instructions={instruction_total} ({top_instructions}); "
        f"tools={tool_total} across {len(wire_tools)} tools ({top_tools}); "
        f"total={baseline_total}. Defer infrequent capabilities with defer_loading=True."
    )

    assert len(wire_tools) <= MAX_EAGER_TOOLS, detail
    assert instruction_total <= MAX_INSTRUCTION_TOKENS, detail
    assert tool_total <= MAX_TOOL_SCHEMA_TOKENS, detail
    assert baseline_total <= MAX_BASELINE_TOKENS, detail


def test_infrequent_bundled_extensions_are_deferred_and_load_on_demand(tmp_path, monkeypatch):
    workspace = _isolate_env(monkeypatch, tmp_path)
    exts = load_extensions(workspace)
    agent = create_agent("test", workspace, extensions=exts.capabilities, subagents=exts.subagents)

    observed: list[dict] = []

    async def responder(messages, info):
        params = info.model_request_parameters
        observed.append(
            {
                "wire_tools": {tool.name for tool in info.function_tools},
                "tool_rows": {row.label for row in tool_rows(params)},
                "schema_tokens": schema_tokens(params),
                "instructions": "\n".join(
                    part.content for part in (params.instruction_parts or [])
                ),
            }
        )
        if len(observed) == 1:
            yield {
                0: DeltaToolCall(
                    name="load_capability",
                    json_args='{"id": "ext.tasks"}',
                    tool_call_id="load-1",
                )
            }
            return
        yield "loaded"

    async def run() -> None:
        with agent.override(model=FunctionModel(stream_function=responder)):
            await agent.run("list backlog tasks")

    asyncio.run(run())
    assert len(observed) == 2

    initial, after_load = observed
    assert "load_capability" in initial["wire_tools"]
    assert not (DEFERRED_SAMPLE_TOOLS & initial["wire_tools"])
    for cap_id in DEFERRED_CAPABILITY_IDS:
        assert f"- {cap_id}:" in initial["instructions"]

    # Loading an ACP-bridged deferred extension reveals its tools and updates token accounting.
    assert {"task_create", "task_list", "task_update", "task_delete"} <= after_load["wire_tools"]
    assert {"task_create", "task_list", "task_update", "task_delete"} <= after_load["tool_rows"]
    assert after_load["schema_tokens"] > initial["schema_tokens"]


def test_shared_worker_keeps_deferred_capabilities_hidden_and_strips_parent_only_on_load(
    tmp_path, monkeypatch
):
    from pydantic_ai import Agent

    workspace = _isolate_env(monkeypatch, tmp_path)
    exts = load_extensions(workspace)
    observed: list[set[str]] = []

    def responder(messages, info):
        observed.append({tool.name for tool in info.function_tools})
        if len(observed) == 1:
            return ModelResponse(
                parts=[
                    ToolCallPart("load_capability", {"id": "ext.tasks"}, tool_call_id="load-tasks"),
                    ToolCallPart(
                        "load_capability", {"id": "ext.conductor"}, tool_call_id="load-conductor"
                    ),
                ]
            )
        return ModelResponse(parts=[TextPart("done")])

    worker = Agent(
        FunctionModel(responder),
        name="worker",
        capabilities=exts.capabilities,
    )

    asyncio.run(worker.run("check tasks and hosts"))
    assert len(observed) == 2
    before, after = observed
    assert not (DEFERRED_SAMPLE_TOOLS & before)
    # Worker sees read/create tools once loaded, never parent-only mutators.
    assert {"task_create", "task_list", "list_hosts", "inspect_host"} <= after
    assert not ({"task_update", "task_delete", "ask_host", "send_to_host", "start_session"} & after)
