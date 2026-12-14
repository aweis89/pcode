"""Conductor-only, single-use execution grants for delegated diagnosis."""

import json
import sqlite3
from contextvars import ContextVar
from copy import deepcopy
from dataclasses import dataclass, field, replace
from typing import Any, Literal

from pydantic_ai import Agent, RunContext, Tool
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ModelRetry, ToolFailed
from pydantic_ai.tools import ToolDefinition
from pydantic_ai.toolsets import FunctionToolset

from pcode import remote_profile

_OPERATION_AGENT_NAME = "operation"
_OPERATION_TOOL_NAME = "run_operation"
_OPERATION_CAPABILITY_ID = "conductor_operation"
_OPERATION_WORKSPACES = frozenset({"main", "origin"})
_OPERATION_KEYS = frozenset({"batch_id", "command", "workspace", "purpose"})

_OPERATION_SCHEMA: dict[str, Any] = {
    "type": "object",
    "description": (
        "Required when agent_name='operation' (omit for 'worker' and for continue_worker). "
        "Exact parent-authorized operation specification pinned for this single run."
    ),
    "properties": {
        "batch_id": {
            "type": "string",
            "description": "Active claimed coordination batch ID.",
        },
        "command": {
            "type": "string",
            "description": "Exact shell command authorized by Conductor for this claimed batch.",
        },
        "workspace": {
            "type": "string",
            "enum": ["main", "origin"],
            "default": "main",
            "description": "Claimed project checkout to run in: 'main' or 'origin'.",
        },
        "purpose": {
            "type": "string",
            "default": "",
            "description": "Optional short resource-job label (defaults to delegate_task purpose).",
        },
    },
    "required": ["batch_id", "command"],
    "additionalProperties": False,
}

CONDUCTOR_OPERATION_INSTRUCTIONS = (
    "You are Conductor's single-purpose operation diagnosis and verification sub-agent. "
    "You have no generic shell, file-editing, or host-control tools and no follow-up channel. "
    "Call `run_operation` once to execute the single parent-authorized operation pinned for this "
    "run, then diagnose and verify its bounded output. Do not attempt to alter the batch, "
    "command, or workspace, and do not re-run the operation. Exit status alone does not verify "
    "or finish the batch (`verified` is always false): report status, exit code, job ID, key "
    "failure or health findings, and any remaining verification Conductor must still perform "
    "before calling `finish_requests`."
)


@dataclass
class _OperationGrant:
    """Single-use, parent-pinned operation authorization for one `operation` sub-agent run."""

    batch_id: str
    command: str
    workspace: Literal["main", "origin"] = "main"
    purpose: str = ""
    consumed: bool = False


_current_operation_grant: ContextVar[_OperationGrant | None] = ContextVar(
    "conductor_operation_grant", default=None
)


def _parse_operation_grant(raw: Any, *, fallback_purpose: str = "") -> _OperationGrant:
    """Validate and freeze the parent's exact operation specification."""
    if not isinstance(raw, dict):
        raise ModelRetry(
            "`operation` must be an object with `batch_id` and `command` "
            "(plus optional `workspace`: 'main'|'origin' and `purpose`)."
        )
    unknown = sorted(set(raw) - _OPERATION_KEYS)
    if unknown:
        raise ModelRetry(f"Unknown keys in `operation`: {', '.join(unknown)}.")
    batch_id = raw.get("batch_id")
    if not isinstance(batch_id, str) or not batch_id.strip() or "\0" in batch_id:
        raise ModelRetry("`operation.batch_id` must be a non-empty string without NUL bytes.")
    command = raw.get("command")
    if not isinstance(command, str) or not command.strip() or "\0" in command:
        raise ModelRetry("`operation.command` must be a non-empty shell command without NUL bytes.")
    workspace = raw.get("workspace", "main")
    if workspace is None:
        workspace = "main"
    if not isinstance(workspace, str) or workspace not in _OPERATION_WORKSPACES:
        raise ModelRetry("`operation.workspace` must be 'main' or 'origin'.")
    purpose = raw.get("purpose", "")
    if purpose is None:
        purpose = ""
    if not isinstance(purpose, str) or "\0" in purpose:
        raise ModelRetry("`operation.purpose` must be a string without NUL bytes.")
    resolved_purpose = purpose.strip() or fallback_purpose.strip()
    if "\0" in resolved_purpose:
        raise ModelRetry("`operation.purpose` must not contain NUL bytes.")
    return _OperationGrant(
        batch_id=batch_id.strip(),
        command=command,
        workspace=workspace,  # type: ignore[arg-type]
        purpose=resolved_purpose,
    )


@dataclass
class _ConductorOperationDelegation(AbstractCapability):
    """Pins Conductor's exact authorized batch/command onto each `operation` sub-agent run.

    Parent-only: enriches `delegate_task`'s schema with an optional `operation` object,
    validates and strips it before `WorkspaceSubAgentToolset.delegate_task` runs, and binds
    a single-use `_OperationGrant` in a ContextVar scoped only to that child run. General
    workers never receive a grant, and `continue_worker` follow-ups stay strictly read-only.
    """

    id: str | None = "conductor_operation_delegation"
    # Providers can repeat a tool_call_id. Keep the actual call alive until dispatch
    # so neither duplicate IDs nor object ID reuse can transfer a grant.
    _grants: dict[int, tuple[object, _OperationGrant]] = field(
        default_factory=dict, repr=False, compare=False
    )

    async def for_run(self, ctx):
        return _ConductorOperationDelegation()

    async def wrap_run(self, ctx, *, handler):
        try:
            return await handler()
        finally:
            self._grants.clear()

    async def prepare_tools(
        self, ctx: RunContext[Any], tool_defs: list[ToolDefinition]
    ) -> list[ToolDefinition]:
        updated: list[ToolDefinition] = []
        for tool_def in tool_defs:
            if tool_def.name == "delegate_task":
                schema = deepcopy(tool_def.parameters_json_schema)
                props = dict(schema.get("properties") or {})
                props["operation"] = deepcopy(_OPERATION_SCHEMA)
                schema["properties"] = props
                tool_def = replace(tool_def, parameters_json_schema=schema)
            updated.append(tool_def)
        return updated

    async def before_tool_validate(self, ctx, *, call, tool_def, args):
        if call.tool_name != "delegate_task":
            return args
        parsed = args
        if isinstance(args, str):
            try:
                parsed = json.loads(args) if args.strip() else {}
            except ValueError:
                return args
        if not isinstance(parsed, dict):
            return args
        agent_name = parsed.get("agent_name")
        raw_op = parsed.get("operation")
        has_op = "operation" in parsed and raw_op is not None
        continue_worker = str(parsed.get("continue_worker") or "").strip()
        if agent_name == _OPERATION_AGENT_NAME:
            if remote_profile.active() is not None:
                raise ModelRetry("Operation sub-agent requires a local Conductor.")
            if continue_worker:
                if has_op:
                    raise ModelRetry(
                        "Cannot pass `operation` with `continue_worker`; follow-ups on an "
                        "existing operation worker are read-only over its captured result."
                    )
                self._grants.pop(id(call), None)
            else:
                if not has_op:
                    raise ModelRetry(
                        "Delegating to `operation` requires `operation={'batch_id': ..., "
                        "'command': ..., 'workspace': 'main'|'origin'}` (except when using "
                        "`continue_worker`). For simple jobs without extra diagnosis, call "
                        "`delegate_operation` directly."
                    )
                fallback_purpose = str(parsed.get("purpose") or "").strip()
                self._grants[id(call)] = (
                    call,
                    _parse_operation_grant(raw_op, fallback_purpose=fallback_purpose),
                )
            return {key: value for key, value in parsed.items() if key != "operation"}
        if has_op:
            raise ModelRetry("`operation` is only allowed when `agent_name='operation'`.")
        if "operation" in parsed:
            return {key: value for key, value in parsed.items() if key != "operation"}
        return args

    async def on_tool_validate_error(self, ctx, *, call, tool_def, args, error):
        if call.tool_name == "delegate_task":
            self._grants.pop(id(call), None)
        raise error

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        if call.tool_name != "delegate_task":
            return await handler(args)
        pending = self._grants.pop(id(call), None)
        grant = pending[1] if pending is not None else None
        if args.get("agent_name") == _OPERATION_AGENT_NAME:
            if not str(args.get("continue_worker") or "").strip() and grant is None:
                raise ModelRetry(
                    "Delegating to `operation` requires an explicit parent-authorized "
                    "`operation` specification (`batch_id` and `command`)."
                )
            token = _current_operation_grant.set(grant)
        else:
            token = _current_operation_grant.set(None)
        try:
            return await handler(args)
        finally:
            _current_operation_grant.reset(token)


async def _run_bound_operation(ctx: RunContext[Any]) -> dict[str, Any]:
    """Execute the single parent-authorized operation pinned for this run.

    Batch ID, command, workspace, and purpose are fixed by the Conductor parent and
    cannot be modified or re-run by this sub-agent. Returns the bounded job output
    and exit status (`verified` is always false) for diagnosis and verification.
    """
    grant = _current_operation_grant.get()
    if grant is None:
        raise ToolFailed(
            "No parent-authorized operation grant is active for this run. "
            "Diagnose only from existing context; do not attempt to execute commands."
        )
    if grant.consumed:
        raise ToolFailed(
            "The parent-authorized operation for this run has already executed and cannot "
            "be re-run. Diagnose the captured result instead."
        )
    grant.consumed = True
    from pcode.operation_worker import execute_operation

    try:
        return await execute_operation(
            grant.batch_id,
            grant.command,
            purpose=grant.purpose,
            workspace=grant.workspace,
        )
    except ValueError as exc:
        raise ToolFailed(str(exc)) from None
    except (OSError, sqlite3.Error) as exc:
        raise ToolFailed(f"Operation unavailable: {exc}") from None


class _OperationToolCapability(AbstractCapability):
    """Single-purpose toolset for Conductor's `operation` sub-agent.

    Exposes only `run_operation` (backed by `pcode.operation_worker.execute_operation`
    against the run's parent-pinned `_OperationGrant`), filtering out and blocking
    any other tool even if shared capabilities attach one.
    """

    id = _OPERATION_CAPABILITY_ID
    bridge_to_acp = True

    def __init__(self) -> None:
        self._toolset = FunctionToolset(
            [Tool(_run_bound_operation, name=_OPERATION_TOOL_NAME, takes_ctx=True)]
        )

    def get_instructions(self) -> str:
        return CONDUCTOR_OPERATION_INSTRUCTIONS

    def get_toolset(self):
        return self._toolset

    async def prepare_tools(
        self, ctx: RunContext[Any], tool_defs: list[ToolDefinition]
    ) -> list[ToolDefinition]:
        return [td for td in tool_defs if td.name == _OPERATION_TOOL_NAME]

    async def before_tool_execute(self, ctx, *, call, tool_def, args):
        if tool_def.name != _OPERATION_TOOL_NAME:
            raise ToolFailed(
                f"Tool {tool_def.name!r} is not permitted in Conductor's operation sub-agent."
            )
        return args


def _create_conductor_operation_worker() -> Agent:
    from pcode.agent import tool_retries

    return Agent(
        name=_OPERATION_AGENT_NAME,
        retries=tool_retries(),
        description=(
            "Opt-in single-operation diagnosis and verification sub-agent for one claimed "
            "coordination batch. Use `delegate_operation` directly for simple jobs to avoid "
            "sub-agent overhead. Delegate to `operation` only when you need intelligent "
            "diagnosis or verification of a claimed operation's output without cluttering this "
            "conversation; pass `operation={'batch_id': ..., 'command': ..., 'workspace': "
            "'main'|'origin', 'purpose': ...}` to pin the exact authorized execution for this "
            "run (no generic shell, no file edits, single execution, no follow-up questions)."
        ),
        capabilities=[_OperationToolCapability()],
    )
