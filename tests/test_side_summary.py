"""A /btw thread sending its own summary to the conversation through a tool."""

import asyncio
import json
from io import StringIO
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent, ModelRetry, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from rich.console import Console

from pcode.agent import create_coder
from pcode.antigravity_tools import _exposed_names
from pcode.app import PreviewApp
from pcode.aside import SUMMARY_FRAMING, summary_message
from pcode.aside_guard import SIDE_SUMMARY_TOOL, AsideGuard
from pcode.extensions.side_summary import send_summary_to_conversation
from pcode.live import AgentRuntime

SENT = "Main should know: the parser is LL(1)."


def ctx_with(*capabilities):
    return SimpleNamespace(capabilities={str(i): c for i, c in enumerate(capabilities)})


def test_the_tool_records_a_summary_only_in_a_side_question():
    with pytest.raises(ToolFailed, match="Only a /btw side thread"):
        asyncio.run(send_summary_to_conversation(ctx_with(), SENT))
    guard = AsideGuard()
    with pytest.raises(ModelRetry):
        asyncio.run(send_summary_to_conversation(ctx_with(guard), "  "))
    asyncio.run(send_summary_to_conversation(ctx_with(guard), f"  {SENT}\n"))
    assert guard.summary == SENT


def test_antigravity_offers_the_tool_to_side_questions_only():
    manager = SimpleNamespace(tools={}, get_tool_def=lambda name: object())
    tool = Capability(
        tools=[Tool(send_summary_to_conversation, takes_ctx=True, name=SIDE_SUMMARY_TOOL)]
    )
    tool.bridge_to_acp = True

    def exposed(*capabilities, side):
        ctx = SimpleNamespace(
            tool_manager=manager,
            capabilities={"summary": tool, **{str(i): c for i, c in enumerate(capabilities)}},
        )
        return SIDE_SUMMARY_TOOL in _exposed_names(ctx, side=side, servers=[])

    assert exposed(AsideGuard(), side=True)
    # A borrowed `$antigravity:` main turn runs on a side model, without a guard.
    assert not exposed(side=True)
    assert not exposed(side=False)


def scripted(requests: list):
    """Calls the tool when asked to send the thread; plain answers otherwise."""

    async def model(messages, info):
        requests.append(list(messages))
        last = messages[-1].parts
        if any(isinstance(part, ToolReturnPart) for part in last):
            yield "Sent it."
            return
        asked = " ".join(str(p.content) for p in last if isinstance(p, UserPromptPart))
        if "send it to main" in asked or asked.startswith(SUMMARY_FRAMING):
            args = json.dumps({"summary": SENT})
            yield {0: DeltaToolCall(name=SIDE_SUMMARY_TOOL, json_args=args)}
        else:
            yield f"Answer to {asked.rpartition('Question: ')[2]}"

    return model


def runtime_for(tmp_path, requests) -> AgentRuntime:
    tool = Tool(send_summary_to_conversation, takes_ctx=True, name=SIDE_SUMMARY_TOOL)
    return AgentRuntime(
        Agent(
            FunctionModel(stream_function=scripted(requests)),
            capabilities=[create_coder(tmp_path), Capability(tools=[tool])],
        ),
        None,
    )


async def settle(app):
    while app.asides.running:
        await asyncio.sleep(0.01)


def test_a_follow_up_asking_to_send_the_thread_steers_the_conversation(tmp_path):
    app = PreviewApp(
        model="test:local",
        runtime=runtime_for(tmp_path, []),
        console=Console(file=StringIO(), width=140),
    )
    sent_on = []

    async def run():
        await app.controller.start_aside("Why?")
        await settle(app)
        root = app.asides.items[0]
        app.controller.submit = lambda text, mode, **_: sent_on.append((text, mode))
        # An ordinary answer sends nothing.
        assert sent_on == [] and not root.bridged
        app.controller.follow_up_aside(root.thread, "send it to main please")
        await settle(app)
        await asyncio.gather(*app.controller._summaries)

    asyncio.run(run())
    assert sent_on == [(summary_message(SENT), "steering")]
    follow_up = app.asides.items[-1]
    assert (follow_up.answer, follow_up.bridged) == ("Sent it.", "summarized")
    assert "Sent the side thread's summary" in app.transcript.console.file.getvalue()


def test_a_fan_out_sends_only_the_first_summary(tmp_path):
    from pcode.aside import SideTarget

    app = PreviewApp(
        model="test:local",
        runtime=runtime_for(tmp_path, []),
        console=Console(file=StringIO(), width=140),
    )
    sent_on = []

    async def run():
        app.controller.submit = lambda text, mode, **_: sent_on.append(text)
        app.controller.target_options = _same_model
        await app.controller.start_aside(
            "send it to main", [SideTarget("test:a"), SideTarget("test:b")]
        )
        await settle(app)
        await asyncio.gather(*app.controller._summaries)

    asyncio.run(run())
    assert sent_on == [summary_message(SENT)]
    assert "was not sent" in app.transcript.console.file.getvalue()


async def _same_model(target):
    return {}


def test_the_main_conversation_cannot_use_the_tool(tmp_path):
    runtime = runtime_for(tmp_path, [])

    async def run():
        return [event async for event in runtime.stream("send it to main")]

    asyncio.run(run())
    results = [
        part
        for message in runtime.history
        for part in message.parts
        if isinstance(part, ToolReturnPart) and part.tool_name == SIDE_SUMMARY_TOOL
    ]
    assert results and "Only a /btw side thread" in str(results[0].content)


def test_summarize_takes_a_summary_handed_over_through_the_tool(tmp_path):
    runtime = runtime_for(tmp_path, [])

    async def run():
        reply = await runtime.aside("Why?")
        return await runtime.summarize_aside(reply)

    assert asyncio.run(run()) == SENT
