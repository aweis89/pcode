"""Configure Harness's production-time tool reduction, independently of compaction."""

import os
from dataclasses import replace
from datetime import timedelta
from pathlib import Path

from pydantic_ai.messages import ToolReturn
from pydantic_ai_harness.tool_output_limits import (
    Band,
    LocalFileOverflowStore,
    Spill,
    ToolOutputLimits,
    Truncate,
    TruncationStrategy,
    indented_json,
)

from pcode.images import has_files
from pcode.preferences import SETTINGS, load_preferences
from pcode.shell import REDUCED_SHELL_OUTPUT, split_envelope

# Tools that bound and page their own output (result limits, character offsets).
# Their JSON keeps a turn's text on one line, so a spill would only be read back
# by byte range, a worse pager than their own and an extra hop.
# Exempt means not truncated either: their own caps (read_session's max_chars,
# search_sessions' limit) are all that bound them.
SELF_PAGING_TOOLS = ("search_sessions", "read_session")

# mcp_search keeps its reply short itself, but never cuts the best match's schema.
# Real ones reach 30,000 characters, so only an absurd one is reduced.
MCP_SEARCH_THRESHOLD = 60_000

# Tools whose result is a command's output above a job's control envelope.
# Jobs already cut it to the last `jobs.OUTPUT_TAIL_BYTES` of the log, so an
# oversized one is a few thousand characters over: its preview fills the limit
# rather than dropping most of what would have fit. A `!command` shares the
# `shell` band without that cut, so only the limit bounds its preview.
JOB_OUTPUT_TOOLS = ("shell", "wait_for_job", "job_output")
# Left out of that preview for the spill's own header and elision marker.
SPILL_NOTICE_CHARS = 500

# How much of a file `read_file` returns at once when nothing smaller applies:
# the figure Harness's `Coder` uses.
MAX_READ_CHARS = 50_000
# A smaller window could not hold the header, the notice and one longest line,
# and `read_file` would tell the model to skip lines it could have been shown.
MIN_READ_CHARS = 4_000


def tool_results_path() -> Path:
    """Stable across workspaces and restarts so saved spill handles remain readable."""
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "tool-results"


class CodingToolOutputLimits(ToolOutputLimits):
    """Keep a job's control envelope outside the reduction budget.

    The envelope is how the model reaches a command that is still running. It
    is a few short lines and must never be the part that gets spilled to a file.
    """

    def get_instructions(self):
        # Harness's tool descriptions cover the arguments; this says when to use them.
        return (
            "Large tool results may be stored with a handle. Read only the slices needed "
            "with read_tool_result, or find lines with grep_tool_result. For a single long "
            "line (minified JSON), read_tool_result with unit='bytes' pages through it."
        )

    async def after_tool_execute(self, ctx, *, call, tool_def, args, result):
        if has_files(result):
            # Reduction measures serialized text. A file serialized is base64: past
            # the threshold it would be spilled or cut, and the model would get a
            # preview of the encoding instead of the picture. So only the text
            # beside the files is reduced, as one block, and the files ride along.
            value = result.return_value if isinstance(result, ToolReturn) else result
            items = list(value) if isinstance(value, (list, tuple)) else [value]
            text = "".join(item for item in items if isinstance(item, str))
            if not text:
                return result
            reduced = await super().after_tool_execute(
                ctx, call=call, tool_def=tool_def, args=args, result=text
            )
            if reduced == text:
                return result
            value = reduced.return_value if isinstance(reduced, ToolReturn) else reduced
            kept = [value, *(item for item in items if not isinstance(item, str))]
            return replace(result, return_value=kept) if isinstance(result, ToolReturn) else kept
        split = (
            split_envelope(result)
            if isinstance(result, str) and call.tool_name in JOB_OUTPUT_TOOLS
            else None
        )
        if split is None:
            return await super().after_tool_execute(
                ctx, call=call, tool_def=tool_def, args=args, result=result
            )
        output, envelope = split
        reduced = await super().after_tool_execute(
            ctx, call=call, tool_def=tool_def, args=args, result=output
        )
        if reduced == output:
            return result
        value = reduced.return_value if isinstance(reduced, ToolReturn) else reduced
        # The marker tells the reader the body was reduced, not cut by the command.
        value = f"{REDUCED_SHELL_OUTPUT}\n{value}\n{envelope}"
        return replace(reduced, return_value=value) if isinstance(reduced, ToolReturn) else value


def _setting(preferences: dict[str, str], suffix: str) -> str:
    key = f"tool_output_{suffix}"
    result = preferences.get(key, SETTINGS[key].default)
    assert result is not None
    return result


def inline_result_limit() -> int | None:
    """Characters a tool result may have before it is reduced; `None` when reduction is off."""
    preferences = load_preferences()
    if _setting(preferences, "mode") == "off":
        return None
    return int(_setting(preferences, "threshold"))


def read_file_limit() -> int:
    """Characters one `read_file` may return: whole lines that stay under the output limit.

    A read over the limit would be stored and shown as a short preview, though
    the file is already on disk to page through by `offset`.
    """
    limit = inline_result_limit()
    if limit is None:
        return MAX_READ_CHARS
    # A result of exactly the limit is already reduced.
    return min(MAX_READ_CHARS, max(MIN_READ_CHARS, limit - 1))


def create_tool_output_limits() -> ToolOutputLimits:
    """Snapshot saved settings; all reduction and retrieval behavior stays upstream."""
    preferences = load_preferences()

    def value(suffix: str) -> str:
        return _setting(preferences, suffix)

    mode = value("mode")
    threshold = int(value("threshold"))
    truncate = Truncate(
        max_chars=int(value("max_chars")),
        strategy=TruncationStrategy(value("strategy")),
    )
    preview = int(value("preview_chars"))
    action = Spill(preview_chars=preview, then=truncate) if mode == "spill" else truncate
    per_tool: dict[str, list[Band]] = {name: [] for name in SELF_PAGING_TOOLS}
    if mode != "off":
        over = max(threshold, MCP_SEARCH_THRESHOLD)
        per_tool["mcp_search"] = [Band(over=over, action=action)]
    # A preview size the user chose holds for every tool.
    if mode == "spill" and "tool_output_preview_chars" not in preferences:
        job_preview = max(preview, threshold - SPILL_NOTICE_CHARS)
        band = Band(over=threshold, action=Spill(preview_chars=job_preview, then=truncate))
        per_tool |= {name: [band] for name in JOB_OUTPUT_TOOLS}
    retention = int(value("retention_hours"))
    return CodingToolOutputLimits(
        bands=[] if mode == "off" else [Band(over=threshold, action=action)],
        per_tool=per_tool,
        store=LocalFileOverflowStore(
            base_dir=tool_results_path(),
            cleanup_after=timedelta(hours=retention) if retention else None,
        ),
        # Structured results (e.g. MCP) need real lines for useful read-back paging.
        serializer=indented_json,
        # Keep read_tool_result even when reduction is off or truncate-only:
        # resumed history can still contain handles produced in spill mode.
    )
