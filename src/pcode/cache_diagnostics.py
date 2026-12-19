"""Name what moved the cacheable prefix when a cache collapse fires.

A collapse warning reports only the provider's token verdict, which cannot say
whether the prompt prefix was rewritten or the cache simply expired. This keeps a
small rolling fingerprint of each model request so the next collapse answers that
question partially: unchanged fingerprints leave the cause unknown, and a
changed prefix names the message index that moved.

Fingerprints are content-free by construction: digests, sizes and kinds only,
never prompt text. Prompts carry file contents and command output, so writing them
to a debug file would leak exactly what the rest of pcode refuses to log.
"""

import hashlib
import json
import marshal
import os
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from pydantic_ai.messages import CachePoint

from pcode.diagnostics import versions

HISTORY = 8
"""Requests retained per run. A collapse is diagnosed from the preceding request,
so this only needs enough depth to show the trend that led into it."""

CACHE_SETTINGS = (
    "anthropic_cache",
    "anthropic_cache_instructions",
    "anthropic_cache_tool_definitions",
)


def diagnostics_root() -> Path:
    """`PCODE_CACHE_DIAGNOSTICS` overrides the directory; `off` disables dumps."""
    override = os.environ.get("PCODE_CACHE_DIAGNOSTICS", "").strip()
    if override and override.lower() != "off":
        return Path(override).expanduser()
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "cache-diagnostics"


def enabled() -> bool:
    return os.environ.get("PCODE_CACHE_DIAGNOSTICS", "").strip().lower() != "off"


def _digest(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8", "replace")).hexdigest()[:12]


def _content_text(value) -> str:
    """Render content for hashing, marking cache points so a moved one is visible."""
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if isinstance(value, CachePoint):
        return f"<cache-point:{value.ttl}>"
    if isinstance(value, (list, tuple)):
        return "".join(_content_text(item) for item in value)
    # Binary and multimodal parts have no stable text; size and type still detect
    # a change without pulling the payload into the digest.
    data = getattr(value, "data", None)
    size = len(data) if isinstance(data, (bytes, bytearray)) else ""
    return f"<{type(value).__name__}:{size}>"


def _cache_points(value) -> int:
    if isinstance(value, CachePoint):
        return 1
    if isinstance(value, (list, tuple)):
        return sum(_cache_points(item) for item in value)
    return 0


def _part_key(part) -> tuple[str, str, str, int]:
    content = getattr(part, "content", None)
    if content is None and hasattr(part, "args"):
        # Tool calls carry their payload in `args`; `args_as_json_str` normalizes
        # the dict/str union so an unchanged call hashes identically either way.
        try:
            content = part.args_as_json_str()
        except Exception:
            content = repr(part.args)
    kind = getattr(part, "part_kind", type(part).__name__)
    name = getattr(part, "tool_name", "") or ""
    return kind, name, _content_text(content), _cache_points(content)


@dataclass(frozen=True)
class MessageFingerprint:
    kind: str
    parts: tuple[str, ...]
    chars: int
    digest: str
    cache_points: int

    def moved(self, other: "MessageFingerprint") -> bool:
        return self.kind != other.kind or self.digest != other.digest

    def as_dict(self) -> dict:
        return {
            "kind": self.kind,
            "parts": list(self.parts),
            "chars": self.chars,
            "digest": self.digest,
            "cache_points": self.cache_points,
        }


def _message_key(message):
    return getattr(message, "kind", type(message).__name__), tuple(map(_part_key, message.parts))


def _message_digest(key) -> MessageFingerprint:
    kind, parts = key
    text = "\n".join(f"{k}|{name}|{content}" for k, name, content, _ in parts)
    return MessageFingerprint(
        kind=kind,
        parts=tuple(part[0] for part in parts),
        chars=len(text),
        digest=_digest(text),
        cache_points=sum(part[3] for part in parts),
    )


def fingerprint_message(message) -> MessageFingerprint:
    return _message_digest(_message_key(message))


@dataclass(frozen=True)
class RequestFingerprint:
    step: int
    model: str
    at: float
    instructions: str
    instruction_chars: int
    tools: str
    tool_names: tuple[str, ...]
    settings: dict
    messages: tuple[MessageFingerprint, ...]
    cache_read: int
    cache_write: int
    input_tokens: int

    @property
    def cache_point_indexes(self) -> list[int]:
        return [i for i, message in enumerate(self.messages) if message.cache_points]

    def as_dict(self) -> dict:
        return {
            "step": self.step,
            "model": self.model,
            "at": self.at,
            "instructions": self.instructions,
            "instruction_chars": self.instruction_chars,
            "tools": self.tools,
            "tool_names": list(self.tool_names),
            "settings": self.settings,
            "cache_read": self.cache_read,
            "cache_write": self.cache_write,
            "input_tokens": self.input_tokens,
            "cache_point_indexes": self.cache_point_indexes,
            "messages": [message.as_dict() for message in self.messages],
        }


def _sent_tools(request_context, response) -> list[tuple[Any, str]]:
    """Each tool whose definition the request carries, with how the provider sends it.

    A deferred tool stays in `function_tools` whether or not tool search has revealed
    it, so the list alone cannot see a reveal. Whether a reveal moves the prefix is the
    provider's call: one that withholds hidden schemas (`claude:`) adds the definition
    ahead of every cached message, while native deferral keeps sending it as deferred.
    The model's own `prepare_request` resolves that, exactly as the request did.
    """
    parameters = request_context.model_request_parameters
    model = getattr(request_context, "model", None)
    # The CLI adapter has the actual provider-resolved tools. Its stream and
    # response share one timestamp object. Never use another concurrent call's
    # tools (or even a reconstructed timestamp with the same value).
    prepared = getattr(model, "_pcode_prepared_tools", None)
    if prepared is not None and prepared[0] is response.timestamp:
        return prepared[1]
    if getattr(parameters, "tool_visibility", None) is None and model is not None:
        try:
            _, parameters = model.prepare_request(request_context.model_settings, parameters)
        except Exception:
            parameters = request_context.model_request_parameters
    return resolved_tools(parameters)


def resolved_tools(parameters) -> list[tuple[Any, str]]:
    visibility_of = getattr(parameters, "visibility_of", None)
    sent = []
    for tool in [
        *(getattr(parameters, "function_tools", None) or []),
        *(getattr(parameters, "output_tools", None) or []),
    ]:
        visibility = visibility_of(tool.name) if visibility_of is not None else "visible"
        if visibility in ("visible", "deferred"):
            sent.append((tool, visibility))
    return sent


def schema_key(tools) -> bytes | None:
    # An in-process comparison key only, never persisted or unmarshalled.
    # v2 is value-based (no reference tracking), distinguishes True/1/1.0,
    # and copies schema strings without JSON escaping or sorting.
    try:
        return marshal.dumps(tools, 2)
    except TypeError, ValueError, OverflowError:
        return None


class _LastRequest:
    """Private comparison inputs for one request only. Never part of a dump."""

    def __init__(self):
        self.messages = []
        self.instructions = None
        self.tools = None

    def fingerprints(self, messages):
        updated = []
        for index, message in enumerate(messages):
            key = _message_key(message)
            if index < len(self.messages) and key == self.messages[index][0]:
                updated.append(self.messages[index])
            else:
                updated.append((key, _message_digest(key)))
        self.messages = updated
        return tuple(item[1] for item in updated)


def fingerprint(request_context, response, step: int, *, previous=None) -> RequestFingerprint:
    parameters = request_context.model_request_parameters
    instruction_text = "\n".join(
        _content_text(getattr(part, "content", None))
        for part in (getattr(parameters, "instruction_parts", None) or [])
    )
    previous = previous or _LastRequest()
    if previous.instructions is None or previous.instructions[0] != instruction_text:
        previous.instructions = instruction_text, _digest(instruction_text)
    sent = _sent_tools(request_context, response)
    # Definitions reach the provider in list order: a reordered toolset invalidates
    # the cached block just as an edited schema does, so order stays in the digest.
    tools = [
        (t.name, visibility, t.description or "", t.parameters_json_schema)
        for t, visibility in sent
    ]
    key = schema_key(tools)
    if key is None or previous.tools is None or key != previous.tools[0]:
        tool_text = "\n".join(
            f"{name}|{visibility}|{description}|{json.dumps(schema, sort_keys=True, default=str)}"
            for name, visibility, description, schema in tools
        )
        previous.tools = key, _digest(tool_text)
    settings = request_context.model_settings or {}
    usage = response.usage
    return RequestFingerprint(
        step=step,
        model="/".join(part for part in (response.provider_name, response.model_name) if part),
        at=time.time(),
        instructions=previous.instructions[1],
        instruction_chars=len(instruction_text),
        tools=previous.tools[1],
        tool_names=tuple(tool.name for tool, _ in sent),
        settings={key: settings[key] for key in CACHE_SETTINGS if key in settings},
        messages=previous.fingerprints(request_context.messages),
        cache_read=usage.cache_read_tokens,
        cache_write=usage.cache_write_tokens,
        input_tokens=usage.input_tokens,
    )


def divergence(previous: RequestFingerprint, current: RequestFingerprint) -> str:
    """Describe the first prefix change, or report the prefix as intact.

    Order matters: instructions and tool definitions sit ahead of every message, so
    a change there explains a collapse that a message-level diff would misattribute.

    Read this line and the dumped fingerprints before theorizing about Harness's
    own warning text. It only warns within the provider's cache retention window
    (or when the provider publishes none); a collapse after the window elapsed is
    an expiry and never warns. Its ``model request N`` is per-run, not per-session.
    """
    if previous.instructions != current.instructions:
        return (
            "Instructions changed "
            f"({previous.instruction_chars} -> {current.instruction_chars} chars): "
            "request prefix differs."
        )
    if previous.tools != current.tools:
        added = [name for name in current.tool_names if name not in previous.tool_names]
        removed = [name for name in previous.tool_names if name not in current.tool_names]
        detail = ", ".join(
            part
            for part in (
                f"added {', '.join(added)}" if added else "",
                f"removed {', '.join(removed)}" if removed else "",
            )
            if part
        )
        return "Tool definitions changed" + (
            f" ({detail})." if detail else " (same names, edited schema or order)."
        )
    if previous.settings != current.settings:
        return f"Cache settings changed ({previous.settings} -> {current.settings})."
    shared = min(len(previous.messages), len(current.messages))
    for index in range(shared):
        before, after = previous.messages[index], current.messages[index]
        if before.moved(after):
            return (
                f"Message {index} of {len(previous.messages)} changed "
                f"(kind {before.kind} -> {after.kind}, {before.chars} -> {after.chars} chars, "
                f"cache points {before.cache_points} -> {after.cache_points}). "
                f"{len(previous.messages) - index} prior message(s) from that index."
            )
    if len(current.messages) < len(previous.messages):
        return (
            f"History shrank from {len(previous.messages)} to {len(current.messages)} "
            "messages: the tail was dropped or rewritten by a capability."
        )
    appended = len(current.messages) - len(previous.messages)
    points = (
        f" Cache points moved {previous.cache_point_indexes} -> {current.cache_point_indexes}."
        if previous.cache_point_indexes != current.cache_point_indexes
        else ""
    )
    gap = current.at - previous.at
    return (
        f"Request fingerprints unchanged; {appended} messages appended (~{gap:.0f}s gap), "
        f"cause unknown.{points}"
    )


@dataclass
class CacheDiagnostics:
    """Per-run rolling fingerprints, written out only when a collapse fires."""

    records: deque = field(default_factory=lambda: deque(maxlen=HISTORY))
    step: int = 0
    _previous: _LastRequest = field(
        default_factory=_LastRequest, init=False, repr=False, compare=False
    )

    def record(self, request_context, response) -> RequestFingerprint:
        # Count separately from the window: the deque is bounded, so its length
        # stops growing and would repeat step numbers for exactly the long runs
        # a collapse is most likely to show up in.
        self.step += 1
        current = fingerprint(request_context, response, step=self.step, previous=self._previous)
        self.records.append(current)
        return current

    def summary(self) -> str:
        if len(self.records) < 2:
            return ""
        return divergence(self.records[-2], self.records[-1])

    def dump(self) -> Path | None:
        """Write the rolling window; return the path, or None when unavailable."""
        if not enabled() or not self.records:
            return None
        current = self.records[-1]
        root = diagnostics_root()
        stamp = time.strftime("%Y%m%dT%H%M%S", time.gmtime(current.at))
        # Two runs in one process can collapse in the same second at the same step,
        # so the obvious name is not unique. Overwriting would discard the only
        # record of the earlier collapse.
        base = f"{stamp}-{os.getpid()}-step{current.step}"
        path = root / f"{base}.json"
        for attempt in range(1, 100):
            if not path.exists():
                break
            path = root / f"{base}-{attempt}.json"
        payload = {
            "versions": versions(),
            "model": current.model,
            "summary": self.summary(),
            "requests": [record.as_dict() for record in self.records],
        }
        try:
            root.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        except OSError:
            # A diagnostic must never take down the run that produced it.
            return None
        return path
