"""A /btw thread sending its own summary to the conversation via send_to_host."""

import asyncio
import json
from io import StringIO
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from pydantic_ai import Agent, ModelRetry, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import ToolCallPart, ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai.tools import ToolDefinition
from rich.console import Console

from pcode.agent import create_coder
from pcode.antigravity_tools import _exposed_names
from pcode.app import PreviewApp
from pcode.aside import SUMMARY_FRAMING, SideTarget, summary_message
from pcode.aside_guard import SEND_TO_HOST_TOOL, AsideGuard
from pcode.extensions.conductor import _ensure_host
from pcode.live import AgentRuntime

SENT = "Main should know: the parser is LL(1)."


def _send_to_host_stub(target: str, prompt: str, wait: bool = False, timeout: float = 120.0) -> str:
    """Stub representing conductor's send_to_host tool."""
    raise AssertionError(f"underlying send_to_host should not be called: {target!r}, {prompt!r}")


def test_aside_guard_intercepts_self_and_allows_other_hosts_unless_headless():
    guard = AsideGuard()
    handler = AsyncMock(return_value="sent-to-other")
    ctx = SimpleNamespace(conversation_id="sess-12345678abcd.btw-deadbeef")
    call = ToolCallPart(tool_name=SEND_TO_HOST_TOOL, args={})
    tool_def = ToolDefinition(name=SEND_TO_HOST_TOOL)

    async def invoke(g, args):
        return await g.wrap_tool_execute(
            ctx, call=call, tool_def=tool_def, args=args, handler=handler
        )

    # Other hosts pass straight through to the underlying send_to_host tool.
    for other_target in ("other-host", "sess-99999999", "sess-12"):
        assert asyncio.run(invoke(guard, {"target": other_target, "prompt": SENT})) == (
            "sent-to-other"
        )
    assert handler.await_count == 3
    assert guard.summary == ""

    # wait=True and empty prompt on self request a retry without touching the handler.
    handler.reset_mock()
    with pytest.raises(ModelRetry, match="wait=False"):
        asyncio.run(invoke(guard, {"target": "self", "prompt": SENT, "wait": True}))
    with pytest.raises(ModelRetry, match="prompt"):
        asyncio.run(invoke(guard, {"target": "self", "prompt": "   "}))

    # target='self' (case-insensitive) stores the summary on the guard.
    reply = asyncio.run(invoke(guard, {"target": "SELF", "prompt": f"  {SENT}\n"}))
    assert "once your answer completes" in reply
    assert guard.summary == SENT

    # The current session ID or an 8+ char prefix also targets self.
    asyncio.run(invoke(guard, {"target": "sess-12345678abcd", "prompt": "via full id"}))
    assert guard.summary == "via full id"
    asyncio.run(invoke(guard, {"target": "sess-1234", "prompt": "via prefix"}))
    assert guard.summary == "via prefix"
    handler.assert_not_called()

    # Headless side runs (ask_host / background) refuse send_to_host even for self.
    headless_guard = AsideGuard(headless=True)
    for target in ("self", "other-host"):
        with pytest.raises(ToolFailed, match="headless side question"):
            asyncio.run(invoke(headless_guard, {"target": target, "prompt": SENT}))
    handler.assert_not_called()


def test_main_conversation_refuses_send_to_host_self(tmp_path):
    with pytest.raises(ModelRetry, match="Cannot target the current session"):
        asyncio.run(_ensure_host("self", session_dir=tmp_path, my_session="sess-12345678"))


def test_antigravity_bridges_send_to_host_on_main_and_interactive_side_only():
    manager = SimpleNamespace(tools={}, get_tool_def=lambda name: object())
    conductor = Capability(
        id="ext.conductor",
        tools=[Tool(_send_to_host_stub, takes_ctx=False, name=SEND_TO_HOST_TOOL)],
    )

    def exposed(*, side: bool, worker: bool, headless: bool = False):
        caps: dict[str, object] = {"ext.conductor": conductor}
        if side:
            caps["aside"] = AsideGuard(headless=headless)
        ctx = SimpleNamespace(tool_manager=manager, capabilities=caps)
        return SEND_TO_HOST_TOOL in _exposed_names(ctx, side=side, worker=worker, servers=[])

    assert exposed(side=False, worker=False)
    assert exposed(side=True, worker=False, headless=False)
    assert not exposed(side=True, worker=False, headless=True)
    assert not exposed(side=False, worker=True)
    assert not exposed(side=True, worker=True)


def scripted(requests: list):
    """Calls send_to_host(target='self', ...) when asked to send; plain answers otherwise."""

    async def model(messages, info):
        requests.append(list(messages))
        last = messages[-1].parts
        if any(isinstance(part, ToolReturnPart) for part in last):
            yield "Sent it."
            return
        asked = " ".join(str(p.content) for p in last if isinstance(p, UserPromptPart))
        if "send it to main" in asked or asked.startswith(SUMMARY_FRAMING):
            args = json.dumps({"target": "self", "prompt": SENT, "wait": False})
            yield {0: DeltaToolCall(name=SEND_TO_HOST_TOOL, json_args=args)}
        else:
            yield f"Answer to {asked.rpartition('Question: ')[2]}"

    return model


def runtime_for(tmp_path, requests) -> AgentRuntime:
    tool = Tool(_send_to_host_stub, takes_ctx=False, name=SEND_TO_HOST_TOOL)
    return AgentRuntime(
        Agent(
            FunctionModel(stream_function=scripted(requests)),
            capabilities=[create_coder(tmp_path), Capability(id="ext.conductor", tools=[tool])],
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


def test_summarize_takes_a_summary_handed_over_through_send_to_host(tmp_path):
    runtime = runtime_for(tmp_path, [])

    async def run():
        reply = await runtime.aside("Why?")
        return await runtime.summarize_aside(reply)

    assert asyncio.run(run()) == SENT
