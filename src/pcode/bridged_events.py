"""Showing the pcode tools an own-loop CLI calls (`antigravity:`, `grok:`) as ordinary calls.

Such a call is reported twice. `ToolBridge` runs it and emits `BridgedToolStarted` and
`BridgedToolFinished`, with the tool's real name, arguments, call ID and result. The CLI
reports it too, as an `mcp_pcode_*` native tool with an ID of its own. Everything else
that names the call (an `ask_user` question, command output, a spilled result, a worker)
uses the bridge's ID, so the bridge's report is the one shown, and `BridgedCalls` tells
when the CLI's is its duplicate.

The bridge's events come first even where nothing interleaves them live: Pydantic AI
drains them before each model event, and the CLI's result starts a new part, so the end
of the part before it always comes in between.
"""

from __future__ import annotations

import contextlib
import json

from pydantic_ai.messages import (
    NativeToolCallPart,
    NativeToolReturnPart,
    ToolCallPart,
    ToolReturnPart,
)

from pcode.models import OWN_LOOP_PROVIDERS
from pcode.tool_display import unwrap_antigravity_bridge_name

# The tool `agy` calls an MCP server's through, unless the server marks it `alwaysLoad`.
MCP_WRAPPER = "call_mcp_tool"


def unwrapped_call(update: dict) -> dict:
    """`update` naming the pcode tool it calls, when that is through `agy`'s own wrapper.

    Only the tools pcode marks `alwaysLoad` are called by name (see `antigravity_tools`).
    """
    raw = update.get("rawInput")
    if not isinstance(raw, dict):
        return update
    args = {key[:1].lower() + key[1:]: value for key, value in raw.items()}
    tool = args.get("toolName")
    if args.get("serverName") != "pcode" or not isinstance(tool, str) or not tool:
        return update
    inner = args.get("arguments")
    if isinstance(inner, str):
        with contextlib.suppress(ValueError):
            inner = json.loads(inner)
    return {
        **update,
        "name": f"mcp_pcode_{tool}",
        "rawInput": inner if isinstance(inner, dict) else {},
    }


def bridged_name(part: NativeToolCallPart | NativeToolReturnPart) -> str:
    """The pcode tool a CLI's own report of a call names, or "" when it isn't one."""
    if part.provider_name not in OWN_LOOP_PROVIDERS:
        return ""
    name, bridged = unwrap_antigravity_bridge_name(part.tool_name)
    return name if bridged else ""


class BridgedCalls:
    """One run's bridged calls, to tell which of the CLI's own reports repeat them.

    The CLI passes no ID of its own to the bridge, so each of its reports claims one of the
    bridge's calls of that tool. One left without is a call the bridge never ran (the CLI
    refused it, or it named no tool pcode offers), and is the only sign of it there is.
    """

    def __init__(self) -> None:
        # Unclaimed calls by ID, oldest first: the tool, and whether it succeeded once settled.
        self._unclaimed: dict[str, tuple[str, bool | None]] = {}

    def started(self, call: ToolCallPart) -> None:
        self._unclaimed[call.tool_call_id] = (call.tool_name, None)

    def finished(self, result: ToolReturnPart) -> None:
        if result.tool_call_id in self._unclaimed:
            settled = (result.tool_name, result.outcome == "success")
            self._unclaimed[result.tool_call_id] = settled

    def repeats(self, part: NativeToolReturnPart) -> bool:
        """Whether the bridge reports the call `part` settles; each of its calls pairs once."""
        name, succeeded = bridged_name(part), part.outcome == "success"
        # The CLI's time limit can end a call the bridge is still running, or had just
        # finished, so one that ended the same way is only the likeliest.
        for outcome in (succeeded, None, not succeeded):
            for call_id, call in self._unclaimed.items():
                if call == (name, outcome):
                    del self._unclaimed[call_id]
                    return True
        return False
