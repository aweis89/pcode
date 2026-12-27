"""What a `load_capability` row shows, and what the model is sent instead."""

import asyncio

import pytest
from pydantic_ai import Agent
from pydantic_ai.capabilities import Capability
from pydantic_ai.messages import LoadCapabilityReturnPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode.capability_notice import LoadedCapabilityDetails, displayed_result
from pcode.live import AgentRuntime
from pcode.runtime import ToolSummary


def tides(place: str) -> str:
    """Read the tide table. Times are local.

    Args:
        place: Where.

    Returns:
        The table.
    """
    return place


def load(instructions="Always name the harbour.", calls=1):
    """Load a capability `calls` times; the rows' results and the messages the model got."""
    received = []

    async def model(messages, info):
        received.append(messages)
        if len(received) <= calls:
            yield {0: DeltaToolCall(name="load_capability", json_args='{"id":"sea"}')}
        else:
            yield "OK"

    sea = Capability(
        id="sea",
        description="Look up tides.",
        defer_loading=True,
        tools=[tides],
        instructions=instructions,
    )
    agent = Agent(
        FunctionModel(stream_function=model), capabilities=[sea, LoadedCapabilityDetails()]
    )

    async def exercise():
        return [event async for event in AgentRuntime(agent).stream("Hi")]

    events = asyncio.run(exercise())
    return [event.result for event in events if isinstance(event, ToolSummary)], received[-1]


def test_row_shows_what_the_capability_added():
    (result,), messages = load()
    assert result == (
        "Look up tides.\n\n"
        "**Tools (1)**\n\n"
        "- `tides`: Read the tide table.\n\n"
        "**Instructions**\n\n"
        "Always name the harbour."
    )
    (part,) = (p for m in messages for p in m.parts if isinstance(p, LoadCapabilityReturnPart))
    # The model gets the instructions in their own part, not as tool output.
    assert "harbour" not in part.model_response_str()
    assert "Read the tide table" not in part.model_response_str()


def test_loading_again_shows_the_plain_sentence():
    (_, again), _ = load(calls=2)
    assert "already" in again
    assert not again.startswith("{")


def test_a_summary_that_fails_leaves_the_load_alone(monkeypatch):
    async def broken(*_):
        raise RuntimeError("no")

    monkeypatch.setattr("pcode.capability_notice._summary", broken)
    (result,), _ = load()
    assert result.startswith("Capability 'sea' loaded.")


def test_messages_an_instruction_function_queues_arrive_once():
    def instructions(ctx):
        ctx.enqueue("queued note")
        return "Always name the harbour."

    (result,), messages = load(instructions)
    assert "harbour" in result
    assert str(messages).count("queued note") == 1


def test_shared_secrets_stay_out_of_the_row(monkeypatch):
    monkeypatch.setattr(
        "pcode.capability_notice.STORE.redact", lambda text: text.replace("hunter2", "[REDACTED]")
    )
    (result,), _ = load(instructions="Password hunter2.")
    assert "hunter2" not in result
    assert "[REDACTED]" in result


@pytest.mark.parametrize("content", ["plain", {"message": "kept as JSON"}])
def test_other_tools_are_untouched(content):
    from pydantic_ai.messages import ToolReturnPart

    assert displayed_result(ToolReturnPart("shell", content, tool_call_id="1")) is content
