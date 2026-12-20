"""Merge streamed text and thinking deltas while nobody is watching the session.

Every delta a model streams goes through the agent's event layers, the
transcript translator, the journal and each attached app. For a session no one
is looking at, that's battery spent on updates nobody sees. While the host
says the session is unwatched (`WatchState.watched` False), adjacent text or thinking
deltas of one part are merged and passed on at most every `UNWATCHED_SECONDS`.
Anything else (a new part, a tool call, the end of a part) first flushes what
is held, so order and content are unchanged; only the deltas get bigger.

Held text waits for the next event from the model, so a stream that pauses
mid-part shows its last `UNWATCHED_SECONDS` only when the model sends more or
ends the part. Text held when the consumer stops early (a cancelled turn) is in
the saved response but never becomes an event. A watched session passes every
event straight through.
"""

from __future__ import annotations

import time
from collections.abc import AsyncGenerator, AsyncIterator
from contextlib import asynccontextmanager
from contextvars import ContextVar
from dataclasses import replace
from typing import Any

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import (
    ModelMessage,
    ModelResponseStreamEvent,
    PartDeltaEvent,
    TextPartDelta,
    ThinkingPartDelta,
)
from pydantic_ai.models import Model, ModelRequestParameters, StreamedResponse
from pydantic_ai.models.wrapper import WrapperModel
from pydantic_ai.settings import ModelSettings
from pydantic_ai.tools import RunContext

UNWATCHED_SECONDS = 0.5


class WatchState:
    """Whether anyone is looking at the session; the host updates it as terminals come and go."""

    def __init__(self) -> None:
        self.watched = True


# Set by the session host for everything it runs, its workers included. Outside a
# host (tests, one-off runs) nothing is merged.
current: ContextVar[WatchState | None] = ContextVar("pcode_watch_state", default=None)


def merge(held: PartDeltaEvent, event: ModelResponseStreamEvent) -> PartDeltaEvent | None:
    """`held` and `event` as one delta event, or None when they can't be joined losslessly."""
    if (
        not isinstance(event, PartDeltaEvent)
        or event.index != held.index
        or event.origin is not held.origin
    ):
        return None
    a, b = held.delta, event.delta
    if type(a) is not type(b):
        return None
    if isinstance(a, TextPartDelta) and isinstance(b, TextPartDelta):
        if (
            a.provider_name != b.provider_name
            or a.provider_details is not None
            or b.provider_details is not None
            or a.citations_delta
            or b.citations_delta
        ):
            return None
        return replace(held, delta=replace(a, content_delta=a.content_delta + b.content_delta))
    if isinstance(a, ThinkingPartDelta) and isinstance(b, ThinkingPartDelta):
        if (
            a.content_delta is None
            or b.content_delta is None
            or a.signature_delta is not None
            or b.signature_delta is not None
            or a.provider_name != b.provider_name
            or a.provider_details is not None
            or b.provider_details is not None
        ):
            return None
        return replace(held, delta=replace(a, content_delta=a.content_delta + b.content_delta))
    return None


def _mergeable(event: ModelResponseStreamEvent) -> bool:
    return isinstance(event, PartDeltaEvent) and merge(event, event) is not None


class _CoalescingStream:
    """Proxy a `StreamedResponse`, joining deltas while the session is unwatched."""

    def __init__(self, inner: StreamedResponse, seconds: float) -> None:
        self._inner = inner
        self._seconds = seconds
        # Pydantic AI peeks at the first event and writes its replay iterator
        # back to this attribute, as for `stream_timeout._IdleTimeoutStream`.
        self._event_iterator: AsyncIterator[ModelResponseStreamEvent] | None = None

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)

    def __aiter__(self) -> AsyncIterator[ModelResponseStreamEvent]:
        if self._event_iterator is None:
            self._event_iterator = self._iterate()
        return self._event_iterator

    async def _iterate(self) -> AsyncIterator[ModelResponseStreamEvent]:
        state = current.get()
        if state is None:
            async for event in self._inner:
                yield event
            return
        held: PartDeltaEvent | None = None
        since = 0.0
        try:
            async for event in self._inner:
                if held is not None:
                    joined = merge(held, event)
                    if joined is not None:
                        held = joined
                        if state.watched or time.monotonic() - since >= self._seconds:
                            yield held
                            held = None
                        continue
                    yield held
                    held = None
                if not state.watched and _mergeable(event):
                    held, since = event, time.monotonic()
                    continue
                yield event
        except Exception:
            # A failed stream still shows the text it got before failing.
            if held is not None:
                yield held
            raise
        if held is not None:
            yield held


class _CoalescingModel(WrapperModel):
    def __init__(self, wrapped: Model, seconds: float) -> None:
        super().__init__(wrapped)
        self._seconds = seconds

    @asynccontextmanager
    async def request_stream(
        self,
        messages: list[ModelMessage],
        model_settings: ModelSettings | None,
        model_request_parameters: ModelRequestParameters,
        run_context: RunContext[Any] | None = None,
    ) -> AsyncGenerator[StreamedResponse]:
        async with self.wrapped.request_stream(
            messages, model_settings, model_request_parameters, run_context
        ) as response_stream:
            yield _CoalescingStream(response_stream, self._seconds)  # type: ignore[misc]


class StreamCoalescing(AbstractCapability):
    """Wrap every model so an unwatched session streams fewer, larger deltas."""

    def get_wrapper_model(self, model: Model) -> Model | None:
        return _CoalescingModel(model, UNWATCHED_SECONDS)
