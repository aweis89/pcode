"""Asking the user before a call to a server with `"approve": true`."""

from __future__ import annotations

import asyncio
import json
from collections.abc import Awaitable, Callable
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from pcode.mcp_proxy import CachedTool

PROMPT_TIMEOUT = 120
MAX_SHOWN = 8_000


def reads_only(tool: CachedTool) -> bool:
    """Whether the server says so. Its word is all there is; silence means it may write."""
    annotations = (tool.metadata or {}).get("annotations")
    return isinstance(annotations, dict) and annotations.get("readOnlyHint") is True


def _visible(text: str) -> str:
    """Characters that could disguise the request (bidi marks, escapes) spelled out."""
    return "".join(
        c if c.isprintable() or c == "\n" else c.encode("unicode_escape").decode() for c in text
    )


def describe(tool: str, args: dict[str, Any]) -> str:
    shown = _visible(json.dumps(args, indent=2, ensure_ascii=False, default=str))
    if len(shown) > MAX_SHOWN:
        hidden = len(shown) - MAX_SHOWN
        shown = f"{shown[:MAX_SHOWN]}\n… {hidden:,} MORE CHARACTERS NOT SHOWN"
    return f"The agent wants to call {json.dumps(tool)} with:\n{shown}"


async def approve(
    server: str,
    tool: CachedTool,
    args: dict[str, Any],
    ask: Callable[[str, str], Awaitable[str]] | None,
    turn: asyncio.Lock,
) -> None:
    """Return if the call may go ahead; otherwise tell the model that it was not made."""
    if reads_only(tool):
        return
    from pydantic_ai.exceptions import ToolFailed

    answer = "unavailable"
    if ask is not None:
        async with turn:
            try:
                async with asyncio.timeout(PROMPT_TIMEOUT):
                    answer = await ask(server, describe(tool.name, args))
            except TimeoutError:
                answer = "timeout"
            except ConnectionError:
                answer = "disconnected"
    if answer == "accept":
        return
    reason = {
        "decline": "the user declined it",
        "cancel": "the user dismissed the approval prompt",
        "timeout": "nobody answered the approval prompt",
        "disconnected": "the user's client disconnected",
    }.get(answer, "it needs the user's approval and nobody can be asked here")
    raise ToolFailed(
        f"The call to {server}/{tool.name} was not made: {reason}. "
        "Do not retry it or do the same another way unless the user asks."
    )
