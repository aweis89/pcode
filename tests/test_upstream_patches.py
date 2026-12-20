"""The guarded Pydantic AI patches in `pcode.upstream_patches`, and the host's event loop."""

import asyncio
import inspect
import socket
import time

import pytest
from pydantic_ai.capabilities import AbstractCapability, CombinedCapability, WrapperCapability

import pcode.agent  # noqa: F401 - applies the patches
from pcode import upstream_patches
from pcode.event_loop import BUSY_POLL_SECONDS, BusyPollSelector, new_event_loop


class PassThrough(AbstractCapability):
    pass


class Doubler(AbstractCapability):
    async def wrap_run_event_stream(self, ctx, *, stream):
        async for event in stream:
            yield event * 2


class QuietButReal(AbstractCapability):
    """Like loop detection: a real wrapper that doesn't ask the run to stream."""

    @property
    def has_wrap_run_event_stream(self) -> bool:
        return False

    async def wrap_run_event_stream(self, ctx, *, stream):
        async for event in stream:
            yield event + 1


def test_only_pass_through_wrappers_are_skipped():
    skip = upstream_patches.passes_events_through
    assert skip(PassThrough())
    assert skip(WrapperCapability(PassThrough()))
    assert not skip(Doubler())
    assert not skip(QuietButReal())
    assert not skip(WrapperCapability(Doubler()))


def test_patch_is_installed_over_upstreams_own_loop():
    assert CombinedCapability.wrap_run_event_stream is upstream_patches._wrap_run_event_stream
    # Re-check this patch when upstream's body changes (or drop it once upstream skips them).
    source = inspect.getsource(upstream_patches._original_wrap_run_event_stream)
    assert "for capability in reversed(self._dispatch):" in source
    assert "_ctx_for_active_cap(capability, ctx)" in source
    assert "aclose_all(reversed(wrapped_streams))" in source


@pytest.mark.anyio
async def test_combined_stream_keeps_every_real_wrapper_in_order(monkeypatch):
    calls = []
    original = AbstractCapability.wrap_run_event_stream

    async def counted(self, ctx, *, stream):
        calls.append(type(self).__name__)
        async for event in original(self, ctx, stream=stream):
            yield event

    combined = CombinedCapability([PassThrough(), Doubler(), PassThrough(), QuietButReal()])
    from pydantic_ai import RunContext
    from pydantic_ai.models.test import TestModel
    from pydantic_ai.usage import RunUsage

    ctx = RunContext(deps=None, model=TestModel(), usage=RunUsage())

    async def source():
        for value in (1, 2, 3):
            yield value

    expected = [
        event
        async for event in upstream_patches._original_wrap_run_event_stream(
            combined, ctx, stream=source()
        )
    ]
    monkeypatch.setattr(AbstractCapability, "wrap_run_event_stream", counted)
    got = [event async for event in combined.wrap_run_event_stream(ctx, stream=source())]
    assert got == expected and got == [4, 6, 8]  # (x + 1) * 2: both real wrappers ran
    assert calls == []  # No generator for either pass-through capability.


def test_busy_poll_selector_skips_only_back_to_back_zero_timeout_polls(monkeypatch):
    selector = BusyPollSelector()
    polls = []
    monkeypatch.setattr(
        type(selector).__mro__[1], "select", lambda self, timeout=None: polls.append(timeout) or []
    )
    try:
        selector.select(0)
        selector.select(0)  # Just polled: skipped.
        selector.select(0.5)  # Blocking: always polls.
        selector.select(None)
        assert polls == [0, 0.5, None]
        time.sleep(BUSY_POLL_SECONDS * 2)
        selector.select(0)
        assert polls == [0, 0.5, None, 0]
    finally:
        selector.close()


def test_busy_loop_still_sees_io():
    async def main():
        reader, writer = socket.socketpair()
        loop = asyncio.get_running_loop()
        stop = False

        async def spin():
            while not stop:
                await asyncio.sleep(0)  # Keeps callbacks ready on every iteration.

        task = asyncio.create_task(spin())
        try:
            writer.send(b"x")
            assert await asyncio.wait_for(loop.sock_recv(reader, 1), 1) == b"x"
        finally:
            stop = True
            await task
            reader.close()
            writer.close()

    asyncio.run(main(), loop_factory=new_event_loop)
