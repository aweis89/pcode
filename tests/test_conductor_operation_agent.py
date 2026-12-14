"""Tests for Conductor's opt-in single-purpose `operation` sub-agent."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent, ModelRetry, RunContext
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import (
    ModelMessage,
    ModelResponse,
    TextPart,
    ToolCallPart,
    ToolReturnPart,
)
from pydantic_ai.models.function import AgentInfo, DeltaToolCall, FunctionModel
from pydantic_ai.models.test import TestModel
from pydantic_ai.tools import ToolDefinition
from pydantic_ai.usage import RunUsage

from pcode import antigravity, operation_worker, remote_profile
from pcode.agent import create_agent
from pcode.antigravity import AntigravityModel
from pcode.antigravity_tools import (
    BRIDGED_CAPABILITIES,
    CONDUCTOR_ANTIGRAVITY_NOTE,
    CONDUCTOR_DELEGATION_PROMPT_NOTE,
    CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE,
    CONDUCTOR_OPERATION_DELEGATION_NOTE,
    CONDUCTOR_WORKER_ANTIGRAVITY_NOTE,
    WORKER_EXCLUDED_TOOLS,
)
from pcode.claude_sdk.workspace import CWD_SETTING
from pcode.conductor_tools import (
    CONDUCTOR_INSTRUCTIONS,
    WORKER_INSTRUCTIONS,
    load_conductor_extensions,
)
from pcode.ext import ExtensionUI
from pcode.isolated_delegation import WorkspaceSubAgents
from pcode.operation_agent import (
    CONDUCTOR_OPERATION_INSTRUCTIONS,
    _ConductorOperationDelegation,
    _create_conductor_operation_worker,
    _OperationToolCapability,
)

pytestmark = pytest.mark.anyio


def _subagents_cap(agent: Agent) -> WorkspaceSubAgents:
    found: list[WorkspaceSubAgents] = []

    def walk(cap) -> None:
        if isinstance(cap, WorkspaceSubAgents):
            found.append(cap)
        for child in getattr(cap, "capabilities", ()):
            walk(child)

    for cap in agent._root_capability.capabilities:
        walk(cap)
    assert len(found) == 1
    return found[0]


def _delegate_map(agent: Agent) -> dict[str, Agent]:
    sub = _subagents_cap(agent)
    return {entry.resolved_name: entry.agent for entry in sub.agents}


def _make_claimed_batch(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    *,
    repo_name: str = "project",
    target: str = "shared-build",
    session_id: str = "sess-req",
):
    state_dir = tmp_path / "state"
    monkeypatch.setenv("XDG_STATE_HOME", str(state_dir))
    monkeypatch.setattr(operation_worker.sandbox, "SESSION_ENABLED", False)
    store = operation_worker.Coordination(
        operation_worker.conductor_state_dir(operation_worker.active_profile_id())
        / "coordination.sqlite3"
    )
    repo = tmp_path / repo_name
    repo.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", repo], check=True)
    origin = repo / "origin"
    origin.mkdir(exist_ok=True)
    req = store.submit(session_id, str(origin), "run build", target)
    [claimed] = store.claim([req["id"]])
    return store, claimed, repo, origin


def _streaming_model(handler):
    """Wrap a `ModelResponse`-returning handler so both `.run()` and streamed delegates work."""

    async def stream(messages: list[ModelMessage], info: AgentInfo):
        response = handler(messages, info)
        calls: dict[int, DeltaToolCall] = {}
        texts: list[str] = []
        for idx, part in enumerate(response.parts):
            if isinstance(part, ToolCallPart):
                calls[idx] = DeltaToolCall(
                    name=part.tool_name,
                    json_args=part.args_as_json_str(),
                    tool_call_id=part.tool_call_id,
                )
            elif isinstance(part, TextPart):
                texts.append(part.content)
        if calls:
            yield calls
        for text in texts:
            yield text

    return FunctionModel(handler, stream_function=stream)


def _conductor_agent(workspace: Path, model) -> Agent:
    workspace.mkdir(parents=True, exist_ok=True)
    loaded = load_conductor_extensions(workspace, ExtensionUI(), session_dir=workspace)
    agent = create_agent(
        "test",
        workspace,
        loaded.capabilities,
        loaded.subagents,
        conductor_mode=True,
    )
    agent.model = model
    return agent


async def test_operation_subagent_is_conductor_only_opt_in_and_disabled_in_remote_profile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    loaded = load_conductor_extensions(tmp_path, ExtensionUI(), session_dir=tmp_path)

    # Regular coding agent never gets the `operation` sub-agent or `operation` schema.
    coder = create_agent("test", tmp_path, conductor_mode=False)
    assert "operation" not in _delegate_map(coder)
    assert "worker" in _delegate_map(coder)

    # Local Conductor gets both read-only `worker` and opt-in `operation`.
    conductor = create_agent(
        "test", tmp_path, loaded.capabilities, loaded.subagents, conductor_mode=True
    )
    delegates = _delegate_map(conductor)
    assert set(delegates) == {"worker", "operation"}
    assert "delegate_operation" in (delegates["operation"].description or "")
    assert "opt-in" in (delegates["operation"].description or "").lower()

    # Remote profile disables the `operation` sub-agent on Conductor.
    monkeypatch.setattr(remote_profile, "active", lambda: SimpleNamespace(name="remote"))
    remote_conductor = create_agent(
        "test", tmp_path, loaded.capabilities, loaded.subagents, conductor_mode=True
    )
    assert set(_delegate_map(remote_conductor)) == {"worker"}


async def test_operation_subagent_exposes_only_run_operation_and_blocks_all_other_tools(
    tmp_path: Path,
) -> None:
    loaded = load_conductor_extensions(tmp_path, ExtensionUI(), session_dir=tmp_path)
    conductor = create_agent(
        "test", tmp_path, loaded.capabilities, loaded.subagents, conductor_mode=True
    )
    delegates = _delegate_map(conductor)
    op_agent = delegates["operation"]
    worker_agent = delegates["worker"]

    # Capture the exact prepared tool list seen by the `operation` sub-agent's model.
    seen_tools: list[str] = []
    seen_schema: dict = {}

    def op_model(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        seen_tools.extend(td.name for td in info.function_tools)
        for td in info.function_tools:
            if td.name == "run_operation":
                seen_schema.update(td.parameters_json_schema)
        return ModelResponse(parts=[TextPart("no-op")])

    # Run through the real shared_capabilities Conductor attaches to delegates.
    sub = _subagents_cap(conductor)
    await op_agent.run(
        "inspect",
        model=FunctionModel(op_model),
        capabilities=list(sub.shared_capabilities),
    )
    assert seen_tools == ["run_operation"]
    assert seen_schema.get("properties") == {}

    # `worker` must NOT have `run_operation` or `delegate_operation`, and keeps `ask_parent`.
    worker_tools: list[str] = []

    def worker_model(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        worker_tools.extend(td.name for td in info.function_tools)
        return ModelResponse(parts=[TextPart("ok")])

    await worker_agent.run(
        "triage",
        model=FunctionModel(worker_model),
        capabilities=list(sub.shared_capabilities),
    )
    assert "run_operation" not in worker_tools
    assert "delegate_operation" not in worker_tools
    assert "edit_file" not in worker_tools
    assert "write_file" not in worker_tools
    assert "ask_parent" in worker_tools
    assert "list_hosts" in worker_tools

    # Defense-in-depth: capability hooks strip and refuse any non-`run_operation` tool.
    cap = _OperationToolCapability()
    ctx = RunContext(deps=None, model=TestModel(), usage=RunUsage(), agent=op_agent)
    prepared = await cap.prepare_tools(
        ctx,
        [
            ToolDefinition(name="shell", description=""),
            ToolDefinition(name="edit_file", description=""),
            ToolDefinition(name="read_file", description=""),
            ToolDefinition(name="ask_parent", description=""),
            ToolDefinition(name="run_operation", description=""),
        ],
    )
    assert [td.name for td in prepared] == ["run_operation"]
    with pytest.raises(ToolFailed, match="not permitted"):
        await cap.before_tool_execute(
            ctx,
            call=ToolCallPart("shell", {"command": "id"}),
            tool_def=ToolDefinition(name="shell", description=""),
            args={"command": "id"},
        )


async def test_operation_subagent_has_zero_ambient_authority_without_parent_grant() -> None:
    op_agent = _create_conductor_operation_worker()
    seen_returns: list[str] = []

    def model(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        returns = [p for p in messages[-1].parts if isinstance(p, ToolReturnPart)]
        if returns:
            seen_returns.extend(str(p.content) for p in returns)
            return ModelResponse(parts=[TextPart("cannot run without parent grant")])
        return ModelResponse(parts=[ToolCallPart("run_operation", {})])

    result = await op_agent.run("Run something", model=FunctionModel(model))
    assert result.output == "cannot run without parent grant"
    assert any("No parent-authorized operation grant" in text for text in seen_returns)


@pytest.mark.parametrize("selection", ["main", "origin"])
async def test_parent_pinned_operation_executes_once_and_diagnoses_real_batch(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, selection: str
) -> None:
    store, claimed, repo, origin = _make_claimed_batch(tmp_path, monkeypatch)
    expected_cwd = str(repo.resolve() if selection == "main" else origin.resolve())
    child_tool_returns: list[tuple[str, object]] = []
    parent_tool_returns: list[str] = []

    def routed_model(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        tool_names = {td.name for td in info.function_tools}
        returns = [p for p in messages[-1].parts if isinstance(p, ToolReturnPart)]

        # Child `operation` sub-agent: only sees `run_operation`.
        if tool_names == {"run_operation"}:
            if not returns:
                # Attempt two parallel `run_operation` calls in one step: only the first
                # may run, the second must be refused immediately.
                return ModelResponse(
                    parts=[
                        ToolCallPart("run_operation", {}, tool_call_id="op-1"),
                        ToolCallPart("run_operation", {}, tool_call_id="op-2"),
                    ]
                )
            for ret in returns:
                child_tool_returns.append((ret.outcome, ret.content))
            return ModelResponse(parts=[TextPart("Diagnosed exit_code=4; verified remains false.")])

        # Parent Conductor: delegates to `operation` with pinned batch/command.
        if returns:
            parent_tool_returns.extend(str(p.content) for p in returns)
            return ModelResponse(parts=[TextPart("Reported diagnosis.")])
        return ModelResponse(
            parts=[
                ToolCallPart(
                    "delegate_task",
                    {
                        "agent_name": "operation",
                        "purpose": "verify failing build",
                        "task": "Run the pinned build command and diagnose the failure.",
                        "operation": {
                            "batch_id": claimed["batch_id"],
                            "command": "pwd; echo 'ERR: linker missing symbol'; exit 4",
                            "workspace": selection,
                        },
                    },
                )
            ]
        )

    conductor = _conductor_agent(tmp_path / "conductor", _streaming_model(routed_model))
    result = await conductor.run("Diagnose the claimed build")
    assert result.output == "Reported diagnosis."

    assert len(child_tool_returns) == 2
    first_outcome, first_payload = child_tool_returns[0]
    second_outcome, second_payload = child_tool_returns[1]
    assert first_outcome == "success"
    assert isinstance(first_payload, dict)
    assert first_payload["batch_id"] == claimed["batch_id"]
    assert first_payload["workspace"] == expected_cwd
    assert first_payload["exit_code"] == 4
    assert first_payload["verified"] is False
    assert "ERR: linker missing symbol" in first_payload["output"]
    assert second_outcome == "failed"
    assert "already executed" in str(second_payload)

    assert any("Diagnosed exit_code=4" in text for text in parent_tool_returns)
    [updated] = store.list_requests()
    assert updated["status"] == "active" and updated["released_at"] and updated["job_id"]


async def test_parent_validation_guards_continue_worker_and_stringified_operation(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    store, claimed, _, _ = _make_claimed_batch(tmp_path, monkeypatch)
    step = 0
    observed_returns: list[tuple[str, str]] = []
    worker_id_holder: list[str] = []
    followup_tool_outcomes: list[tuple[str, str]] = []

    def routed_model(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        nonlocal step
        tool_names = {td.name for td in info.function_tools}
        returns = [p for p in messages[-1].parts if isinstance(p, ToolReturnPart)]

        if tool_names == {"run_operation"}:
            # First run executes once; continue_worker attempts re-exec and observes refusal.
            if not returns:
                return ModelResponse(parts=[ToolCallPart("run_operation", {})])
            ret = returns[-1]
            if ret.outcome == "failed":
                followup_tool_outcomes.append((ret.outcome, str(ret.content)))
                return ModelResponse(parts=[TextPart("Follow-up stayed read-only.")])
            return ModelResponse(parts=[TextPart("Initial run exit=0.")])

        if "list_hosts" in tool_names and "delegate_task" not in tool_names:
            return ModelResponse(parts=[TextPart("triage ok")])

        if returns:
            for ret in returns:
                text = str(ret.content)
                observed_returns.append((ret.outcome, text))
                if "Initial run exit=0." in text and "worker_id:" in text:
                    for line in text.splitlines():
                        if line.startswith("worker_id:"):
                            worker_id_holder.append(line.split(":", 1)[1].strip())
                            break

        step += 1
        if step == 1:
            # 1) Missing `operation` for `agent_name="operation"` -> ModelRetry before spawn.
            return ModelResponse(
                parts=[ToolCallPart("delegate_task", {"agent_name": "operation", "task": "run"})]
            )
        if step == 2:
            # 2) Passing `operation` to read-only `worker` -> ModelRetry.
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "worker",
                            "task": "triage",
                            "operation": {"batch_id": claimed["batch_id"], "command": "true"},
                        },
                    )
                ]
            )
        if step == 3:
            # 3) Explicit `operation=None` on `worker` -> stripped cleanly and succeeds.
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {"agent_name": "worker", "task": "triage", "operation": None},
                    )
                ]
            )
        if step == 4:
            # 4) Bad workspace value -> ModelRetry.
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "operation",
                            "task": "run",
                            "operation": {
                                "batch_id": claimed["batch_id"],
                                "command": "true",
                                "workspace": "/etc",
                            },
                        },
                    )
                ]
            )
        if step == 5:
            # 5) Stringified JSON `operation` -> decoded by StringifiedArgs and runs!
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "operation",
                            "task": "run and summarize",
                            "operation": json.dumps(
                                {
                                    "batch_id": claimed["batch_id"],
                                    "command": "echo ok-from-stringified",
                                    "workspace": "main",
                                }
                            ),
                        },
                    )
                ]
            )
        if step == 6:
            # 6) Passing `operation` on `continue_worker` -> ModelRetry.
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "operation",
                            "continue_worker": worker_id_holder[0],
                            "task": "re-run it",
                            "operation": {"batch_id": claimed["batch_id"], "command": "true"},
                        },
                    )
                ]
            )
        if step == 7:
            # 7) Valid `continue_worker` without `operation`: read-only follow-up; re-exec refused.
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "operation",
                            "continue_worker": worker_id_holder[0],
                            "task": "explain the prior output",
                        },
                    )
                ]
            )
        return ModelResponse(parts=[TextPart("all checks done")])

    conductor = _conductor_agent(tmp_path / "conductor", _streaming_model(routed_model))
    conductor.retries = {"tools": 10}
    result = await conductor.run("Verify all guards")
    assert result.output == "all checks done"

    assert observed_returns[0][0] == "retried"
    assert "requires `operation=" in observed_returns[0][1]
    assert observed_returns[1][0] == "retried"
    assert "only allowed when `agent_name='operation'`" in observed_returns[1][1]
    assert observed_returns[2][0] == "success"
    assert "triage ok" in observed_returns[2][1]
    assert observed_returns[3][0] == "retried"
    assert "'main' or 'origin'" in observed_returns[3][1]
    assert observed_returns[4][0] == "success"
    assert "Initial run exit=0." in observed_returns[4][1]
    assert observed_returns[5][0] == "retried"
    assert "Cannot pass `operation` with `continue_worker`" in observed_returns[5][1]
    assert observed_returns[6][0] == "success"
    assert "Follow-up stayed read-only." in observed_returns[6][1]
    assert followup_tool_outcomes == [
        (
            "failed",
            "No parent-authorized operation grant is active for this run. "
            "Diagnose only from existing context; do not attempt to execute commands.",
        )
    ]
    assert store.list_requests()[0]["released_at"]


async def test_parallel_background_operation_delegations_keep_grants_isolated(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, batch_a, _, _ = _make_claimed_batch(
        tmp_path, monkeypatch, repo_name="repo-a", target="target-a", session_id="s-a"
    )
    _, batch_b, _, _ = _make_claimed_batch(
        tmp_path, monkeypatch, repo_name="repo-b", target="target-b", session_id="s-b"
    )
    executed: list[tuple[str, str]] = []
    dispatched = False

    def routed_model(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        nonlocal dispatched
        tool_names = {td.name for td in info.function_tools}
        returns = [p for p in messages[-1].parts if isinstance(p, ToolReturnPart)]

        if tool_names == {"run_operation"}:
            if not returns:
                return ModelResponse(parts=[ToolCallPart("run_operation", {})])
            payload = returns[0].content
            assert isinstance(payload, dict)
            executed.append((payload["batch_id"], payload["output"].strip()))
            return ModelResponse(parts=[TextPart(f"done {payload['output'].strip()}")])

        if not dispatched:
            dispatched = True
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "operation",
                            "task": "Run A",
                            "run_in_background": True,
                            "operation": {
                                "batch_id": batch_a["batch_id"],
                                "command": "echo MARKER_A",
                                "workspace": "main",
                            },
                        },
                        tool_call_id="bg-a",
                    ),
                    ToolCallPart(
                        "delegate_task",
                        {
                            "agent_name": "operation",
                            "task": "Run B",
                            "run_in_background": True,
                            "operation": {
                                "batch_id": batch_b["batch_id"],
                                "command": "echo MARKER_B",
                                "workspace": "main",
                            },
                        },
                        tool_call_id="bg-b",
                    ),
                ]
            )
        return ModelResponse(parts=[TextPart("both background operations finished")])

    conductor = _conductor_agent(tmp_path / "conductor", _streaming_model(routed_model))
    result = await conductor.run("Run both operations in parallel")
    assert result.output == "both background operations finished"
    assert sorted(executed) == sorted(
        [(batch_a["batch_id"], "MARKER_A"), (batch_b["batch_id"], "MARKER_B")]
    )


async def test_claude_provider_routing_scopes_operation_worker_to_run_operation_only(
    tmp_path: Path,
) -> None:
    from pydantic_ai.models import ModelRequestParameters

    from pcode.claude_sdk.model import ClaudeModel, ClaudeProvider

    loaded = load_conductor_extensions(tmp_path, ExtensionUI(), session_dir=tmp_path)
    conductor = create_agent(
        "test", tmp_path, loaded.capabilities, loaded.subagents, conductor_mode=True
    )
    sub = _subagents_cap(conductor)
    op_agent = _delegate_map(conductor)["operation"]

    captured: dict = {}

    def capture_request(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        claude = ClaudeModel("claude-sonnet-4-6", provider=ClaudeProvider())
        params = ModelRequestParameters(function_tools=list(info.function_tools))
        settings, prepared_params = claude.prepare_request(info.model_settings, params)
        settings_dict = dict(settings or {})
        tools, _ = claude._prepare_tools_and_tool_choice(settings_dict, prepared_params)
        cfg = claude.session_config("sys", tools, settings_dict, prepared_params.native_tools)
        captured["cwd"] = cfg.cwd
        captured["tools"] = [t["name"] for t in json.loads(cfg.tools)]
        captured["web_tools"] = cfg.web_tools
        return ModelResponse(parts=[TextPart("checked")])

    class _FakeClaudeModel(FunctionModel):
        @property
        def system(self) -> str:
            return "claude"

    await op_agent.run(
        "inspect",
        model=_FakeClaudeModel(capture_request),
        capabilities=list(sub.shared_capabilities),
    )
    assert Path(captured["cwd"]).resolve() == tmp_path.resolve()
    assert captured["tools"] == ["run_operation"]
    assert captured["web_tools"] == ()


def _install_fake_agy(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    script = bin_dir / "agy"
    fake = Path(__file__).with_name("fake_agy.py")
    script.write_text(f'#!/bin/sh\nexec {sys.executable} -I {fake} "$@"\n')
    script.chmod(0o755)
    log = tmp_path / "agy.jsonl"
    monkeypatch.setenv("FAKE_AGY_LOG", str(log))
    monkeypatch.setenv("PATH", f"{bin_dir}:/usr/bin:/bin")
    for name in list(os.environ):
        if name.startswith(("GEMINI", "GOOGLE")):
            monkeypatch.delenv(name)

    def received(method: str | None = None) -> list[dict]:
        if not log.exists():
            return []
        complete = log.read_text().split("\n")[:-1]
        entries = [json.loads(line) for line in complete if line]
        return [e for e in entries if method is None or e.get("method") == method]

    return received


def _mcp_prompt(name: str, arguments: dict) -> str:
    return "MCP " + json.dumps({"name": name, "arguments": arguments})


async def _streamed(agent: Agent, prompt: str):
    from pydantic_ai.run import AgentRunResultEvent

    result = None
    async with agent.run_stream_events(prompt) as events:
        async for event in events:
            if isinstance(event, AgentRunResultEvent):
                result = event.result
    assert result is not None
    return result


async def test_antigravity_routing_bridges_operation_worker_with_single_tool_and_guards(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Existing project_resources guard and operation guards stay intact.
    assert "project_resources" in WORKER_EXCLUDED_TOOLS
    assert "delegate_operation" in WORKER_EXCLUDED_TOOLS
    assert "run_operation" in WORKER_EXCLUDED_TOOLS
    assert "conductor_operation" in BRIDGED_CAPABILITIES

    received = _install_fake_agy(tmp_path, monkeypatch)
    store, claimed, repo, _ = _make_claimed_batch(tmp_path, monkeypatch)
    conductor_dir = tmp_path / "conductor"
    conductor_dir.mkdir()

    loaded = load_conductor_extensions(conductor_dir, ExtensionUI(), session_dir=conductor_dir)
    agent = create_agent(
        "antigravity:fake-neon",
        conductor_dir,
        loaded.capabilities,
        loaded.subagents,
        conductor_mode=True,
    )
    agent.model_settings = {**(agent.model_settings or {}), CWD_SETTING: str(conductor_dir)}

    try:
        # 1. Parent Antigravity Conductor delegates to `operation` with a pinned batch/command.
        #    The spawned Antigravity `operation` worker calls `mcp_pcode_run_operation`.
        delegated = await _streamed(
            agent,
            _mcp_prompt(
                "delegate_task",
                {
                    "agent_name": "operation",
                    "purpose": "diagnose antigravity op",
                    "task": _mcp_prompt("run_operation", {}),
                    "operation": {
                        "batch_id": claimed["batch_id"],
                        "command": "echo AGY_OP_OK; exit 2",
                        "workspace": "main",
                    },
                },
            ),
        )

        # 2. Failover-chain Antigravity `operation` worker (`side=True, worker=False`)
        #    still receives single-purpose instructions and refuses ungranted execution.
        failover_op = Agent(
            AntigravityModel("fake-neon", side=True, worker=False),
            name="operation",
            model_settings={CWD_SETTING: str(conductor_dir)},
            capabilities=[_OperationToolCapability()],
        )
        failover_res = await _streamed(failover_op, _mcp_prompt("run_operation", {}))
    finally:
        await antigravity.shutdown()

    assert "AGY_OP_OK" in delegated.output
    assert '"exit_code": 2' in delegated.output
    assert '"verified": false' in delegated.output
    assert str(repo.resolve()) in delegated.output
    assert "No parent-authorized operation grant" in failover_res.output

    [updated] = store.list_requests()
    assert updated["status"] == "active" and updated["released_at"] and updated["job_id"]

    listed = [e for e in received() if "mcp_tools" in e]
    # 0: parent Conductor, 1: delegated `operation`, 2: failover `operation`
    assert len(listed) == 3

    parent_tools = {t["name"]: t for t in listed[0]["mcp_tools"]}
    assert "delegate_task" in parent_tools
    assert "delegate_operation" in parent_tools
    delegate_props = parent_tools["delegate_task"]["inputSchema"]["properties"]
    assert "operation" in delegate_props
    assert "worker, operation" in delegate_props["agent_name"]["description"]
    assert "operation" not in parent_tools["delegate_task"]["inputSchema"].get("required", [])

    parent_mcp_instructions = listed[0]["mcp_initialize"]["instructions"]
    assert CONDUCTOR_OPERATION_DELEGATION_NOTE in parent_mcp_instructions

    # Delegated `operation` worker exposes ONLY `run_operation` (zero other MCP/conductor tools).
    op_tools = [t["name"] for t in listed[1]["mcp_tools"]]
    assert op_tools == ["run_operation"]
    op_mcp_instructions = listed[1]["mcp_initialize"]["instructions"]
    assert CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE in op_mcp_instructions
    assert CONDUCTOR_OPERATION_INSTRUCTIONS in op_mcp_instructions
    assert CONDUCTOR_INSTRUCTIONS not in op_mcp_instructions
    assert WORKER_INSTRUCTIONS not in op_mcp_instructions
    assert CONDUCTOR_ANTIGRAVITY_NOTE not in op_mcp_instructions
    assert CONDUCTOR_WORKER_ANTIGRAVITY_NOTE not in op_mcp_instructions

    # Failover-chain `operation` worker also exposes ONLY `run_operation`.
    assert [t["name"] for t in listed[2]["mcp_tools"]] == ["run_operation"]

    new_calls = received("session/new")
    assert len(new_calls) == 3
    parent_append = new_calls[0]["params"]["_meta"]["antigravity"]["systemPrompt"]["append"]
    assert CONDUCTOR_DELEGATION_PROMPT_NOTE in parent_append
    assert CONDUCTOR_OPERATION_DELEGATION_NOTE in parent_append

    op_append = new_calls[1]["params"]["_meta"]["antigravity"]["systemPrompt"]["append"]
    assert CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE in op_append
    assert CONDUCTOR_OPERATION_INSTRUCTIONS in op_append
    assert CONDUCTOR_INSTRUCTIONS not in op_append
    assert WORKER_INSTRUCTIONS not in op_append

    failover_append = new_calls[2]["params"]["_meta"]["antigravity"]["systemPrompt"]["append"]
    assert CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE in failover_append
    assert CONDUCTOR_INSTRUCTIONS not in failover_append


async def test_conductor_operation_delegation_cleans_up_grant_on_validation_error() -> None:
    gate = _ConductorOperationDelegation()
    ctx = RunContext(deps=None, model=TestModel(), usage=RunUsage())
    call = ToolCallPart(
        "delegate_task",
        {
            "agent_name": "operation",
            "task": "run",
            "operation": {"batch_id": "b1", "command": "echo hi"},
        },
        tool_call_id="c-err",
    )
    tool_def = ToolDefinition(name="delegate_task", description="")
    cleaned = await gate.before_tool_validate(ctx, call=call, tool_def=tool_def, args=call.args)
    assert "operation" not in cleaned
    assert id(call) in gate._grants
    duplicate = ToolCallPart("delegate_task", call.args, tool_call_id="c-err")
    await gate.before_tool_validate(ctx, call=duplicate, tool_def=tool_def, args=duplicate.args)
    assert len(gate._grants) == 2
    with pytest.raises(ModelRetry, match="bad arg"):
        await gate.on_tool_validate_error(
            ctx,
            call=call,
            tool_def=tool_def,
            args=cleaned,
            error=ModelRetry("bad arg"),
        )
    assert list(gate._grants) == [id(duplicate)]
