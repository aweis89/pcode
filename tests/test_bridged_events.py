"""A pcode tool an own-loop CLI calls shows once, as the bridge ran it."""

import asyncio
import json

import pytest
from pydantic_ai import Agent, ToolReturn
from pydantic_ai.messages import (
    BinaryContent,
    NativeToolCallPart,
    NativeToolReturnPart,
    ToolCallPart,
    ToolReturnPart,
)
from test_antigravity import fake_agy, mcp_prompt, run  # noqa: F401

from pcode import antigravity_tools, tool_pictures
from pcode.antigravity import AcpModel
from pcode.bridged_events import BridgedCalls, bridged_name, unwrapped_call
from pcode.claude_sdk.workspace import CWD_SETTING
from pcode.ext import ExtensionAPI, ExtensionUI
from pcode.runtime import ToolStarted, ToolSummary

QUESTIONS = [{"question": "Which plan?", "multi_select": False, "options": [{"label": "Pro"}]}]


def extension(tmp_path, *tools):
    api = ExtensionAPI("fixture", tmp_path, ExtensionUI())
    for tool in tools:
        api.tool(tool)
    api.bridge_to_acp = True
    return api


def rows(events):
    return [e for e in events if isinstance(e, ToolStarted | ToolSummary)]


async def stream(tmp_path, prompt, *capabilities):
    from pcode.live import AgentRuntime

    agent = Agent(
        AcpModel("fake-neon"),
        model_settings={CWD_SETTING: str(tmp_path)},
        capabilities=[
            *capabilities,
            antigravity_tools.LoadBridgedCapabilities(),
        ],
    )
    return rows([event async for event in AgentRuntime(agent).stream(prompt)])


def native(name, outcome="success", call_id="n1"):
    return NativeToolReturnPart(
        tool_name=f"mcp_pcode_{name}",
        content="x",
        tool_call_id=call_id,
        provider_name="antigravity",
        outcome=outcome,
    )


def test_only_an_own_loop_clis_pcode_tools_are_bridged_reports():
    call = NativeToolCallPart(tool_name="mcp_pcode_ask_user", provider_name="grok")
    assert bridged_name(call) == "ask_user"
    assert bridged_name(NativeToolCallPart(tool_name="run_command", provider_name="grok")) == ""
    other = NativeToolCallPart(tool_name="mcp_pcode_ask_user", provider_name="anthropic")
    assert bridged_name(other) == ""


def bridge_ran(calls, call_id, outcome="success", name="job_output"):
    calls.started(ToolCallPart(name, {}, tool_call_id=call_id))
    calls.finished(ToolReturnPart(name, "", tool_call_id=call_id, outcome=outcome))


def test_each_bridged_call_hides_one_report():
    calls = BridgedCalls()
    bridge_ran(calls, "a")
    bridge_ran(calls, "b", "failed")
    assert not calls.repeats(native("read_session"))
    assert calls.repeats(native("job_output", "failed"))
    assert calls.repeats(native("job_output"))
    assert not calls.repeats(native("job_output", "failed"))  # Refused before the bridge.


def test_a_timeout_reported_first_hides_no_later_refusal():
    calls = BridgedCalls()
    calls.started(ToolCallPart("job_output", {}, tool_call_id="a"))
    assert calls.repeats(native("job_output", "failed"))
    calls.finished(ToolReturnPart("job_output", "", tool_call_id="a", outcome="interrupted"))
    assert not calls.repeats(native("job_output", "failed"))


def test_a_call_that_finished_as_the_cli_timed_out_is_a_repeat():
    calls = BridgedCalls()
    bridge_ran(calls, "a")
    assert calls.repeats(native("job_output", "failed"))
    assert not calls.repeats(native("job_output"))


def unwrapped(server):
    raw = {"ServerName": server, "ToolName": "lookup", "Arguments": {"key": "x"}}
    return unwrapped_call({"name": "call_mcp_tool", "rawInput": raw})


def test_only_pcodes_own_tools_are_unwrapped():
    ours = unwrapped("pcode")
    assert (ours["name"], ours["rawInput"]) == ("mcp_pcode_lookup", {"key": "x"})
    other = unwrapped("github")
    assert other["name"] == "call_mcp_tool" and other["rawInput"]["ToolName"] == "lookup"


@pytest.mark.parametrize("wrapped", ["now", "late"])
def test_a_tool_called_through_agys_wrapper_shows_once(fake_agy, tmp_path, wrapped):  # noqa: F811
    def lookup(key: str) -> str:
        """Look up."""
        return f"found {key}"

    call = {"name": "lookup", "arguments": {"key": "x"}, "wrapped": wrapped}
    capabilities = extension(tmp_path, lookup).capabilities()
    started, settled = run(stream(tmp_path, "MCP " + json.dumps(call), *capabilities))
    assert (started.name, settled.name) == ("lookup", "lookup")
    assert json.loads(started.arguments) == {"key": "x"}


@pytest.mark.parametrize("wrapped", ["now", "late"])
def test_another_servers_wrapped_call_keeps_its_name(fake_agy, tmp_path, wrapped):  # noqa: F811
    call = {"name": "nope", "arguments": {"key": "x"}, "wrapped": wrapped, "server": "github"}
    started, settled = run(stream(tmp_path, "MCP " + json.dumps(call)))
    assert started.name == settled.name == "call_mcp_tool"
    assert json.loads(started.arguments)["serverName"] == "github"


@pytest.mark.parametrize("wrapped", ["now", "late"])
def test_a_refused_call_through_agys_wrapper_keeps_its_row(fake_agy, tmp_path, wrapped):  # noqa: F811
    call = {"name": "nope", "arguments": {"key": "x"}, "wrapped": wrapped}
    started, settled = run(stream(tmp_path, "MCP " + json.dumps(call)))
    assert started.name == settled.name == "mcp_pcode_nope" and settled.failed


def test_ask_user_shows_once_under_the_id_its_question_is_saved_with(
    fake_agy,  # noqa: F811
    tmp_path,
):
    seen = []

    async def ask_user(ctx, questions: list[dict], context: str = "") -> str:
        """Ask."""
        seen.append(ctx.tool_call_id)
        return "shown"

    from pydantic_ai import RunContext

    ask_user.__annotations__["ctx"] = RunContext
    api = extension(tmp_path, ask_user)
    prompt = mcp_prompt("ask_user", {"questions": QUESTIONS})
    started, settled = run(stream(tmp_path, prompt, *api.capabilities()))
    assert (started.name, settled.name) == ("ask_user", "ask_user")
    assert [started.call_id] == [settled.call_id] == seen
    assert json.loads(started.arguments)["questions"] == QUESTIONS
    assert settled.result == "shown" and not settled.failed


def test_a_failed_call_shows_once_as_failed(fake_agy, tmp_path):  # noqa: F811
    def lookup(key: str) -> str:
        """Look up."""
        raise ValueError("no such key")

    events = run(
        stream(
            tmp_path,
            mcp_prompt("lookup", {"key": "x"}),
            *extension(tmp_path, lookup).capabilities(),
        )
    )
    assert [(type(e), e.name) for e in events] == [(ToolStarted, "lookup"), (ToolSummary, "lookup")]
    assert events[1].failed and "no such key" in events[1].result


def test_a_call_the_bridge_never_ran_keeps_the_clis_row(fake_agy, tmp_path):  # noqa: F811
    started, settled = run(stream(tmp_path, mcp_prompt("no_such_tool", {"key": "x"})))
    assert started.name == settled.name == "mcp_pcode_no_such_tool"
    assert started.call_id == settled.call_id
    assert json.loads(started.arguments)["key"] == "x"
    assert settled.failed and "offers no tool" in settled.result


def test_a_bridged_screenshot_has_its_picture(fake_agy, tmp_path, monkeypatch):  # noqa: F811
    monkeypatch.setattr(tool_pictures, "keep_image", lambda image: f"kept:{len(image.data)}")

    def shoot() -> ToolReturn:
        """Shoot."""
        return ToolReturn("taken", content=[BinaryContent(b"1234", media_type="image/png")])

    _, settled = run(
        stream(tmp_path, mcp_prompt("shoot", {}), *extension(tmp_path, shoot).capabilities())
    )
    assert settled.picture == "kept:4"


@pytest.mark.parametrize("known", [True, False])
def test_a_leaf_workers_bridged_call_shows_once(fake_agy, tmp_path, monkeypatch, known):  # noqa: F811
    """It has no `BackgroundDelegation`, and reports through `stream_child_activity`."""
    from types import SimpleNamespace

    from pcode import delegation

    emitted = []

    async def emit(event):
        emitted.append(event)

    def lookup(key: str) -> str:
        """Look up."""
        return f"found {key}"

    parent = SimpleNamespace(tool_call_id="p", run_id="r", usage=None, emit=emit)
    worker = Agent(
        AcpModel("fake-neon"),
        model_settings={CWD_SETTING: str(tmp_path)},
        capabilities=[
            *extension(tmp_path, lookup).capabilities(),
            antigravity_tools.LoadBridgedCapabilities(),
        ],
    )

    async def go():
        token = delegation._parent.set(parent)
        try:
            await worker.run(
                mcp_prompt("lookup" if known else "nope", {"key": "x"}),
                event_stream_handler=delegation.stream_child_activity,
            )
        finally:
            delegation._parent.reset(token)

    run(go())
    children = rows([getattr(event, "child", None) for event in emitted])
    if known:
        assert [(type(e), e.name) for e in children] == [
            (ToolStarted, "lookup"),
            (ToolSummary, "lookup"),
        ]
    else:
        assert [(type(e), e.name, e.failed) for e in children] == [
            (ToolSummary, "mcp_pcode_nope", True)
        ]


def test_parallel_calls_each_pair_their_own_events(monkeypatch):
    """Same tool twice, settling out of order: every result carries its call's ID."""
    from types import SimpleNamespace

    from pydantic_ai.tools import ToolDefinition

    class Manager:
        def get_tool_def(self, name):
            return ToolDefinition(name=name)

        async def handle_call(self, call, **kwargs):
            await asyncio.sleep(call.args["wait"])
            return call.args["wait"]

    events = []

    async def emit(event):
        events.append(event)

    monkeypatch.setattr(antigravity_tools, "_revealed", lambda manager, name: manager)
    monkeypatch.setattr(antigravity_tools.ToolBridge, "_exposed", lambda self, ctx: ["nap"])

    async def go():
        bridge = antigravity_tools.ToolBridge()
        bridge.begin_turn(
            SimpleNamespace(tool_manager=Manager(), emit=emit, _event_stream_buffer=[])
        )
        await asyncio.gather(bridge._run("nap", {"wait": 0.03}), bridge._run("nap", {"wait": 0}))

    run(go())
    slow, quick = (event.call for event in events[:2])
    assert [event.result.tool_call_id for event in events[2:]] == [
        quick.tool_call_id,
        slow.tool_call_id,
    ]
