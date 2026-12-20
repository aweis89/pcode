"""Narrow fixes to installed Pydantic AI behaviour, applied once on import of `pcode.agent`.

Each patch must keep upstream's observable behaviour and fall back to the
original whenever its assumptions don't hold. Remove a patch once the pinned
release does the same.
"""

from __future__ import annotations

from collections.abc import AsyncIterable

from pydantic_ai._utils import aclose_all
from pydantic_ai.capabilities import AbstractCapability, CombinedCapability, WrapperCapability
from pydantic_ai.capabilities.combined import _ctx_for_active_cap

_original_wrap_run_event_stream = CombinedCapability.wrap_run_event_stream


def passes_events_through(capability: AbstractCapability) -> bool:
    """Whether `capability`'s `wrap_run_event_stream` is upstream's default, which only re-yields.

    Not `has_wrap_run_event_stream`: that answers whether a run must stream, and
    some capabilities with a real wrapper (loop detection) report False.
    """
    method = type(capability).wrap_run_event_stream
    if method is AbstractCapability.wrap_run_event_stream:
        return True
    if method is WrapperCapability.wrap_run_event_stream:
        return passes_events_through(capability.wrapped)
    return False


async def _wrap_run_event_stream(self, ctx, *, stream) -> AsyncIterable:
    """`CombinedCapability.wrap_run_event_stream`, without a generator per pass-through child.

    Upstream nests one async generator per capability, so with ~40 capabilities
    every event of a streamed response is re-yielded ~40 times. A default
    wrapper only re-yields its input and closes it, and closing is done here
    for every stream in the chain anyway.
    """
    wrapped_streams = [stream]
    for capability in reversed(self._dispatch):
        if passes_events_through(capability):
            continue
        if (cap_ctx := _ctx_for_active_cap(capability, ctx)) is not None:
            stream = capability.wrap_run_event_stream(cap_ctx, stream=stream)
            wrapped_streams.append(stream)
    try:
        async for event in stream:
            yield event
    finally:
        await aclose_all(reversed(wrapped_streams))


def apply() -> None:
    if CombinedCapability.wrap_run_event_stream is _original_wrap_run_event_stream:
        CombinedCapability.wrap_run_event_stream = _wrap_run_event_stream
