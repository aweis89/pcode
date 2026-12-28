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


@pytest.mark.parametrize("invalid", ["", "../x", "a:b", "a/b", "x\n", "a" * 129])
def test_invalid_backlinks_keep_only_the_prompt_kind(invalid):
    from pcode.prompt_source import linked_source, normalize_source

    assert linked_source("side", invalid) == "side"
    assert normalize_source(f"conductor:{invalid}") == "conductor"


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

    # wait=True passes through on an interactive side thread (conductor enforces host & cap);
    # /summarize (allow_conductor=False) refuses wait=True, and empty prompt requests retry.
    handler.reset_mock()
    assert asyncio.run(invoke(guard, {"target": "self", "prompt": SENT, "wait": True})) == (
        "sent-to-other"
    )
    assert handler.await_count == 1
    assert guard.summary == ""
    handler.reset_mock()

    summarize_guard = AsideGuard(headless=False, allow_conductor=False)
    with pytest.raises(ToolFailed, match="summarizing"):
        asyncio.run(invoke(summarize_guard, {"target": "self", "prompt": SENT, "wait": True}))
    with pytest.raises(ModelRetry, match="prompt"):
        asyncio.run(invoke(guard, {"target": "self", "prompt": "   "}))
    handler.assert_not_called()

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
        await app.controller.side_questions.start("Why?")
        await settle(app)
        root = app.asides.items[0]
        app.controller.submit = lambda text, mode, **kw: sent_on.append(
            (text, mode, kw.get("source", ""))
        )
        # An ordinary answer sends nothing.
        assert sent_on == [] and not root.bridged
        app.controller.side_questions.follow_up(root.thread, "send it to main please")
        await settle(app)
        await asyncio.gather(*app.controller.side_questions._summaries)

    asyncio.run(run())
    assert sent_on == [(summary_message(SENT), "steering", f"side:{app.asides.items[0].thread}")]
    follow_up = app.asides.items[-1]
    assert (follow_up.answer, follow_up.bridged) == ("Sent it.", "summarized")
    # No disconnected floating note before the prompt; provenance lives on the prompt itself.
    assert "Sent the side thread's summary" not in app.transcript.console.file.getvalue()


def test_a_fan_out_sends_only_the_first_summary(tmp_path):
    app = PreviewApp(
        model="test:local",
        runtime=runtime_for(tmp_path, []),
        console=Console(file=StringIO(), width=140),
    )
    sent_on = []

    async def run():
        app.controller.submit = lambda text, mode, **_: sent_on.append(text)
        app.controller.session_model.target_options = _same_model
        await app.controller.side_questions.start(
            "send it to main", [SideTarget("test:a"), SideTarget("test:b")]
        )
        await settle(app)
        await asyncio.gather(*app.controller.side_questions._summaries)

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


def test_summarize_blocks_conductor_mutations_but_allows_self_and_keeps_agy_signature():
    guard = AsideGuard(allow_conductor=False)
    handler = AsyncMock(return_value="should not run")
    ctx = SimpleNamespace(
        conversation_id="sess-12345678abcd",
        tool_manager=SimpleNamespace(tools={}, get_tool_def=lambda name: object()),
        capabilities={
            "aside": guard,
            "ext.conductor": Capability(
                id="ext.conductor",
                tools=[Tool(_send_to_host_stub, takes_ctx=False, name=SEND_TO_HOST_TOOL)],
            ),
        },
    )

    async def invoke(tool_name: str, args: dict):
        return await guard.wrap_tool_execute(
            ctx,
            call=ToolCallPart(tool_name=tool_name, args=args),
            tool_def=ToolDefinition(name=tool_name),
            args=args,
            handler=handler,
        )

    # Cross-session and workspace mutations are refused while summarizing.
    for blocked, args in (
        ("ask_host", {"target": "h1", "question": "hi"}),
        ("send_to_host", {"target": "other-host", "prompt": "hi"}),
        ("start_session", {"project": "/tmp"}),
        ("mark_sessions_done", {"session_ids": ["s1"]}),
    ):
        with pytest.raises(ToolFailed, match="summarizing"):
            asyncio.run(invoke(blocked, args))
    handler.assert_not_called()

    # Self-summary is still intercepted cleanly, and Antigravity's exposed tool list matches
    # an interactive /btw (so continuing a warm /btw thread does not drop the agy session).
    reply = asyncio.run(invoke(SEND_TO_HOST_TOOL, {"target": "self", "prompt": SENT}))
    assert "once your answer completes" in reply
    assert guard.summary == SENT
    assert SEND_TO_HOST_TOOL in _exposed_names(ctx, side=True, worker=False, servers=[])


def test_aside_framing_omits_send_to_host_hint_when_headless_or_conductor_disabled(tmp_path):
    requests: list = []

    async def capture(messages, info):
        requests.append(list(messages))
        yield "ok"

    def sent_prompt(agent, *, headless: bool = False) -> str:
        requests.clear()
        runtime = AgentRuntime(agent, None)
        asyncio.run(runtime.aside("What happened?", headless=headless))
        return " ".join(
            str(p.content) for p in requests[-1][-1].parts if isinstance(p, UserPromptPart)
        )

    with_conductor = Agent(
        FunctionModel(stream_function=capture),
        capabilities=[
            Capability(
                id="ext.conductor",
                tools=[Tool(_send_to_host_stub, takes_ctx=False, name=SEND_TO_HOST_TOOL)],
            )
        ],
    )
    without_conductor = Agent(FunctionModel(stream_function=capture))

    assert "send_to_host(target='self'" in sent_prompt(with_conductor, headless=False)
    assert "send_to_host(target='self'" not in sent_prompt(with_conductor, headless=True)
    assert "send_to_host(target='self'" not in sent_prompt(without_conductor, headless=False)


def test_real_conductor_extension_in_aside_intercepts_self_and_hints_on_own_host_id(
    tmp_path, monkeypatch
):
    import os
    import tempfile
    from pathlib import Path

    from pcode.ext import BUNDLED_DIR, Extension, ExtensionUI, load_extension
    from pcode.host_protocol import HostEntry, write_entry

    ext = Extension("conductor", BUNDLED_DIR / "conductor.py", "bundled")
    load_extension(ext, tmp_path, ExtensionUI(), off=set(), on={"conductor"})

    async def run():
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw:
            hosts_dir = Path(raw)
            monkeypatch.setenv("PCODE_HOST_DIR", str(hosts_dir))
            write_entry(
                HostEntry(
                    id="self-host-1",
                    pid=os.getpid(),
                    model="test",
                    workspace=str(tmp_path),
                    session_id="sess-own-12345678",
                    state="idle",
                ),
                hosts_dir,
            )

            returns: list[str] = []
            step = 0

            async def model(messages, info):
                nonlocal step
                visible = {t.name for t in info.function_tools}
                if SEND_TO_HOST_TOOL not in visible:
                    yield {
                        0: DeltaToolCall(
                            name="load_capability",
                            json_args='{"id": "ext.conductor"}',
                        )
                    }
                    return
                step += 1
                last = messages[-1].parts
                returns.extend(
                    str(p.content)
                    for p in last
                    if isinstance(p, ToolReturnPart) and p.tool_name == SEND_TO_HOST_TOOL
                )
                if step == 1:
                    # First try own host_id -> conductor hints to use target='self'.
                    yield {
                        0: DeltaToolCall(
                            name=SEND_TO_HOST_TOOL,
                            json_args=json.dumps({"target": "self-host-1", "prompt": SENT}),
                        )
                    }
                    return
                if step == 2:
                    # Retry with target='self' -> AsideGuard intercepts and records summary.
                    yield {
                        0: DeltaToolCall(
                            name=SEND_TO_HOST_TOOL,
                            json_args=json.dumps({"target": "self", "prompt": SENT}),
                        )
                    }
                    return
                yield "Sent it."

            agent = Agent(FunctionModel(stream_function=model), capabilities=ext.capabilities)
            runtime = AgentRuntime(agent, None)
            reply = await runtime.aside("Send summary to main")
            assert reply.summary == SENT
            assert any("send_to_host(target='self'" in r for r in returns)

    asyncio.run(run())


def test_aside_guard_caps_self_round_trips_at_six():
    from pcode.aside_guard import MAX_SELF_ROUND_TRIPS

    assert MAX_SELF_ROUND_TRIPS == 6
    guard = AsideGuard()
    for expected in range(1, 7):
        assert guard.consume_self_round_trip() == (expected, 6)
    with pytest.raises(ToolFailed, match="limit of 6 self-round-trips"):
        guard.consume_self_round_trip()


def test_task_prompt_renders_from_side_thread_header():
    from pcode.task_prompt import TaskPrompt

    buf = StringIO()
    console = Console(file=buf, width=80, force_terminal=False)
    console.print(TaskPrompt("Summary from side", source="side"))
    rendered = buf.getvalue()
    assert "From side thread" in rendered
    assert "Summary from side" in rendered

    plain_buf = StringIO()
    Console(file=plain_buf, width=80, force_terminal=False).print(TaskPrompt("Regular prompt"))
    assert "From side thread" not in plain_buf.getvalue()


def test_follow_up_framing_notes_frozen_snapshot_and_read_session(tmp_path):
    requests: list[list] = []

    async def model(messages, info):
        requests.append(list(messages))
        yield "ok"

    def read_session(session_id: str) -> str:
        """Read session."""
        return session_id

    conductor_tool = Tool(_send_to_host_stub, takes_ctx=False, name=SEND_TO_HOST_TOOL)
    read_tool = Tool(read_session, takes_ctx=False, name="read_session")

    async def follow_up_prompt(caps, *, headless: bool = False) -> str:
        requests.clear()
        agent = Agent(FunctionModel(stream_function=model), capabilities=caps)
        runtime = AgentRuntime(agent, None)
        first = await runtime.aside("Initial?", headless=headless)
        await runtime.aside("What happened next?", after=first, headless=headless)
        return " ".join(
            str(p.content) for p in requests[-1][-1].parts if isinstance(p, UserPromptPart)
        )

    full = asyncio.run(
        follow_up_prompt(
            [
                Capability(id="ext.conductor", tools=[conductor_tool]),
                Capability(id="ext.session_history", tools=[read_tool]),
            ]
        )
    )
    assert "inspect_host('self')" in full
    assert "wait_for_hosts(['self'])" in full
    assert "ask_host('self'" in full
    assert "read_session('self')" in full
    assert "wait=True" in full

    read_only = asyncio.run(
        follow_up_prompt([Capability(id="ext.session_history", tools=[read_tool])])
    )
    assert "read_session('self')" in read_only
    assert "send_to_host" not in read_only

    headless_prompt = asyncio.run(
        follow_up_prompt(
            [
                Capability(id="ext.conductor", tools=[conductor_tool]),
                Capability(id="ext.session_history", tools=[read_tool]),
            ],
            headless=True,
        )
    )
    assert "inspect_host('self')" not in headless_prompt
    assert "read_session('self')" not in headless_prompt


def test_read_session_self_resolves_current_session(tmp_path):
    from pcode.history import History
    from pcode.sessions import SavedSession

    sessions_dir = tmp_path / "sessions"
    ws = tmp_path / "proj"
    ws.mkdir()
    saved = SavedSession.create("test:model", ws, root=sessions_dir)
    saved.append("turn_started", prompt="First main prompt", run_id="r1", parent_id=None)
    saved.append("Message", run_id="r1", markdown="Main reply one.")
    saved.append("turn_completed", run_id="r1")

    history = History(ws, sessions_dir, saved.info.id)
    overview = history.read("self")
    assert overview["session_id"] == saved.info.id
    assert "First main prompt" in overview["turns"][0]["prompt"]

    # Unsaved session fails cleanly.
    unsaved = History(ws, sessions_dir, None)
    with pytest.raises(ValueError, match="no saved history"):
        unsaved.read("self")


def test_session_steering_preserves_the_sender_for_live_display_and_history(tmp_path):
    from unittest.mock import Mock

    from pcode.sessions import SavedSession

    saved = SavedSession.create("test:local", tmp_path, root=tmp_path / "sessions")
    runtime = AgentRuntime(Agent("test"), saved)
    app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))
    controller = app.controller
    controller.view.user = Mock()
    runtime.take_steering = controller.take_steering
    saved.append("turn_started", prompt="start", run_id="r1", parent_id=None)
    controller.submit("follow up", "steering", source="conductor:session-a")
    assert runtime._consume_steering("r1") == ["follow up"]
    controller.view.user.assert_called_once_with("follow up", source="conductor:session-a")
    [steer] = [r for r in saved.transcript_records() if r["kind"] == "steering"]
    assert (steer["prompt"], steer["source"]) == ("follow up", "conductor:session-a")


def test_tui_replay_and_protocol2_client_kwargs_for_side_source(tmp_path):
    from pcode.host_protocol import client_kwargs
    from pcode.sessions import SavedSession

    # Older PROTOCOL=2 terminals (prompt_source=False) must not receive `source`.
    assert client_kwargs("turn_started", {"echo": True, "source": "side"}) == {"echo": True}
    assert client_kwargs("user", {"source": "side"}) == {}
    # Newer terminals advertising prompt_source=True keep `source`.
    assert client_kwargs(
        "turn_started", {"echo": True, "source": "side", "continuation": True}, prompt_source=True
    ) == {"echo": True, "source": "side"}
    assert client_kwargs("user", {"source": "side"}, prompt_source=True) == {"source": "side"}

    # PreviewApp.replay() preserves the "From side thread" header on side-origin turns & steering.
    sessions_dir = tmp_path / "sessions"
    ws = tmp_path / "proj"
    ws.mkdir()
    saved = SavedSession.create("test:model", ws, root=sessions_dir)
    saved.append(
        "turn_started", prompt="From side turn", run_id="r1", parent_id=None, source="side"
    )
    saved.append("steering", run_id="r1", prompt="From side steer", source="side:c001d00d")
    saved.append("Message", run_id="r1", markdown="Main reply.")
    saved.append("turn_completed", run_id="r1")

    buf = StringIO()
    app = PreviewApp(model="test:local", console=Console(file=buf, width=120, force_terminal=False))
    app.replay(saved=saved)
    rendered = buf.getvalue()
    assert rendered.count("From side thread") == 2
    assert "From side turn" in rendered
    assert "From side steer" in rendered


def test_gateway_submit_with_source_falls_back_on_older_hosts():
    from pcode.gateway import HeadlessView
    from pcode.gateway import submit as gateway_submit
    from pcode.rpc import RemoteError

    async def run_case(max_args: int):
        calls: list[tuple] = []

        class FakePeer:
            async def request(self, method, *args):
                calls.append((method, args))
                if len(args) > max_args:
                    raise RemoteError(
                        "TypeError",
                        f"send() takes from 2 to {max_args + 1} positional arguments",
                    )
                view.finished.set()
                return None

        view = HeadlessView()
        ctrl = SimpleNamespace(peer=FakePeer(), host_stopped=False)
        await gateway_submit(ctrl, "hello", view, mode="steering", source="side")
        return calls

    calls_2 = asyncio.run(run_case(2))
    assert calls_2 == [
        ("send", ("hello", "steering", "side")),
        ("send", ("hello", "steering")),
    ]
    calls_1 = asyncio.run(run_case(1))
    assert calls_1 == [
        ("send", ("hello", "steering", "side")),
        ("send", ("hello", "steering")),
        ("send", ("hello",)),
    ]


def test_end_to_end_aside_two_way_send_to_host_wait_true_journals_side_source(
    tmp_path, monkeypatch
):
    import os
    import tempfile
    from pathlib import Path

    from pcode.ext import BUNDLED_DIR, Extension, ExtensionUI, load_extension
    from pcode.host import SessionHost
    from pcode.host_protocol import HostEntry
    from pcode.sessions import SavedSession

    ext = Extension("conductor", BUNDLED_DIR / "conductor.py", "bundled")
    load_extension(ext, tmp_path, ExtensionUI(), off=set(), on={"conductor"})

    async def run():
        sessions_dir = tmp_path / "sessions"
        saved = SavedSession.create("test:local", tmp_path, root=sessions_dir)
        with tempfile.TemporaryDirectory(prefix="pc-", dir="/tmp") as raw:
            hosts_dir = Path(raw)
            monkeypatch.setenv("PCODE_HOST_DIR", str(hosts_dir))

            side_returns: list[str] = []

            async def model(messages, info):
                last = messages[-1].parts
                returns = [
                    str(p.content)
                    for p in last
                    if isinstance(p, ToolReturnPart) and p.tool_name == SEND_TO_HOST_TOOL
                ]
                asked = " ".join(
                    str(p.content)
                    for m in messages
                    for p in m.parts
                    if isinstance(p, UserPromptPart)
                )
                if returns:
                    side_returns.extend(returns)
                    yield "Got main's reply."
                    return
                if "[Side question]" in asked:
                    visible = {t.name for t in info.function_tools}
                    if SEND_TO_HOST_TOOL not in visible:
                        yield {
                            0: DeltaToolCall(
                                name="load_capability",
                                json_args='{"id": "ext.conductor"}',
                            )
                        }
                        return
                    yield {
                        0: DeltaToolCall(
                            name=SEND_TO_HOST_TOOL,
                            json_args=json.dumps(
                                {"target": "self", "prompt": "Debate round 1", "wait": True}
                            ),
                        )
                    }
                    return
                yield "Main agrees on option B."

            agent = Agent(FunctionModel(stream_function=model), capabilities=ext.capabilities)
            runtime = AgentRuntime(agent, saved)
            entry = HostEntry(
                id="e2ehost",
                pid=os.getpid(),
                model="test:local",
                workspace=str(tmp_path),
                session_id=saved.info.id,
                state="idle",
            )
            host = SessionHost(entry, directory=hosts_dir)
            host.controller.session_model.start_on("test:local")
            host.controller.runtime = runtime
            await host.serve()
            host.start()
            try:
                reply = await runtime.aside("Go back and forth with main", thread="c001d00d")
                assert reply.answer == "Got main's reply."
                assert any("Main agrees on option B." in r for r in side_returns)
                assert any(
                    "'self_round_trip': 1" in r or '"self_round_trip": 1' in r for r in side_returns
                )
                turns = [r for r in saved.transcript_records() if r.get("kind") == "turn_started"]
                assert any(
                    r.get("prompt") == "Debate round 1" and r.get("source") == "side:c001d00d"
                    for r in turns
                )
            finally:
                await host.close()

    asyncio.run(run())
