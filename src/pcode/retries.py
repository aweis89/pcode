"""Capture the exact request boundary, never replay completed tool work."""

from copy import deepcopy
from datetime import UTC, datetime, timedelta

from pydantic_ai.capabilities import AbstractCapability, CapabilityOrdering
from pydantic_ai.messages import (
    BinaryContent,
    CachePoint,
    CompactionPart,
    ModelRequest,
    ModelResponse,
    NativeToolCallPart,
    NativeToolReturnPart,
    SystemPromptPart,
    TextPart,
    ThinkingPart,
    ToolCallPart,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.usage import RequestUsage
from pydantic_ai_harness.step_persistence import is_provider_valid

from pcode.images import as_in_history

# Seconds before a request that got no answer is resent, by a turn or a worker.
RETRY_DELAY = 1.0


# Only plain, dict-backed message types. Unknown parts and arbitrary tool
# payloads keep their own deepcopy semantics, never equality by approximation.
_ATOMIC = frozenset({str, bytes, int, bool, float, type(None)})
_PLAIN = frozenset(
    {
        BinaryContent,
        CachePoint,
        CompactionPart,
        ModelRequest,
        ModelResponse,
        NativeToolCallPart,
        NativeToolReturnPart,
        SystemPromptPart,
        TextPart,
        ThinkingPart,
        ToolCallPart,
        ToolReturnPart,
        UserPromptPart,
        RequestUsage,
    }
)


def _matches(value, saved, memo, seen):
    """Validate the private copy and seed deepcopy's memo for the appended tail.

    Equality alone misses dynamic attributes, aliases, dict order, and even
    changes from True to 1. Check the graph in both directions, including for
    references from new tool results back into the settled prefix.
    """
    cls = type(value)
    if cls is not type(saved):
        return False
    if cls in _ATOMIC:
        return value is saved  # deepcopy shares these immutable leaves
    source, target = id(value), id(saved)
    if source in memo:
        return memo[source] is saved
    if target in seen:
        return False
    memo[source] = saved
    seen.add(target)
    if cls is timedelta:
        return value == saved
    if cls is datetime:
        return (
            (value.tzinfo is None or value.tzinfo is UTC)
            and value.tzinfo is saved.tzinfo
            and value.fold == saved.fold
            and value == saved
        )
    if cls is list:
        if len(value) != len(saved):
            return False
        for i, item in enumerate(value):
            if not _matches(item, saved[i], memo, seen):
                return False
        return True
    if cls in _PLAIN:
        # deepcopy updates the new object's __dict__ from a separate state
        # dict. Compare the fields, but don't alias a payload of vars(value)
        # to the saved object's own attributes via the memo.
        value, saved = vars(value), vars(saved)
    elif cls is not dict:
        return False
    if len(value) != len(saved):
        return False
    keys = iter(saved)
    for key, v in value.items():
        if type(key) is not str or key is not next(keys):
            return False
        s = saved[key]
        if v is s and type(v) in _ATOMIC:
            continue
        if not _matches(v, s, memo, seen):
            return False
    return True


def _checkpoint(messages, previous):
    memo, seen = {}, set()
    if previous and len(previous) <= len(messages):
        settled = True
        for i, old in enumerate(previous):
            before = len(memo)
            if not _matches(messages[i], old, memo, seen):
                # Discard partial matches. A nonstandard tool payload or one
                # edited part must not force a copy of every other message.
                settled = False
                while len(memo) > before:
                    seen.remove(id(memo.popitem()[1]))
        if settled:
            # A validated checkpoint has no open calls. Pairing only needs
            # checking from that settled boundary onward.
            tail = messages[len(previous) :]
            if not is_provider_valid(tail):
                return None
            return previous + deepcopy(tail, memo)
    return deepcopy(messages, memo) if is_provider_valid(messages) else None


class RequestCheckpoint(AbstractCapability):
    def __init__(self):
        self._previous = None
        self._messages = None
        self._exposed = False
        self.step = 0
        self.emitted_output = False

    @property
    def messages(self):
        # Recovery may retain and mutate this list. Never reuse a copy that
        # left the checkpoint, even if the handler subsequently succeeds.
        self._exposed = True
        return self._messages

    def get_ordering(self):
        # Innermost, so this before-request hook runs after every other one
        # (steering, job notices, compaction) and sees the request as sent.
        return CapabilityOrdering(position="innermost")

    async def before_model_request(self, ctx, request_context):
        # Captured here rather than in `wrap_model_request`: that hook's handler
        # runs the whole before-request chain, and a streamed request's error
        # reaches the consumer while the wrap is still parked on the stream.
        # Keep a copy: the graph mutates history while unwinding a broken stream.
        # Images `ImageGate` left out of this request go back in: a recovered
        # history must not lose them because one request could not carry them.
        messages = as_in_history(request_context.messages)
        self._messages = _checkpoint(messages, self._previous)
        self._previous = None
        self._exposed = False
        self.step = ctx.run_step
        self.emitted_output = False
        return request_context

    def retake(self, messages) -> None:
        """Hold `messages` instead: the request was compacted after it was captured."""
        self._messages = _checkpoint(messages, None)
        self._exposed = False

    async def wrap_model_request(self, ctx, *, request_context, handler):
        response = await handler(request_context)
        # Answered: resending this request would replay what it started.
        self._previous = None if self._exposed else self._messages
        self._messages = None
        return response
