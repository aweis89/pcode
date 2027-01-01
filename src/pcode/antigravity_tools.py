"""pcode's tools, offered to Antigravity as an MCP server.

Antigravity runs its own agent loop with its own files, shell, search and
planning tools, so pcode does not duplicate those. Everything that belongs to
pcode itself — delegation to workers on other providers (`delegate_task`,
`manage_worker`, `task_worktree`), `/advisor`, spilled tool-output retrieval
(`read_tool_result`, `grep_tool_result`), and pcode extensions that Antigravity
doesn't replace (`/browser`, `gui_sandbox`, `session_history`, `conductor`, `share_secret` with a
shell for commands that need a secret (`bridged_shell.py`), or any extension
with `bridge_to_acp = True`) — is offered the ordinary ACP way, as a stdio MCP
server in `session/new` and `session/resume`. So is every tool of the MCP
servers enabled with `/mcp enable`, deferred or not, so they share pcode's
connections and sign-ins.

A call runs through the current turn's tool manager, as any model's call would,
so capability hooks (`Browser.before_tool_execute`, output limits, workspace
guards) and delegation accounting work identically. Multimodal `ToolReturn`
images (such as browser screenshots) are forwarded as MCP image blocks, and
bridged capabilities' instructions are returned from `initialize` so `agy`
exposes them as the server's `instructions.md`.

Each session's `agy` starts `antigravity_relay.py`, which joins this bridge's
Unix socket. A call made while no pcode turn is running (a background
sub-agent after the turn ended) is refused: there is no run to execute it in.

When Antigravity omits `model` in `delegate_task`, the worker defaults to the
session's own current Antigravity model (running in an isolated `agy` session),
matching how every other provider in pcode delegates.

Each call emits `BridgedToolStarted`/`BridgedToolFinished` into the run's event
stream, which show it as any other pcode tool call (see `bridged_events.py`).
"""

from __future__ import annotations

import asyncio
import atexit
import base64
import contextlib
import contextvars
import inspect
import json
import os
import shutil
import socket
import sys
import tempfile
import time
import weakref
from collections.abc import Callable
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any
from uuid import uuid4

import anyio
from pydantic_ai import CustomEvent, ModelRetry, RunContext
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import UserError
from pydantic_ai.messages import (
    BinaryContent,
    TextContent,
    ToolCallPart,
    ToolReturn,
    ToolReturnPart,
)
from pydantic_ai.tools import ToolDenied

from pcode import bridged_shell
from pcode.acp_backend import AcpBackend
from pcode.antigravity import ANTIGRAVITY, unwrap
from pcode.conductor_tools import PARENT_ONLY_TOOLS as WORKSPACE_MUTATING_TOOLS
from pcode.models import offered_models

SERVER_NAME = "pcode"
# Core pcode tools exposed whenever the turn's tool manager offers them.
CORE_TOOLS = (
    "delegate_task",
    "manage_worker",
    "task_worktree",
    "advisor",
    "ask_parent",
    "read_tool_result",
    "grep_tool_result",
    "mcp_search",
    "mcp_call",
)
# Marks a tool whose schema `agy` puts in the prompt. Since 1.5.26 it otherwise hides
# a client's tools behind `call_mcp_tool`: the model has to read a schema file first,
# the `mcp_pcode_*` names pcode's instructions use don't exist, and Gemini sometimes
# rejects the call mid-reply with a 400. Not every tool: they share a budget of 20,000
# tokens with the user's skills, which `agy` drops first.
ALWAYS_LOAD = {"antigravity/alwaysLoad": True}
EAGER_TOOLS = frozenset(
    {*CORE_TOOLS, *bridged_shell.TOOLS, "ask_user", "request_secret", "secret_request"}
)
# Tools that belong only to the parent conversation, never to delegated workers.
# `delegate_task` and `manage_worker` are allowed on workers when offered by the
# worker's tool manager (bounded by `MAX_DELEGATION_DEPTH`), while `task_worktree`
# stays top-level only.
WORKER_EXCLUDED_TOOLS = (
    frozenset(
        {
            "task_worktree",
            "advisor",
            "request_secret",
            "ask_host",
            "send_to_host",
            "project_resources",
            "request_conductor",
            "my_requests",
            "cancel_request",
            "wait_for_hosts",
            "stop_host",
            "start_session",
            "task_update",
            "task_delete",
            "run_operation",
        }
    )
    | WORKSPACE_MUTATING_TOOLS
)
# Capability IDs whose tools and instructions are bridged to Antigravity when active.
# Any capability with `bridge_to_acp = True` is bridged the same way.
BRIDGED_CAPABILITIES = frozenset(
    {
        "browser",
        "conductor_workspace",
        "conductor_operation",
        "ext.browser",
        "ext.session_history",
        "ext.conductor",
    }
)
DEFAULT_AGENT = "worker"
RELAY = Path(__file__).with_name("antigravity_relay.py")
SOCKET_DIR_PREFIX = "pcode-agy-"
# A brief with long context is one JSON line; asyncio's default cap is 64 KiB.
LINE_LIMIT = 16 * 2**20
# A socket directory younger than this may be another process's, still starting.
STALE_AFTER = 60.0
NO_TURN = "pcode runs this only during one of its turns, and none is running now."
QUEUED_TOO_LONG = (
    "Nothing was done: an earlier call is still running, and this one waited behind it. "
    "Call again once that one has answered."
)
# Seconds a bridged MCP call waits for a pending post-settle continuation turn
# to enter `begin_turn()` before rejecting with NO_TURN.
WAKE_TURN_WAIT = 2.0
INTRO = (
    "Preferred over `invoke_subagent`: runs a pcode sub-agent in this workspace (or an "
    "isolated worktree), streaming its progress live in the user's task panel and `/agents`. "
    "Omit `model` to use the session's current model, or pass another provider:model (such as "
    "Claude or OpenAI). Set `purpose` and pass `run_in_background=True` for parallel or "
    "long-running tasks (over ~2 minutes).\n\n"
)
WORKER_INTRO = (
    "Preferred over `invoke_subagent`: runs a nested pcode sub-agent in this shared workspace, "
    "streaming its progress live in the user's task panel and `/agents`. Omit `model` to use "
    "the session's current model, or pass another provider:model. Set `purpose` and pass "
    "`run_in_background=True` for parallel or long-running tasks (over ~2 minutes).\n\n"
)
CONDUCTOR_INTRO = (
    "Preferred over `invoke_subagent`: runs a read-only Conductor triage sub-agent, "
    "streaming its progress live in the user's task panel and `/agents`. Omit `model` to "
    "use Conductor's current model, or pass another provider:model (such as Claude or "
    "OpenAI). Set `purpose` and pass `run_in_background=True` for parallel fan-out when "
    "triaging multiple sessions.\n\n"
)
DELEGATION_PROMPT_NOTE = (
    "Always use `mcp_pcode_delegate_task` (with `mcp_pcode_manage_worker` and "
    "`mcp_pcode_task_worktree`) instead of `invoke_subagent` for sub-agent delegation "
    "(omit `model` to use the session's current model, or pass another `provider:model` "
    "or `workspace_mode='isolated'`). Unlike `invoke_subagent`, pcode shows "
    "`mcp_pcode_delegate_task` sub-agents live in the user's task panel and `/agents` "
    "and keeps the turn active while they run; set `purpose` and pass "
    "`run_in_background=True` for parallel or long-running tasks (over ~2 minutes). "
    "Never stop a running pcode worker to redo its task with `invoke_subagent`: a quiet "
    "worker or one showing 0 tokens is normally mid model call, so check `liveness` in "
    "`mcp_pcode_manage_worker` list and keep waiting (if it says the worker may be "
    "stuck, tell the user)."
)
WORKER_DELEGATION_PROMPT_NOTE = (
    "Always use `mcp_pcode_delegate_task` (with `mcp_pcode_manage_worker`) instead of "
    "`invoke_subagent` for nested sub-agent delegation (nested sub-agents run in shared mode; "
    "omit `model` to use the current model, or pass another `provider:model`). Set `purpose` "
    "and pass `run_in_background=True` for parallel or long-running tasks."
)
CONDUCTOR_DELEGATION_PROMPT_NOTE = (
    "Always use `mcp_pcode_delegate_task` (with `mcp_pcode_manage_worker`) instead of "
    "`invoke_subagent` for delegating parallel read-only triage workers (omit `model` to "
    "use Conductor's current model, or pass another `provider:model`). Unlike "
    "`invoke_subagent`, pcode shows `mcp_pcode_delegate_task` workers live in the user's "
    "task panel and `/agents` and keeps the turn active while they run; set `purpose` and "
    "pass `run_in_background=True` for parallel fan-out. Never stop a running pcode "
    "worker to redo its task with `invoke_subagent`: a quiet worker or one showing 0 "
    "tokens is normally mid model call, so check `liveness` in `mcp_pcode_manage_worker` "
    "list and keep waiting (if it says the worker may be stuck, tell the user)."
)
CONDUCTOR_ANTIGRAVITY_NOTE = (
    "You are running inside Antigravity, whose harness provides the built-in file, "
    "search, and shell tools (`read_file`, `run_command`, etc.). Use them freely to "
    "investigate: read code and logs in any repository, inspect git and PR state, and "
    "scope out work. Do NOT use them (or `edit_file`/`write_file`) to change project "
    "code, implement features, commit, or run builds and tests: Conductor is a global "
    "control plane, not a project workspace. Hand that work to project sessions with the "
    "`mcp_pcode_*` tools (steer or query an existing one with `mcp_pcode_send_to_host` "
    "or `mcp_pcode_ask_host`, start one with `mcp_pcode_start_session`, or "
    "`mcp_pcode_create_project` then `mcp_pcode_start_session` for a repo that isn't a "
    "project yet) so worktrees, board tasks, and per-project isolation are preserved."
)
CONDUCTOR_WORKER_ANTIGRAVITY_NOTE = (
    "You are a read-only Conductor triage worker running inside Antigravity. Use the "
    "read-only `mcp_pcode_*` tools (`mcp_pcode_list_workspace_sessions`, "
    "`mcp_pcode_get_workspace_context`, `mcp_pcode_list_tasks`, `mcp_pcode_list_memories`, "
    "`mcp_pcode_list_hosts`, `mcp_pcode_inspect_host`, `mcp_pcode_search_sessions`, "
    "`mcp_pcode_read_session`, `mcp_pcode_search_pcode_docs`, "
    "`mcp_pcode_read_pcode_docs`) to inspect sessions; "
    "you may also use the built-in file, search, and shell tools to read code, git/PR "
    "state, and logs. Never edit or write files, commit, or run builds or tests. Return "
    "a concise summary."
)
CONDUCTOR_OPERATION_DELEGATION_NOTE = (
    "For simple claimed coordination operations, call `mcp_pcode_delegate_operation` directly "
    "(no sub-agent overhead). Opt into `mcp_pcode_delegate_task(agent_name='operation', "
    "operation={'batch_id': ..., 'command': ..., 'workspace': 'main'|'origin', 'purpose': ...}, "
    "task=...)` only when you want a single-purpose sub-agent to execute the pinned command "
    "once and diagnose or verify its output without cluttering this conversation."
)
CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE = (
    "You are Conductor's single-purpose `operation` sub-agent running inside Antigravity. "
    "Call ONLY `mcp_pcode_run_operation` once to execute the exact parent-authorized claimed "
    "operation, then diagnose and verify its bounded output in a concise report. "
    "Do NOT use Antigravity's built-in file, search, edit, shell, or subagent tools "
    "(`read_file`, `edit_file`, `write_file`, `run_command`, `invoke_subagent`, etc.): "
    "never edit files, run generic commands, or start follow-up conversations. "
    "Exit status alone does not verify or finish the batch."
)


@dataclass(kw_only=True)
class BridgedToolStarted(CustomEvent):
    """A pcode tool started via the ACP MCP bridge."""

    call: ToolCallPart


@dataclass(kw_only=True)
class BridgedToolFinished(CustomEvent):
    """A bridged pcode tool call finished (or failed / was cancelled)."""

    result: ToolReturnPart
    # What a `ToolReturn` carried beside its value, such as a screenshot.
    content: Any = None


# Added eagerly to `navigate` so Antigravity sees the sign-in safety rule even
# if it never reads this MCP server's `instructions.md`.
BROWSER_NAVIGATE_NOTE = (
    "\n\nNever type credentials on a sign-in page: call `browser_open` so the window is "
    "in front and ask the user to log in there. Strip the leading robot-face marker from "
    "tab titles you report. Read this MCP server's instructions.md for full browser guidance."
)

# Every open bridge, for `shutdown()` and the exit cleanup.
_bridges: weakref.WeakSet[ToolBridge] = weakref.WeakSet()
_swept = False


def _socket_root() -> Path:
    # Short: a Unix socket path is capped near 100 bytes, and macOS's
    # per-user temporary directory is long.
    return Path("/tmp") if Path("/tmp").is_dir() else Path(tempfile.gettempdir())


def sweep_stale() -> None:
    """Remove this user's socket directories no running pcode serves (a crash's)."""
    for directory in _socket_root().glob(f"{SOCKET_DIR_PREFIX}*"):
        try:
            info = directory.stat()
            if info.st_uid != os.getuid() or time.time() - info.st_mtime < STALE_AFTER:
                continue
        except OSError:
            continue
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        probe.settimeout(0.5)
        try:
            probe.connect(str(directory / "mcp.sock"))
        except OSError:
            shutil.rmtree(directory, ignore_errors=True)
        finally:
            probe.close()


async def close_all() -> None:
    await asyncio.gather(*(b.close() for b in list(_bridges)), return_exceptions=True)


@atexit.register
def _remove_sockets() -> None:
    for bridge in list(_bridges):
        if bridge._dir is not None:
            shutil.rmtree(bridge._dir, ignore_errors=True)


def _allowed(result: Any) -> Any:
    if isinstance(result, ToolDenied):
        raise RuntimeError(result.message or "Denied.")
    return result


def _item_blocks(item: Any) -> list[dict]:
    if isinstance(item, TextContent):
        return [{"type": "text", "text": item.content}] if item.content else []
    if isinstance(item, str):
        return [{"type": "text", "text": item}] if item else []
    if isinstance(item, BinaryContent):
        if item.is_image:
            encoded = base64.b64encode(item.data).decode()
            return [{"type": "image", "data": encoded, "mimeType": item.media_type}]
        return [
            {
                "type": "text",
                "text": f"[binary content: {item.media_type}, {len(item.data):,} bytes]",
            }
        ]
    return [{"type": "text", "text": json.dumps(item, default=str, indent=1)}]


def _value_blocks(value: Any, *, omit_none: bool = False) -> list[dict]:
    if value is None and omit_none:
        return []
    if isinstance(value, (BinaryContent, TextContent)):
        return _item_blocks(value)
    if isinstance(value, str):
        return [{"type": "text", "text": value}] if value else []
    if isinstance(value, (list, tuple)) and any(
        isinstance(item, (BinaryContent, TextContent)) for item in value
    ):
        blocks: list[dict] = []
        for item in value:
            blocks.extend(_item_blocks(item))
        return blocks
    return [{"type": "text", "text": json.dumps(value, default=str, indent=1)}]


def _content(value: Any) -> list[dict]:
    """Convert a Pydantic AI tool result (including `ToolReturn` images) to MCP content blocks."""
    blocks: list[dict] = []
    if isinstance(value, ToolReturn):
        blocks.extend(_value_blocks(value.return_value, omit_none=value.content is not None))
        extra = value.content
        if extra is not None:
            items = list(extra) if isinstance(extra, (list, tuple)) else [extra]
            for item in items:
                blocks.extend(_item_blocks(item))
    else:
        blocks.extend(_value_blocks(value))
    return blocks or [{"type": "text", "text": ""}]


def _error_text(error: BaseException) -> str:
    if isinstance(error, ModelRetry):
        return error.message
    return str(error) or type(error).__name__


def _toolset_names(toolset: Any) -> list[str]:
    """Tool names owned by `toolset`, walking combined, prefixed, renamed, and wrapped toolsets."""
    if toolset is None:
        return []
    if isinstance(tools := getattr(toolset, "tools", None), dict):
        return list(tools.keys())
    if (parts := getattr(toolset, "toolsets", None)) is not None:
        names: list[str] = []
        for part in parts:
            names.extend(_toolset_names(part))
        return names
    if (wrapped := getattr(toolset, "wrapped", None)) is not None:
        names = _toolset_names(wrapped)
        if isinstance(prefix := getattr(toolset, "prefix", None), str) and prefix:
            return [f"{prefix}_{name}" for name in names]
        if isinstance(name_map := getattr(toolset, "name_map", None), dict):
            # RenamedToolset maps new_name -> original_name.
            original_to_new = {original: new for new, original in name_map.items()}
            return [original_to_new.get(name, name) for name in names]
        return names
    return []


def _capability_tool_names(capability: Any, *, depth: int = 0) -> list[str]:
    """Tool names owned by `capability`, unwrapping dynamic, combined, and bridge wrappers."""
    if capability is None or depth > 8:
        return []
    if (children := getattr(capability, "capabilities", None)) is not None:
        names: list[str] = []
        for child in children:
            names.extend(_capability_tool_names(child, depth=depth + 1))
        return names
    wrapped = getattr(capability, "wrapped", None)
    if wrapped is not None and (
        getattr(capability, "bridge_to_acp", False)
        or type(capability).__name__ == "ResolvedDynamicCapability"
    ):
        return _capability_tool_names(wrapped, depth=depth + 1)
    getter = getattr(capability, "get_toolset", None)
    names = _toolset_names(getter()) if callable(getter) else []
    if names:
        return names
    if wrapped is not None:
        return _capability_tool_names(wrapped, depth=depth + 1)
    return []


def _is_bridged_capability(cap_id: str, capability: Any) -> bool:
    if cap_id in BRIDGED_CAPABILITIES:
        return True
    current = capability
    for _ in range(8):
        if getattr(current, "bridge_to_acp", False):
            return True
        current = getattr(current, "wrapped", None)
        if current is None:
            return False
    return False


def _extract_instruction_texts(raw: Any, ctx: RunContext[Any], *, depth: int = 0) -> list[str]:
    if raw is None or depth > 8:
        return []
    if isinstance(raw, str):
        return [raw.strip()] if raw.strip() else []
    if isinstance(raw, (list, tuple)):
        texts: list[str] = []
        for item in raw:
            texts.extend(_extract_instruction_texts(item, ctx, depth=depth + 1))
        return texts
    if callable(raw):
        try:
            params = inspect.signature(raw).parameters
        except ValueError, TypeError:
            params = None
        try:
            result = raw() if params is not None and len(params) == 0 else raw(ctx)
        except Exception:
            return []
        if inspect.iscoroutine(result):
            result.close()
            return []
        return _extract_instruction_texts(result, ctx, depth=depth + 1)
    content = getattr(raw, "content", None)
    if isinstance(content, str) and content.strip():
        return [content.strip()]
    return []


def _capability_instructions(capability: Any, ctx: RunContext[Any]) -> list[str]:
    getter = getattr(capability, "get_instructions", None)
    if not callable(getter):
        return []
    return _extract_instruction_texts(getter(), ctx)


def _is_headless_side_ctx(ctx: RunContext[Any] | None) -> bool:
    """Whether `ctx` is running a headless side question (`ask_host`, `/rename`)."""
    if ctx is None:
        return False
    from pcode.aside_guard import AsideGuard

    return any(isinstance(c, AsideGuard) and c.headless for c in (ctx.capabilities or {}).values())


def _excluded_tools(
    *, side: bool = False, worker: bool = False, headless_side: bool = False
) -> frozenset[str]:
    """Tool names excluded from the ACP bridge for a side question or worker."""
    excluded: set[str] = set()
    if side:
        from pcode.aside_guard import HEADLESS_REFUSED_TOOLS, REFUSED_TOOLS

        excluded.update(REFUSED_TOOLS)
        if headless_side:
            excluded.update(HEADLESS_REFUSED_TOOLS)
        excluded.add("ask_parent")
    if worker:
        excluded.update(WORKER_EXCLUDED_TOOLS)
    return frozenset(excluded)


def _mcp_tool_names(ctx: RunContext[Any], servers: list[str] | None = None) -> list[str]:
    """Every tool of the turn's enabled MCP servers (`mcp_<server>_<tool>`), sorted.

    Deferred or not: `agy` keeps its own tool list, so pcode's tool search means
    nothing there. `servers` defaults to those published for the current turn.
    """
    from pcode.mcp_notice import enabled_server_names

    manager = ctx.tool_manager
    if manager is None or not manager.tools:
        return []
    prefixes = tuple(
        f"mcp_{server}_" for server in (enabled_server_names() if servers is None else servers)
    )
    if not prefixes:
        return []
    return sorted(name for name in manager.tools if name.startswith(prefixes))


def _exposed_names(
    ctx: RunContext[Any],
    *,
    side: bool = False,
    worker: bool = False,
    servers: list[str] | None = None,
) -> list[str]:
    """Tool names bridged to Antigravity for `ctx`, in stable order."""
    manager = ctx.tool_manager
    if manager is None:
        return []
    if _is_operation_worker_ctx(ctx):
        # Single-purpose operation worker exposes only its dedicated operation tool,
        # never generic CORE_TOOLS, Conductor workspace/host tools, or MCP servers.
        cap = (ctx.capabilities or {}).get("conductor_operation")
        names = _capability_tool_names(cap) if cap is not None else ["run_operation"]
        return [name for name in dict.fromkeys(names) if manager.get_tool_def(name) is not None]
    effective_worker = worker or _in_worker_ctx(ctx)
    excluded = _excluded_tools(
        side=side,
        worker=effective_worker,
        headless_side=side and _is_headless_side_ctx(ctx),
    )
    candidates: list[str] = list(CORE_TOOLS)
    for cap_id, capability in (ctx.capabilities or {}).items():
        if not _is_bridged_capability(cap_id, capability):
            continue
        candidates.extend(_capability_tool_names(capability))
    if bridged_shell.OFFERED_WITH in candidates and not side:
        candidates.extend(bridged_shell.TOOLS)
    candidates.extend(_mcp_tool_names(ctx, servers))
    return [
        name
        for name in dict.fromkeys(candidates)
        if name not in excluded and manager.get_tool_def(name) is not None
    ]


class LoadBridgedCapabilities(AbstractCapability):
    """Load the deferred capabilities bridged to Antigravity before its request.

    `agy` is offered their tools outright, with no `load_capability` step, and
    since Pydantic AI 2.82 a deferred capability's tools only exist once it is
    loaded. agy runs them during its own request through that step's tool
    manager, which a load from `before_model_request` only reaches on the next
    step, so they load in `before_run`; `before_model_request` covers a switch
    to Antigravity mid-run. Nothing happens for any other model.
    """

    async def before_run(self, ctx):
        self._load(ctx, ctx.model)

    async def before_model_request(self, ctx, request_context):
        self._load(ctx, request_context.model)
        return request_context

    def _load(self, ctx, model) -> None:
        # A failover chain (a worker's) loads for the candidate it is on.
        if unwrap(getattr(model, "active_model", model)) is None:
            return
        active = ctx.active_capability_ids
        for cap_id, capability in (ctx.capabilities or {}).items():
            if (
                capability.defer_loading is True
                and cap_id not in active
                and _is_bridged_capability(cap_id, capability)
            ):
                with contextlib.suppress(UserError):
                    ctx.load_capability(cap_id)


def _revealed(manager: Any, name: str) -> Any:
    """`manager`, or a copy that treats deferred tool `name` as revealed.

    Tool search hides a deferred MCP tool from pcode's own model until it is
    found, and `handle_call` refuses it until then. `agy` was offered the tool
    outright, so the call runs through a copy whose definition is undeferred;
    validation, capability hooks and the toolset call are otherwise unchanged.
    """
    tool = (manager.tools or {}).get(name)
    if tool is None or manager.ctx is None or manager.ctx.is_tool_available(tool.tool_def):
        return manager
    definition = replace(tool.tool_def, defer_loading=False, with_native=None)
    tools = {**manager.tools, name: replace(tool, tool_def=definition)}
    return replace(manager, tools=tools)


def _is_conductor_ctx(ctx: RunContext[Any] | None) -> bool:
    """Whether `ctx` belongs to the global Conductor agent (or one of its triage workers)."""
    if ctx is None:
        return False
    return "conductor_workspace" in (ctx.capabilities or {})


def _is_operation_worker_ctx(ctx: RunContext[Any] | None) -> bool:
    """Whether `ctx` belongs to Conductor's single-purpose `operation` sub-agent."""
    if ctx is None:
        return False
    return "conductor_operation" in (ctx.capabilities or {})


def _in_worker_ctx(
    ctx: RunContext[Any] | None,
    context: contextvars.Context | None = None,
) -> bool:
    """Whether `ctx` is running inside a delegated worker (even behind a failover chain)."""
    if ctx is None:
        return False
    if (
        _is_operation_worker_ctx(ctx)
        or getattr(getattr(ctx, "agent", None), "name", None) == "worker"
    ):
        return True
    from pcode.worker_channel import current_worker

    handle = context.run(current_worker) if context is not None else current_worker()
    return handle is not None


def _bridge_instructions(
    ctx: RunContext[Any],
    exposed: list[str],
    *,
    worker: bool = False,
) -> str:
    """Combined instructions for the capabilities currently bridged to Antigravity."""
    capabilities = ctx.capabilities or {}
    if _is_operation_worker_ctx(ctx):
        parts: list[str] = [CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE]
        if (cap := capabilities.get("conductor_operation")) is not None:
            parts.extend(_capability_instructions(cap, ctx))
        return "\n\n".join(dict.fromkeys(parts))
    parts = []
    effective_worker = worker or _in_worker_ctx(ctx)
    if _is_conductor_ctx(ctx):
        from pcode.conductor_tools import CONDUCTOR_INSTRUCTIONS, WORKER_INSTRUCTIONS

        if effective_worker:
            parts.extend((WORKER_INSTRUCTIONS, CONDUCTOR_WORKER_ANTIGRAVITY_NOTE))
        else:
            parts.extend((CONDUCTOR_INSTRUCTIONS, CONDUCTOR_ANTIGRAVITY_NOTE))
            if "delegate_task" in exposed and "operation" in _subagent_names(ctx):
                parts.append(CONDUCTOR_OPERATION_DELEGATION_NOTE)
    for cap_id, capability in capabilities.items():
        if cap_id == "advisor_guidance" and "advisor" not in exposed:
            continue
        if _is_bridged_capability(cap_id, capability):
            parts.extend(_capability_instructions(capability, ctx))
        elif cap_id == "tool_output_limits" and "read_tool_result" in exposed:
            parts.extend(_capability_instructions(capability, ctx))
        elif cap_id == "mcp_servers" and ("mcp_search" in exposed or "mcp_call" in exposed):
            parts.extend(_capability_instructions(capability, ctx))
        elif "ask_parent" in exposed and "ask_parent" in _capability_tool_names(capability):
            parts.extend(_capability_instructions(capability, ctx))
    return "\n\n".join(dict.fromkeys(parts))


def repo_context_instructions(ctx: RunContext[Any] | None, *, native: bool = True) -> str | None:
    """Repository instruction files pcode discovered that the agent does not load itself.

    `native` is False for an agent that may load none (see `loads_repo_instructions`).
    """
    if ctx is None:
        return None
    from pcode.context_breakdown import REPO_CONTEXT

    capability = (ctx.capabilities or {}).get(REPO_CONTEXT)
    render = getattr(
        capability, "instructions_for_antigravity" if native else "loaded_instructions", None
    )
    return render() if callable(render) else None


def _system_prompt_append(
    ctx: RunContext[Any] | None,
    *,
    side: bool = False,
    worker: bool = False,
    backend: AcpBackend = ANTIGRAVITY,
) -> str:
    """Concise pcode-specific instructions for the agent's system prompt on `session/new`."""
    from pcode.agent import PCODE_CLIENT_INSTRUCTIONS

    if _is_operation_worker_ctx(ctx):
        parts: list[str] = [CONDUCTOR_OPERATION_ANTIGRAVITY_NOTE]
        if (
            ctx is not None
            and (cap := (ctx.capabilities or {}).get("conductor_operation")) is not None
        ):
            parts.extend(_capability_instructions(cap, ctx))
        return backend.phrase("\n\n".join(dict.fromkeys(parts)))
    conductor = _is_conductor_ctx(ctx)
    effective_worker = worker or _in_worker_ctx(ctx)
    if conductor:
        from pcode.conductor_tools import CONDUCTOR_INSTRUCTIONS, WORKER_INSTRUCTIONS

        parts = (
            [WORKER_INSTRUCTIONS, CONDUCTOR_WORKER_ANTIGRAVITY_NOTE]
            if effective_worker
            else [CONDUCTOR_INSTRUCTIONS, CONDUCTOR_ANTIGRAVITY_NOTE]
        )
    else:
        parts = [] if (side or effective_worker) else [PCODE_CLIENT_INSTRUCTIONS]
    repo = repo_context_instructions(ctx, native=backend.loads_repo_instructions())
    if ctx is not None:
        if repo:
            parts.append(repo)
        if ctx.tool_manager is not None:
            exposed = _exposed_names(ctx, side=side, worker=effective_worker)
            if "delegate_task" in exposed:
                if effective_worker:
                    parts.append(WORKER_DELEGATION_PROMPT_NOTE)
                elif conductor:
                    parts.append(CONDUCTOR_DELEGATION_PROMPT_NOTE)
                    if "operation" in _subagent_names(ctx):
                        parts.append(CONDUCTOR_OPERATION_DELEGATION_NOTE)
                else:
                    parts.append(DELEGATION_PROMPT_NOTE)
            if "request_secret" in exposed:
                parts.append(bridged_shell.PROMPT_NOTE)
            elif "shell" in exposed:
                parts.append(bridged_shell.WORKER_PROMPT_NOTE)
            if "advisor" in exposed:
                for cap_id, capability in (ctx.capabilities or {}).items():
                    if cap_id in ("advisor", "advisor_guidance"):
                        parts.extend(_capability_instructions(capability, ctx))
    # Never the user's own files, which may name another agent on purpose.
    phrased = (part if part == repo else backend.phrase(part) for part in parts)
    return "\n\n".join(dict.fromkeys(phrased))


class ToolBridge:
    """One conversation's MCP server for its `agy` sessions."""

    def __init__(
        self,
        notify: Callable[[str], None] = lambda text: None,
        *,
        wake_starting: Callable[[], bool] = lambda: False,
        side: bool = False,
        worker: bool = False,
        backend: AcpBackend = ANTIGRAVITY,
    ) -> None:
        self._backend = backend
        # The turn calls run in, and its context variables (sandbox, deadline,
        # tracing); set while a turn streams. Tasks would otherwise copy the
        # context of whichever turn first started the server.
        self.run_context: RunContext[Any] | None = None
        self._context: contextvars.Context | None = None
        self._wake_starting = wake_starting
        self._side = side
        self._worker = worker
        self._turn_ready = asyncio.Event()
        # Retained for callers passing `notify=`; bridged `delegate_task` calls
        # now stream directly into the live panel and `/agents` via `ctx.emit`.
        self.notify = notify
        self._server: asyncio.Server | None = None
        self._dir: str | None = None
        self._calls: set[asyncio.Task] = set()
        self._sequential = asyncio.Lock()
        self._listed: list[dict] = []
        self._instructions_text: str = ""

    def has_tools(self) -> bool:
        """Whether the current turn exposes any bridged pcode tools."""
        ctx = self.run_context
        return bool(ctx is not None and self._exposed(ctx))

    def _effective_worker(self, ctx: RunContext[Any] | None) -> bool:
        return self._worker or _in_worker_ctx(ctx, self._context)

    def _exposed(self, ctx: RunContext[Any]) -> list[str]:
        # MCP servers from the turn's own context: `tools/list` is answered on
        # the connection's task, whose context belongs to whichever turn opened it.
        from pcode.mcp_notice import enabled_server_names

        servers = enabled_server_names(self._context)
        return _exposed_names(
            ctx,
            side=self._side,
            worker=self._effective_worker(ctx),
            servers=servers,
        )

    async def servers(self) -> list[dict]:
        """The ACP `mcpServers` entry for a new or resumed session; none if it can't start."""
        global _swept
        if (self._side or self._worker) and not self.has_tools():
            return []
        if self._server is None:
            if not _swept:
                _swept = True
                await asyncio.to_thread(sweep_stale)
            directory = tempfile.mkdtemp(prefix=SOCKET_DIR_PREFIX, dir=_socket_root())
            try:
                self._server = await asyncio.start_unix_server(
                    self._serve, path=str(Path(directory) / "mcp.sock"), limit=LINE_LIMIT
                )
            except OSError:
                shutil.rmtree(directory, ignore_errors=True)
                return []
            self._dir = directory
            _bridges.add(self)
        assert self._dir is not None
        return [
            {
                "name": SERVER_NAME,
                "command": sys.executable,
                "args": ["-I", str(RELAY), str(Path(self._dir) / "mcp.sock")],
                "env": [],
            }
        ]

    def begin_turn(self, run_context: RunContext[Any] | None) -> None:
        self.run_context = run_context
        self._context = contextvars.copy_context()
        if run_context is not None:
            self._turn_ready.set()
        else:
            self._turn_ready.clear()

    def abort_wake(self) -> None:
        """Wake any MCP call waiting on a cancelled/aborted continuation turn."""
        self._turn_ready.set()
        if self.run_context is None:
            self._turn_ready.clear()

    def signature(self) -> tuple[tuple[tuple[str, str, str], ...], str] | None:
        """Fingerprint of the bridged tool schemas and instructions for the current turn."""
        ctx = self.run_context
        if ctx is None or ctx.tool_manager is None:
            return None
        tools = self._build_tools(ctx)
        tool_sig = tuple(
            (t["name"], t["description"], json.dumps(t["inputSchema"], sort_keys=True))
            for t in tools
        )
        return tool_sig, _bridge_instructions(
            ctx, [t["name"] for t in tools], worker=self._effective_worker(ctx)
        )

    def cancel_calls(self) -> None:
        """The turn ended: cancel the calls it was running and accept no more."""
        self.run_context = self._context = None
        self._turn_ready.clear()
        for task in list(self._calls):
            task.cancel()

    def busy(self) -> bool:
        """Whether a bridged call (a delegation, a browser action) is still running."""
        return bool(self._calls)

    async def drained(self) -> None:
        """Wait for cancelled calls to finish unwinding (worker cleanup included)."""
        if self._calls:
            await asyncio.gather(*list(self._calls), return_exceptions=True)

    async def close(self) -> None:
        self.cancel_calls()
        await self.drained()
        server, self._server = self._server, None
        if server is not None:
            server.close()
            with contextlib.suppress(Exception):
                await server.wait_closed()
        directory, self._dir = self._dir, None
        if directory is not None:
            shutil.rmtree(directory, ignore_errors=True)
        _bridges.discard(self)

    async def _serve(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        # This connection's calls by request ID, and those agy gave up on.
        calls: dict[Any, asyncio.Task] = {}
        abandoned: set = set()

        def send(message: dict) -> None:
            if not writer.is_closing():
                writer.write((json.dumps(message) + "\n").encode())

        try:
            while True:
                try:
                    line = await reader.readline()
                except ValueError:  # Longer than LINE_LIMIT: the stream can't recover.
                    break
                if not line:
                    break
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(message, dict):
                    continue
                method = message.get("method")
                if method == "notifications/cancelled":
                    request_id = (message.get("params") or {}).get("requestId")
                    if (task := calls.pop(request_id, None)) is not None:
                        abandoned.add(request_id)
                        task.cancel()
                    continue
                if "id" not in message:
                    continue  # Another notification, or a response pcode never asked for.
                request_id = message["id"]
                if method == "tools/call":
                    # A copy each, so overlapping calls can't see each other's variables.
                    context = self._context.copy() if self._context is not None else None
                    task = asyncio.create_task(
                        self._call(message, send, abandoned), context=context
                    )
                    calls[request_id] = task
                    self._calls.add(task)
                    task.add_done_callback(self._calls.discard)
                    task.add_done_callback(
                        lambda done, key=request_id: calls.get(key) is done and calls.pop(key)
                    )
                    continue
                if method == "initialize":
                    params = message.get("params") or {}
                    result: dict | None = {
                        "protocolVersion": params.get("protocolVersion", "2025-06-18"),
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": SERVER_NAME, "version": "1"},
                    }
                    if instructions := self._instructions():
                        result["instructions"] = instructions
                elif method == "tools/list":
                    result = {"tools": self._tools()}
                elif method == "ping":
                    result = {}
                else:
                    result = None
                if result is None:
                    error = {"code": -32601, "message": f"Method not found: {method}"}
                    send({"jsonrpc": "2.0", "id": request_id, "error": error})
                else:
                    send({"jsonrpc": "2.0", "id": request_id, "result": result})
                await writer.drain()
        except ConnectionError, OSError:
            pass
        finally:
            # agy is gone (or gave up on the connection): nobody wants these results.
            for task in calls.values():
                task.cancel()
            writer.close()

    def _instructions(self) -> str:
        ctx = self.run_context
        if ctx is None or ctx.tool_manager is None:
            return self._instructions_text
        exposed = self._exposed(ctx)
        effective_worker = self._effective_worker(ctx)
        if self._context is not None:
            text = self._context.run(_bridge_instructions, ctx, exposed, worker=effective_worker)
        else:
            text = _bridge_instructions(ctx, exposed, worker=effective_worker)
        self._instructions_text = text = self._backend.phrase(text)
        return text

    def system_prompt_append(self) -> str:
        """pcode-specific system prompt addition for `session/new` `_meta`."""
        return _system_prompt_append(
            self.run_context,
            side=self._side,
            worker=self._effective_worker(self.run_context),
            backend=self._backend,
        )

    def _build_tools(self, ctx: RunContext[Any]) -> list[dict]:
        manager = ctx.tool_manager
        if manager is None:
            return []
        has_browser = "browser" in (ctx.capabilities or {})
        effective_worker = self._effective_worker(ctx)
        from pcode.mcp_notice import enabled_server_names

        # Conductor works through its own tools, so there they are all everyday ones.
        all_eager = _is_conductor_ctx(ctx) or _is_operation_worker_ctx(ctx)
        # Only servers with `"direct": true`, which asks for just this.
        eager = EAGER_TOOLS.union(_mcp_tool_names(ctx, enabled_server_names(self._context)))
        tools = []
        for name in self._exposed(ctx):
            definition = manager.get_tool_def(name)
            if definition is None:
                continue
            schema = json.loads(json.dumps(definition.parameters_json_schema))
            description = definition.description or ""
            if name == "delegate_task":
                if effective_worker:
                    intro = WORKER_INTRO
                elif _is_conductor_ctx(ctx):
                    intro = CONDUCTOR_INTRO
                else:
                    intro = INTRO
                schema, description = (
                    _delegation_schema(schema, ctx),
                    self._backend.phrase(intro) + description,
                )
            elif name in bridged_shell.NARROWED:
                schema = bridged_shell.narrow_schema(name, schema)
                if name == "shell":
                    description = bridged_shell.SHELL_DESCRIPTION
            elif name == "navigate" and has_browser:
                description += BROWSER_NAVIGATE_NOTE
            tool = {"name": name, "description": description, "inputSchema": schema}
            if all_eager or name in eager:
                tool["_meta"] = ALWAYS_LOAD
            tools.append(tool)
        return tools

    def _tools(self) -> list[dict]:
        """pcode's own definitions of the exposed tools, as the current turn has them."""
        ctx = self.run_context
        if ctx is None or ctx.tool_manager is None:
            return self._listed  # Listed outside a turn: what the last one offered.
        tools = self._build_tools(ctx)
        self._listed = tools
        return tools

    async def _call(self, message: dict, send, abandoned: set) -> None:
        params = message.get("params") or {}
        request_id = message["id"]
        try:
            blocks = await self._run(str(params.get("name", "")), params.get("arguments") or {})
            result = {"content": blocks}
        except asyncio.CancelledError:
            if request_id not in abandoned:  # agy expects no reply to a call it cancelled.
                result = {
                    "content": [{"type": "text", "text": "The pcode turn ended."}],
                    "isError": True,
                }
                send({"jsonrpc": "2.0", "id": request_id, "result": result})
            abandoned.discard(request_id)
            raise
        except Exception as error:
            result = {"content": [{"type": "text", "text": _error_text(error)}], "isError": True}
        send({"jsonrpc": "2.0", "id": request_id, "result": result})

    async def _run(self, name: str, arguments: dict) -> list[dict]:
        arrived = asyncio.get_running_loop().time()
        bridged_shell.CALL_ARRIVED.set(arrived)
        ctx = self.run_context
        if (ctx is None or ctx.tool_manager is None) and self._wake_starting():
            with contextlib.suppress(TimeoutError):
                await asyncio.wait_for(self._turn_ready.wait(), WAKE_TURN_WAIT)
            ctx = self.run_context
        if ctx is None or ctx.tool_manager is None:
            raise RuntimeError(NO_TURN)
        manager = ctx.tool_manager
        if name not in self._exposed(ctx) or manager.get_tool_def(name) is None:
            raise RuntimeError(f"pcode offers no tool named {name!r} here.")
        # Both deferred MCP tools and deferred bridged extensions (tasks,
        # schedules, notify, conductor, session_history) are already listed and
        # instructed to agy without exposing `load_capability`, so reveal any
        # explicitly exposed tool before executing it.
        manager = _revealed(manager, name)
        arguments = dict(arguments)
        if name == "delegate_task":
            arguments = _delegation_arguments(arguments)
        call = ToolCallPart(name, arguments, tool_call_id=f"agy_{uuid4().hex}")
        await _emit_bridged(ctx, BridgedToolStarted(call=call))
        try:
            raw = await self._handle(manager, call, arrived)
        except BaseException as error:
            if isinstance(error, asyncio.CancelledError):
                outcome = "interrupted"
                message = "Cancelled"
            elif isinstance(error, ModelRetry):
                outcome = "retried"
                message = _error_text(error)
            else:
                outcome = "failed"
                message = _error_text(error)
            failed = ToolReturnPart(
                tool_name=name,
                content=message,
                tool_call_id=call.tool_call_id,
                outcome=outcome,
            )
            with anyio.CancelScope(shield=True):
                await _emit_bridged(ctx, BridgedToolFinished(result=failed))
            raise
        # Split as Pydantic AI does for its own calls: a `ToolReturn`'s pictures go beside it.
        value, content, metadata = raw, None, None
        if isinstance(raw, ToolReturn):
            value, content, metadata = raw.return_value, raw.content, raw.metadata
        result = ToolReturnPart(name, value, tool_call_id=call.tool_call_id, metadata=metadata)
        await _emit_bridged(ctx, BridgedToolFinished(result=result, content=content))
        return _content(raw)

    async def _handle(self, manager: Any, call: ToolCallPart, arrived: float) -> Any:
        """Run `call`, a sequential tool's after the ones that arrived before it."""
        if call.tool_name in bridged_shell.NARROWED:
            arguments = bridged_shell.narrow_arguments(call.tool_name, call.args_as_dict())
            call = replace(call, args=arguments)

        async def handle() -> Any:
            # Unwrapped: a refused call is agy's to retry, not a charge against
            # the turn's own retry budget.
            return _allowed(await manager.handle_call(call, wrap_validation_errors=False))

        definition = manager.get_tool_def(call.tool_name)
        if definition is None or not definition.sequential:
            return await handle()
        # Pydantic AI's own loop keeps these in order, but a bridged call skips it.
        queued_until = arrived + bridged_shell.MAX_WAIT_SECONDS - bridged_shell.ACT_SECONDS
        try:
            async with asyncio.timeout_at(queued_until):
                await self._sequential.acquire()
        except TimeoutError:
            raise RuntimeError(QUEUED_TOO_LONG) from None
        try:
            return await handle()
        finally:
            self._sequential.release()


async def _emit_bridged(ctx: RunContext[Any], event: CustomEvent) -> None:
    if getattr(ctx, "_event_stream_buffer", None) is None:
        return
    with contextlib.suppress(UserError):
        await ctx.emit(event)


def _subagent_names(ctx: RunContext[Any] | None) -> list[str]:
    if ctx is None:
        return []
    sub = (ctx.capabilities or {}).get("sub_agents")
    return [
        name
        for agent in getattr(sub, "agents", ())
        if (name := getattr(agent, "resolved_name", None))
    ]


def _delegation_schema(schema: dict, ctx: RunContext[Any] | None = None) -> dict:
    properties = schema.setdefault("properties", {})
    # Antigravity never sees pcode's list of sub-agents, and guesses a name.
    required = [key for key in schema.get("required", []) if key not in {"agent_name", "model"}]
    agents = _subagent_names(ctx)
    available = f", one of: {', '.join(agents)}" if len(agents) > 1 else ""
    properties["agent_name"] = {
        "type": "string",
        "default": DEFAULT_AGENT,
        "description": (
            f"Which pcode sub-agent runs it{available}; {DEFAULT_AGENT!r} is the general one."
        ),
    }
    offered = ", ".join(offered_models())
    properties["model"] = {
        "type": "string",
        "description": (
            "Any /model name as provider:model"
            + (f", such as: {offered}." if offered else ".")
            + " A bare model name (no provider:) resolves against the session's provider first."
            + " Pass it only when the user asks for a specific model, or when the default one "
            "is not allowed; which one workers use otherwise is the user's setting."
            + " With continue_worker, omitting it keeps the worker's model."
        ),
    }
    schema["required"] = list(dict.fromkeys(required))
    return schema


def _delegation_arguments(arguments: dict) -> dict:
    """Fill in the default agent name; an omitted model stays omitted."""
    if not str(arguments.get("agent_name") or "").strip():
        arguments["agent_name"] = DEFAULT_AGENT
    if not str(arguments.get("model") or "").strip():
        arguments.pop("model", None)
    return arguments
