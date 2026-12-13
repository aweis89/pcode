"""Give up on a streamed request that produces nothing or stalls mid-stream, so the turn retries it.

Provider clients only time out on their own read timeout, which for Google is
20 minutes: a Gemini request that was accepted but never streamed a byte (or
stopped mid-response after one token) sat for all of it. Pydantic AI's
`first_event_timeout` bounds the wait before the first event, and
`_IdleTimeoutModel` bounds the gap between subsequent events with
`StreamIdleTimeout`. Both are treated as transient so the turn retries them
before failing cleanly.

A per-request capability rather than agent settings, so delegated runs (which
get `model_settings=None`) and a mid-session `/model` switch are covered too.
Compaction's summary agent has neither, so `summary_settings` adds it itself.
"""

from collections.abc import AsyncGenerator, AsyncIterator
from contextlib import asynccontextmanager
from dataclasses import replace
from typing import Any

import anyio
from pydantic_ai import RunContext
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ModelConnectionError
from pydantic_ai.messages import ModelMessage, ModelResponseStreamEvent
from pydantic_ai.models import Model, ModelRequestContext, ModelRequestParameters, StreamedResponse
from pydantic_ai.models.wrapper import WrapperModel
from pydantic_ai.settings import ModelSettings

# These drive an agent process that runs its own tools between events, so a
# silent stretch is not a dead request; each process has its own watchdogs.
from pcode.claude_sdk.workspace import CLI_SYSTEMS


class StreamIdleTimeout(ModelConnectionError):
    """Raised when a live model stream goes silent between events."""

    setting = "stream_idle_timeout"

    def __init__(self, model_name: str, timeout: float) -> None:
        self.timeout = timeout
        super().__init__(
            model_name,
            f"Stream from model {model_name!r} went idle for {timeout:g} seconds "
            "without producing new output",
            phase="read",
            in_stream=True,
        )


def first_event_timeout() -> float:
    from pcode.preferences import SETTINGS, load_preferences

    setting = "first_event_timeout"
    return float(load_preferences().get(setting, SETTINGS[setting].default))


def stream_idle_timeout() -> float:
    from pcode.preferences import SETTINGS, load_preferences

    setting = "stream_idle_timeout"
    return float(load_preferences().get(setting, SETTINGS[setting].default))


def timeout_settings(model) -> dict:
    """`{"first_event_timeout": seconds}` for `model`, or `{}` where none applies."""
    if getattr(model, "system", None) in CLI_SYSTEMS:
        return {}
    timeout = first_event_timeout()
    return {"first_event_timeout": timeout} if timeout > 0 else {}


class _IdleTimeoutStream:
    """Proxy a `StreamedResponse`, raising `StreamIdleTimeout` if pulls stall mid-stream."""

    def __init__(self, inner: StreamedResponse, model_name: str, timeout: float) -> None:
        self._inner = inner
        self._model_name = model_name
        self._timeout = timeout
        # Pydantic AI peeks at the first event and writes its replay iterator
        # back to this attribute. A separate cache would skip the peeked event.
        self._event_iterator: AsyncIterator[ModelResponseStreamEvent] | None = None

    def __getattr__(self, name: str) -> Any:
        return getattr(self._inner, name)

    def __aiter__(self) -> AsyncIterator[ModelResponseStreamEvent]:
        if self._event_iterator is None:
            self._event_iterator = self._iterate()
        return self._event_iterator

    async def _iterate(self) -> AsyncIterator[ModelResponseStreamEvent]:
        inner_iter = aiter(self._inner)
        seen_first = False
        while True:
            if seen_first:
                with anyio.CancelScope(deadline=anyio.current_time() + self._timeout) as scope:
                    try:
                        event = await anext(inner_iter)
                    except StopAsyncIteration:
                        return
                if scope.cancelled_caught:
                    raise StreamIdleTimeout(self._model_name, self._timeout)
            else:
                try:
                    event = await anext(inner_iter)
                except StopAsyncIteration:
                    return
                seen_first = True
            yield event


class _IdleTimeoutModel(WrapperModel):
    """Wrap `request_stream` to bound silent gaps after the first streamed event."""

    def __init__(self, wrapped: Model, timeout: float) -> None:
        super().__init__(wrapped)
        self._idle_timeout = timeout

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
            yield _IdleTimeoutStream(  # type: ignore[misc]
                response_stream,
                self.wrapped.model_name,
                self._idle_timeout,
            )


class FirstEventTimeout(AbstractCapability):
    """Apply `first_event_timeout` and `stream_idle_timeout` to every model request."""

    async def before_model_request(
        self, ctx: RunContext[Any], request_context: ModelRequestContext
    ) -> ModelRequestContext:
        settings = request_context.model_settings or {}
        if "first_event_timeout" in settings:
            return request_context
        extra = timeout_settings(request_context.model)
        if not extra:
            return request_context
        return replace(request_context, model_settings={**settings, **extra})

    def get_wrapper_model(self, model: Model) -> Model | None:
        if getattr(model, "system", None) in CLI_SYSTEMS:
            return None
        timeout = stream_idle_timeout()
        if timeout <= 0:
            return None
        return _IdleTimeoutModel(model, timeout)
