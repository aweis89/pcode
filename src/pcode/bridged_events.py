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

from collections import Counter

from pydantic_ai.messages import (
    NativeToolCallPart,
    NativeToolReturnPart,
    ToolCallPart,
    ToolReturnPart,
)

from pcode.models import OWN_LOOP_PROVIDERS
from pcode.tool_display import unwrap_antigravity_bridge_name


def bridged_name(part: NativeToolCallPart | NativeToolReturnPart) -> str:
    """The pcode tool a CLI's own report of a call names, or "" when it isn't one."""
    if part.provider_name not in OWN_LOOP_PROVIDERS:
        return ""
    name, bridged = unwrap_antigravity_bridge_name(part.tool_name)
    return name if bridged else ""


class BridgedCalls:
    """One run's bridged calls, to tell which of the CLI's own reports repeat them.

    The CLI passes no ID of its own to the bridge, so reports pair up by tool and outcome.
    One left without a pair is a call the bridge never ran (the CLI refused it, or it named
    no tool pcode offers), and is the only sign of it there is.
    """

    def __init__(self) -> None:
        self._running: dict[str, str] = {}
        self._settled: Counter[tuple[str, bool]] = Counter()

    def started(self, call: ToolCallPart) -> None:
        self._running[call.tool_call_id] = call.tool_name

    def finished(self, result: ToolReturnPart) -> None:
        self._running.pop(result.tool_call_id, None)
        self._settled[result.tool_name, result.outcome == "success"] += 1

    def repeats(self, part: NativeToolReturnPart) -> bool:
        """Whether the bridge reports the call `part` settles; each of its calls pairs once."""
        name = bridged_name(part)
        key = (name, part.outcome == "success")
        if self._settled[key]:
            self._settled[key] -= 1
            return True
        # The CLI gave up on it (its time limit) before the bridge had finished unwinding.
        return name in self._running.values()
