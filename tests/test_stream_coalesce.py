"""Merged streaming deltas while nobody watches a session (`pcode.stream_coalesce`)."""

from pathlib import Path

import pytest
from pydantic_ai.messages import (
    PartDeltaEvent,
    PartEndEvent,
    PartStartEvent,
    TextPart,
    TextPartDelta,
    ThinkingPartDelta,
    ToolCallPartDelta,
)

from pcode import stream_coalesce
from pcode.stream_coalesce import WatchState, _CoalescingStream, merge


def text(value, index=0, **kw):
    return PartDeltaEvent(index=index, delta=TextPartDelta(content_delta=value, **kw))


def thought(value, index=0, **kw):
    return PartDeltaEvent(index=index, delta=ThinkingPartDelta(content_delta=value, **kw))


def test_merge_joins_only_plain_deltas_of_one_part():
    assert merge(text("a"), text("b")).delta.content_delta == "ab"
    assert merge(thought("a"), thought("b")).delta.content_delta == "ab"
    assert merge(text("a"), text("b", index=1)) is None
    assert merge(text("a"), thought("b")) is None
    assert merge(thought("a"), thought(None, signature_delta="sig")) is None
    assert merge(text("a"), text("b", provider_details={"x": 1})) is None
    tool = PartDeltaEvent(index=0, delta=ToolCallPartDelta(args_delta="{"))
    assert merge(tool, tool) is None


class Inner:
    def __init__(self, events, on_pull=None):
        self.events = events
        self.on_pull = on_pull
        self.model_name = "inner"

    async def _gen(self):
        for i, event in enumerate(self.events):
            if self.on_pull:
                self.on_pull(i)
            yield event

    def __aiter__(self):
        return self._gen()


async def collect(stream):
    return [event async for event in stream]


EVENTS = [
    PartStartEvent(index=0, part=TextPart(content="")),
    text("a"),
    text("b"),
    text("c"),
    PartEndEvent(index=0, part=TextPart(content="abc")),
    text("d", index=1),
    text("e", index=1),
]


@pytest.mark.anyio
async def test_outside_a_host_and_while_watched_every_event_passes_through():
    assert await collect(_CoalescingStream(Inner(EVENTS), 60)) == EVENTS
    token = stream_coalesce.current.set(WatchState())
    try:
        assert await collect(_CoalescingStream(Inner(EVENTS), 60)) == EVENTS
    finally:
        stream_coalesce.current.reset(token)


@pytest.mark.anyio
async def test_unwatched_merges_deltas_but_keeps_order_and_content():
    state = WatchState()
    state.watched = False
    token = stream_coalesce.current.set(state)
    try:
        got = await collect(_CoalescingStream(Inner(EVENTS), 60))
    finally:
        stream_coalesce.current.reset(token)
    assert [type(e).__name__ for e in got] == [
        "PartStartEvent",
        "PartDeltaEvent",
        "PartEndEvent",
        "PartDeltaEvent",
    ]
    assert got[1].delta.content_delta == "abc"
    assert got[3].delta.content_delta == "de" and got[3].index == 1
    # The response itself is still the inner one.
    assert _CoalescingStream(Inner(EVENTS), 60).model_name == "inner"


@pytest.mark.anyio
async def test_held_text_goes_out_once_watched_again_or_after_the_interval():
    state = WatchState()
    state.watched = False

    def pull(i):
        if i == 3:  # Shown again just before "c" arrives.
            state.watched = True

    token = stream_coalesce.current.set(state)
    try:
        got = await collect(_CoalescingStream(Inner(EVENTS, pull), 60))
        state.watched = False
        quick = await collect(_CoalescingStream(Inner(EVENTS), 0))
    finally:
        stream_coalesce.current.reset(token)
    deltas = [e.delta.content_delta for e in got if isinstance(e, PartDeltaEvent)]
    assert deltas == ["abc", "d", "e"]
    # A zero interval yields each join as soon as it is made.
    assert [e.delta.content_delta for e in quick if isinstance(e, PartDeltaEvent)] == [
        "ab",
        "c",
        "de",
    ]


def test_host_counts_visible_terminals_then_observers(tmp_path: Path):
    from pcode.host import HostEntry, SessionHost, _Client

    host = SessionHost(HostEntry(id="w", pid=1, model="test", workspace=str(tmp_path)), tmp_path)
    host.sync_watched()
    assert not host.watch.watched  # Nobody at all.
    host.transcript_observers.add(object())
    host.sync_watched()
    assert host.watch.watched
    client = _Client(host, 1)
    host.clients[1] = client
    assert client.viewing(False) is True
    assert not host.watch.watched  # The app says its only view is hidden.
    other = _Client(host, 2)
    host.clients[2] = other
    host.sync_watched()
    assert host.watch.watched  # A terminal that never reports counts as watching.
    other.headless = True
    host.sync_watched()
    assert not host.watch.watched
    client.viewing(True)
    assert host.watch.watched


@pytest.mark.anyio
async def test_held_text_still_goes_out_before_a_stream_error():
    class Failing(Inner):
        async def _gen(self):
            yield text("a")
            yield text("b")
            raise ConnectionError("dropped")

    state = WatchState()
    state.watched = False
    token = stream_coalesce.current.set(state)
    got = []
    try:
        with pytest.raises(ConnectionError):
            async for event in _CoalescingStream(Failing([]), 60):
                got.append(event)
    finally:
        stream_coalesce.current.reset(token)
    assert [e.delta.content_delta for e in got] == ["ab"]
