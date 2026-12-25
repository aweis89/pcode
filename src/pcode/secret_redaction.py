"""Keep the values of shared secrets out of tool results and model requests.

See `pcode.session_secrets`. Two layers: tool results are cleaned before anything
stores or shows them, and each outgoing request is checked again, which covers text
that never was a tool result (a `!command`, a message the user typed).
"""

from __future__ import annotations

from contextlib import suppress
from dataclasses import fields, is_dataclass, replace
from typing import Any

from pydantic import BaseModel
from pydantic_ai.capabilities import AbstractCapability, CapabilityOrdering
from pydantic_ai.messages import (
    ModelMessage,
    ModelRequest,
    TextPart,
    ToolCallPart,
    ToolReturn,
)

from pcode.session_secrets import STORE


def redact_value(value: Any) -> Any:
    """`value` with every string in it redacted; the same object when nothing changed."""
    if isinstance(value, str):
        text = STORE.redact(value)
        return value if text == value else text
    if isinstance(value, dict):
        items = {redact_value(key): redact_value(item) for key, item in value.items()}
        same = all(a is b and value[a] is items[b] for a, b in zip(value, items, strict=False))
        return value if same and len(items) == len(value) else items
    if type(value) in (list, tuple):
        done = [redact_value(item) for item in value]
        same = all(a is b for a, b in zip(value, done, strict=True))
        return value if same else type(value)(done)
    if isinstance(value, ToolReturn):
        return _replace(value, ("return_value", "content", "metadata"))
    if isinstance(value, BaseModel):
        changed = {
            name: new
            for name in type(value).model_fields
            if (new := redact_value(old := getattr(value, name))) is not old
        }
        return value.model_copy(update=changed) if changed else value
    if is_dataclass(value) and not isinstance(value, type):
        return _replace(value, [field.name for field in fields(value) if field.init])
    return value


def _replace(value: Any, names) -> Any:
    changed = {
        name: new for name in names if (new := redact_value(old := getattr(value, name))) is not old
    }
    return replace(value, **changed) if changed else value


def redact_messages(messages: list[ModelMessage]) -> list[ModelMessage]:
    """The history without shared values; the same list when it holds none."""
    done = [_message(message) for message in messages]
    return messages if all(a is b for a, b in zip(messages, done, strict=True)) else done


def _message(message: ModelMessage) -> ModelMessage:
    parts = [_part(part) for part in message.parts]
    changed: dict[str, Any] = {}
    if any(a is not b for a, b in zip(message.parts, parts, strict=True)):
        changed["parts"] = parts
    if isinstance(message, ModelRequest) and message.instructions:
        instructions = STORE.redact(message.instructions)
        if instructions != message.instructions:
            changed["instructions"] = instructions
    return replace(message, **changed) if changed else message


def _part(part: Any) -> Any:
    if isinstance(part, ToolCallPart):
        return _replace(part, ("args",))
    # Thinking and provider-native parts are signed or opaque: a provider rejects edited ones.
    if part.part_kind in REQUEST_KINDS or isinstance(part, TextPart):
        return _replace(part, ("content",))
    return part


REQUEST_KINDS = frozenset(
    {"system-prompt", "user-prompt", "tool-return", "retry-prompt", "retry-feedback"}
)


def redact_error(error: BaseException) -> None:
    """Clean an exception in place, with its causes: its type and identity are what
    decides how the run goes on, so it can't be swapped for another."""
    seen: set[int] = set()
    pending: list[BaseException | None] = [error]
    while pending:
        current = pending.pop()
        if current is None or id(current) in seen:
            continue
        seen.add(id(current))
        pending += [current.__cause__, current.__context__]
        if isinstance(current, BaseExceptionGroup):
            pending += current.exceptions
        current.args = tuple(redact_value(arg) for arg in current.args)
        # `ModelRetry.message`, `ToolRetryError.tool_retry` and the like.
        for name, value in list(vars(current).items()):
            if (clean := redact_value(value)) is not value:
                with suppress(AttributeError, TypeError):
                    setattr(current, name, clean)


class SecretRedaction(AbstractCapability):
    """Innermost: it sees a tool's result or error before anything can record it (step
    persistence) or write it to disk (`ToolOutputLimits`), and a request after every other
    hook has added to it."""

    def get_ordering(self) -> CapabilityOrdering | None:
        return CapabilityOrdering(position="innermost")

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        try:
            return await handler(args)
        except Exception as error:
            if STORE.active:
                redact_error(error)
            raise

    async def after_tool_execute(self, ctx, *, call, tool_def, args, result):
        return redact_value(result) if STORE.active else result

    async def before_model_request(self, ctx, request_context):
        if not STORE.active:
            return request_context
        changed: dict[str, Any] = {}
        messages = redact_messages(request_context.messages)
        if messages is not request_context.messages:
            changed["messages"] = messages
        # What is sent as instructions; `ModelRequest.instructions` is only its record.
        parameters = request_context.model_request_parameters
        parts = redact_value(parameters.instruction_parts)
        if parts is not parameters.instruction_parts:
            changed["model_request_parameters"] = replace(parameters, instruction_parts=parts)
        return replace(request_context, **changed) if changed else request_context
