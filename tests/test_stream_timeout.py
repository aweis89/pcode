"""A streamed request that produces nothing is abandoned and retried by the turn."""

import asyncio
from dataclasses import dataclass
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelRequestTimeout
from pydantic_ai.models.function import FunctionModel

from pcode import stream_timeout
from pcode.diagnostics import transient
from pcode.live import AgentRuntime, error_message
from pcode.stream_timeout import FirstEventTimeout, StreamIdleTimeout
from pcode.stream_timeout import first_event_timeout as configured_timeout
from pcode.stream_timeout import stream_idle_timeout as configured_idle_timeout


def test_silent_stream_is_retried_and_the_retry_answers(monkeypatch):
    monkeypatch.setattr(stream_timeout, "first_event_timeout", lambda: 0.2)
    calls = []
    notices = []

    async def respond(messages, info):
        calls.append(len(calls))
        if len(calls) == 1:
            await asyncio.sleep(30)  # accepted, then never streams
        yield "recovered"

    async def run():
        runtime = AgentRuntime(
            Agent(FunctionModel(stream_function=respond), capabilities=[FirstEventTimeout()])
        )
        runtime.retry_attempts = 1
        runtime.retry_notice = notices.append
        try:
            async with asyncio.timeout(10):
                async for _ in runtime.stream("hello"):
                    pass
        finally:
            runtime.close()

    asyncio.run(run())
    assert len(calls) == 2
    assert len(notices) == 1
    assert "without producing any output" in notices[0]
    assert "1/1" in notices[0]


def test_only_the_first_event_deadline_is_transient():
    assert transient(ModelRequestTimeout("m", 300, setting="first_event_timeout"))
    assert not transient(ModelRequestTimeout("m", 300, setting="request_timeout"))
    message = error_message(ModelRequestTimeout("gemini", 300, setting="first_event_timeout"))
    assert message == (
        "Request to model 'gemini' timed out after 300 seconds without producing any output."
    )


def test_the_preference_defaults_to_five_minutes_and_zero_disables():
    from pcode.preferences import save_preferences

    assert configured_timeout() == 300.0
    save_preferences(first_event_timeout="0")
    assert configured_timeout() == 0.0


def test_compaction_summaries_get_the_timeout_too(monkeypatch):
    from pcode.compaction import summary_settings

    monkeypatch.setattr(stream_timeout, "first_event_timeout", lambda: 300.0)
    google = SimpleNamespace(system="google", profile={})
    assert summary_settings(google, None)["first_event_timeout"] == 300.0
    claude = SimpleNamespace(system="claude", profile={})
    assert "first_event_timeout" not in summary_settings(claude, None)


@dataclass
class _Context:
    model: SimpleNamespace
    model_settings: dict | None


def _context(system, settings=None):
    return _Context(SimpleNamespace(system=system), settings)


@pytest.mark.parametrize(
    ("system", "settings", "configured", "expected"),
    [
        ("google", None, 300.0, 300.0),
        ("google", {"first_event_timeout": 9}, 300.0, 9),
        ("google", None, 0.0, None),
        ("claude", None, 300.0, None),
        ("antigravity", None, 300.0, None),
    ],
)
def test_timeout_applies_unless_set_disabled_or_an_agent_process(
    monkeypatch, system, settings, configured, expected
):
    monkeypatch.setattr(stream_timeout, "first_event_timeout", lambda: configured)

    async def apply():
        context = _context(system, settings)
        result = await FirstEventTimeout().before_model_request(None, context)
        return (result.model_settings or {}).get("first_event_timeout")

    assert asyncio.run(apply()) == expected


def test_idle_timeout_preserves_first_event_in_saved_turn(monkeypatch):
    from pydantic_ai_harness.step_persistence import InMemoryStepStore, StepPersistence

    from pcode.runtime import TextDelta

    monkeypatch.setattr(stream_timeout, "stream_idle_timeout", lambda: 300)

    async def respond(messages, info):
        yield "first"
        yield " second"

    async def run():
        agent = Agent(
            FunctionModel(stream_function=respond),
            capabilities=[FirstEventTimeout(), StepPersistence(store=InMemoryStepStore())],
        )
        runtime = AgentRuntime(agent)
        try:
            return [e.text async for e in runtime.stream("hello") if isinstance(e, TextDelta)]
        finally:
            runtime.close()

    assert "".join(asyncio.run(run())) == "first second"


def test_mid_stream_stall_is_retried_and_recovers(monkeypatch):
    monkeypatch.setattr(stream_timeout, "stream_idle_timeout", lambda: 0.2)
    calls = []
    notices = []

    async def respond(messages, info):
        calls.append(len(calls))
        yield "partial "
        if len(calls) == 1:
            await asyncio.sleep(30)  # stalled mid-stream after first chunk
        yield "recovered"

    async def run():
        runtime = AgentRuntime(
            Agent(FunctionModel(stream_function=respond), capabilities=[FirstEventTimeout()])
        )
        runtime.retry_attempts = 1
        runtime.retry_notice = notices.append
        try:
            async with asyncio.timeout(10):
                events = [e async for e in runtime.stream("hello")]
                return events
        finally:
            runtime.close()

    asyncio.run(run())
    assert len(calls) == 2
    assert len(notices) == 1
    assert "went idle" in notices[0]
    assert "1/1" in notices[0]


def test_mid_stream_stall_fails_with_clear_message_when_retries_exhausted(monkeypatch):
    monkeypatch.setattr(stream_timeout, "stream_idle_timeout", lambda: 0.15)

    async def respond(messages, info):
        yield "start "
        await asyncio.sleep(30)

    async def run():
        runtime = AgentRuntime(
            Agent(FunctionModel(stream_function=respond), capabilities=[FirstEventTimeout()])
        )
        runtime.retry_attempts = 0
        try:
            async with asyncio.timeout(10):
                with pytest.raises(StreamIdleTimeout) as raised:
                    async for _ in runtime.stream("hello"):
                        pass
                return raised.value
        finally:
            runtime.close()

    error = asyncio.run(run())
    assert transient(error)
    assert "went idle for 0.15 seconds" in error_message(error)


def test_stream_idle_timeout_preference_and_wrapper_filtering(monkeypatch):
    from pcode.preferences import save_preferences

    assert configured_idle_timeout() == 300.0
    save_preferences(stream_idle_timeout="0")
    assert configured_idle_timeout() == 0.0

    monkeypatch.setattr(stream_timeout, "stream_idle_timeout", lambda: 300.0)
    cap = FirstEventTimeout()
    assert cap.get_wrapper_model(SimpleNamespace(system="claude")) is None
    assert cap.get_wrapper_model(SimpleNamespace(system="antigravity")) is None
    assert cap.get_wrapper_model(FunctionModel(lambda m, i: None)) is not None

    monkeypatch.setattr(stream_timeout, "stream_idle_timeout", lambda: 0.0)
    assert cap.get_wrapper_model(FunctionModel(lambda m, i: None)) is None
