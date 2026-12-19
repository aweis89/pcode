"""History bookkeeping: normalizing, hashing and replaying Anthropic messages."""

import base64
import hashlib
import io
import json
from collections.abc import Collection
from typing import Any

_SEED = "pcode-claude-1"

REPLAY_INTRO = (
    "This conversation began outside the current session, so its earlier messages are "
    "replayed below as a transcript. Treat them as having happened here and continue "
    "from the final message.\n\n"
)


def _clean(value: Any) -> Any:
    """Drop cache markers and make binary sources plain base64 JSON.

    The CLI places its own cache markers, and they never change content.
    Pydantic AI maps image and PDF bytes to `io.BytesIO`, which the Anthropic
    SDK encodes on send; the CLI takes JSON, and hashing needs stable values.
    """
    if isinstance(value, io.BytesIO):
        return base64.b64encode(value.getvalue()).decode("ascii")
    if isinstance(value, dict):
        return {k: _clean(v) for k, v in value.items() if k != "cache_control"}
    if isinstance(value, list):
        return [_clean(v) for v in value]
    return value


def _blocks(message: dict) -> list[dict]:
    content = message.get("content")
    if isinstance(content, str):
        return [{"type": "text", "text": content}] if content else []
    return list(content or [])


def normalize(messages: list[dict]) -> list[dict]:
    """Anthropic messages without cache markers, consecutive same-role turns merged.

    Pydantic AI leaves an appended reminder as its own user message; the API
    merges consecutive turns anyway, and one user turn is one CLI input.
    """
    return _clean(_merge(messages))


def _merge(messages: list[dict]) -> list[dict]:
    merged: list[dict] = []
    for message in messages:
        if merged and merged[-1]["role"] == message["role"]:
            merged[-1]["content"].extend(_blocks(message))
        else:
            merged.append({"role": message["role"], "content": _blocks(message)})
    return merged


def _digest(previous: str, message: dict) -> str:
    text = json.dumps(message, sort_keys=True, separators=(",", ":"), default=str)
    return hashlib.sha256(f"{previous}\n{text}".encode()).hexdigest()


def lineage(messages: list[dict]) -> list[str]:
    """One hash per message, each covering the whole history up to it."""
    chain, previous = [], _SEED
    for message in messages:
        previous = _digest(previous, message)
        chain.append(previous)
    return chain


def _same_wire(value, clean) -> bool:
    """Match only plain JSON, without coercing True, 1 and 1.0 or signed zero.

    The mapper builds fresh containers, and tool arguments may change in
    place. Re-clean binary or exotic objects rather than guess their encoding.
    """
    cls = type(value)
    if cls is not type(clean):
        return False
    if cls is dict:
        if len(value) - ("cache_control" in value) != len(clean):
            return False
        keys = iter(clean)
        for k, v in value.items():
            if k != "cache_control" and (
                type(k) is not str or k != next(keys) or not _same_wire(v, clean[k])
            ):
                return False
        return True
    if cls is list:
        return len(value) == len(clean) and all(
            _same_wire(v, c) for v, c in zip(value, clean, strict=True)
        )
    if cls is float:
        return repr(value) == repr(clean)
    return cls in (str, int, bool, type(None)) and value == clean


class Lineage:
    """One model's last mapped prefix. The pool reads these blocks, never edits them."""

    def __init__(self):
        self._last: tuple[list[dict], list[str]] = ([], [])

    def prepare(self, mapped: list[dict]) -> tuple[list[dict], list[str]]:
        # Merge before comparing: a new reminder may extend the previous last
        # message. Never trust run IDs, lengths or a matching tail after a fork.
        last, hashes = self._last
        messages, chain = [], []
        previous = _SEED
        for i, message in enumerate(_merge(mapped)):
            # A binary block has to be re-encoded, but if its digest still
            # matches we can resume reuse immediately after it.
            if (
                i < len(hashes)
                and (not i or hashes[i - 1] == previous)
                and _same_wire(message, last[i])
            ):
                clean, previous = last[i], hashes[i]
            else:
                clean = _clean(message)
                previous = _digest(previous, clean)
            messages.append(clean)
            chain.append(previous)
        self._last = messages.copy(), chain.copy()
        return messages, chain


def _tool_use_ids(message: dict) -> tuple[str, ...]:
    return tuple(b["id"] for b in _blocks(message) if b.get("type") == "tool_use")


def _result_ids(message: dict) -> set[str]:
    return {b["tool_use_id"] for b in _blocks(message) if b.get("type") == "tool_result"}


def _result_text(block: dict) -> str:
    content = block.get("content")
    if isinstance(content, str):
        return content
    return "\n".join(_render_block(item) for item in content or [])


def _render_block(
    block: dict,
    *,
    tool_prefix: str = "",
    excluded_tools: frozenset[str] = frozenset(),
) -> str:
    kind = block.get("type")
    if kind == "text":
        return block.get("text", "")
    if kind == "tool_use":
        name = str(block.get("name") or "")
        if tool_prefix and name and not name.startswith(tool_prefix) and name not in excluded_tools:
            name = f"{tool_prefix}{name}"
        arguments = json.dumps(block.get("input"), ensure_ascii=False, default=str)
        return f"[Called tool {name} (id {block.get('id')}) with {arguments}]"
    if kind == "tool_result":
        status = " (error)" if block.get("is_error") else ""
        return f"[Result of tool call {block.get('tool_use_id')}{status}]\n{_result_text(block)}"
    if kind in ("thinking", "redacted_thinking"):
        return ""
    if kind == "server_tool_use":
        arguments = json.dumps(block.get("input"), ensure_ascii=False, default=str)
        return f"[Ran {block.get('name')} (id {block.get('id')}) with {arguments}]"
    if kind in ("web_search_tool_result", "web_fetch_tool_result"):
        return f"[Result of {block.get('tool_use_id')}]\n{_web_result_text(block.get('content'))}"
    return f"[{kind or 'content'} omitted]"


def _web_result_text(content: Any) -> str:
    """A web search's hits or a fetched page, as `web.result_block` shaped them."""
    if isinstance(content, list):
        hits = [item for item in content if isinstance(item, dict)]
        lines = [f"{h.get('title') or h['url']}: {h['url']}" for h in hits if h.get("url")]
        summary = next((hit["summary"] for hit in hits if hit.get("summary")), "")
        return "\n\n".join(filter(None, ("\n".join(lines), summary)))
    if not isinstance(content, dict):
        return ""
    if "error_code" in content:
        return f"(error: {content.get('message') or content['error_code']})"
    document = content.get("content")
    source = document.get("source") if isinstance(document, dict) else None
    return str(source.get("data", "")) if isinstance(source, dict) else ""


def replay(
    messages: list[dict],
    open_tool_ids: tuple[str, ...] = (),
    *,
    tool_prefix: str = "",
    excluded_tools: Collection[str] = (),
) -> list[dict]:
    """One user turn carrying `messages`, for a CLI transcript that lacks them.

    Results for the tool calls the transcript ends on (`open_tool_ids`) stay
    structured, since the API requires them; everything else becomes text.
    Images and documents from the final message are still attached.
    Pass `tool_prefix` (e.g. `mcp__pcode__`) so replayed pcode tool calls show
    the CLI's wire names rather than bare names that would induce stray calls.
    """
    excluded = frozenset(excluded_tools)
    first = _blocks(messages[0]) if messages else []
    head = [
        b for b in first if b.get("type") == "tool_result" and b["tool_use_id"] in open_tool_ids
    ]
    answered = {b["tool_use_id"] for b in head}
    head += [
        {
            "type": "tool_result",
            "tool_use_id": i,
            "content": "[No result recorded]",
            "is_error": True,
        }
        for i in open_tool_ids
        if i not in answered
    ]
    rest = [
        {"role": messages[0]["role"], "content": [b for b in first if b not in head]},
        *messages[1:],
    ]
    turns = []
    for message in rest:
        text = "\n".join(
            filter(
                None,
                (
                    _render_block(b, tool_prefix=tool_prefix, excluded_tools=excluded)
                    for b in _blocks(message)
                ),
            )
        )
        if text:
            turns.append(f"[{message['role'].title()}]\n{text}")
    attached = [b for b in _blocks(messages[-1]) if b.get("type") in ("image", "document")]
    body = "\n\n".join(turns)
    text = f"{REPLAY_INTRO}<conversation>\n{body}\n</conversation>" if turns else ""
    return head + ([{"type": "text", "text": text}] if text else []) + attached


def _mcp_content(block: dict) -> list[dict]:
    """An Anthropic tool_result's content as MCP content blocks."""
    content = block.get("content")
    if isinstance(content, str):
        return [{"type": "text", "text": content}] if content else []
    items = []
    for item in content or []:
        source = item.get("source") or {}
        if item.get("type") == "text":
            items.append({"type": "text", "text": item.get("text", "")})
        elif item.get("type") == "image" and source.get("type") == "base64":
            items.append(
                {"type": "image", "data": source["data"], "mimeType": source["media_type"]}
            )
        else:
            items.append({"type": "text", "text": _render_block(item)})
    return items
