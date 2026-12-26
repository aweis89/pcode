import asyncio
from io import StringIO

import httpx2
import pytest
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelAPIError
from pydantic_ai.messages import ModelResponse
from pydantic_ai.models.function import FunctionModel
from rich.console import Console

from pcode.app import PreviewApp
from pcode.diagnostics import transient
from pcode.live import AgentRuntime
from pcode.message_queue import COMMAND_MODE
from pcode.preferences import save_preferences
from pcode.queue_holds import HoldKind
from pcode.running_turn import Stop
from pcode.sessions import SessionError


def dropped_connection() -> ModelAPIError:
    """The failure recorded in real sessions: a stream that ends mid-body."""
    error = ModelAPIError("test:local", "Connection error.")
    error.__cause__ = httpx2.RemoteProtocolError(
        "peer closed connection without sending complete message body"
    )
    return error


def streamed_overload() -> ModelAPIError:
    from openai import APIError

    message = "Our servers are currently overloaded. Please try again later."
    error = ModelAPIError("test:local", message)
    error.__cause__ = APIError(
        message, request=httpx2.Request("POST", "https://example.com"), body=None
    )
    return error


@pytest.mark.parametrize("field", ["code", "type", "message"])
def test_streamed_overload_classification(field):
    from openai import APIError

    value = (
        "Our servers are currently overloaded. Please try again later."
        if field == "message"
        else "overloaded_error"
    )
    error = APIError(
        "Provider failure",
        request=httpx2.Request("POST", "https://example.com"),
        body={"error": {field: value}},
    )
    assert transient(error)
    error.status_code = 429
    assert not transient(error)


def test_overload_matching_does_not_retry_unrelated_errors():
    assert transient(streamed_overload())
    assert not transient(ValueError(str(streamed_overload())))
    assert not transient(ModelAPIError("test:local", "Invalid request; try again later."))
    error = streamed_overload()
    error.__cause__.status_code = 401
    assert not transient(error)


def test_transient_classification_ignores_answered_requests():
    assert transient(dropped_connection())
    answered = ModelAPIError("test:local", "Rate limited.")
    answered.status_code = 429
    assert not transient(answered)
    assert not transient(ValueError("bad model name"))


def run(runtime, prompt):
    async def drive():
        return [event async for event in runtime.stream(prompt)]

    return asyncio.run(drive())


def failing_model(failures, error=dropped_connection):
    calls = []

    async def model(messages, info):
        calls.append(len(messages))
        if len(calls) <= failures:
            raise error()
        yield "done"

    return model, calls


def test_dropped_connection_is_retried_three_times_by_default():
    model, calls = failing_model(3)
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        run(runtime, "hello")
    finally:
        runtime.close()
    assert runtime.retry_attempts == 3
    assert len(calls) == 4


def test_retries_are_bounded_by_the_saved_preference():
    save_preferences(retry_attempts="0")
    model, calls = failing_model(1)
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        with pytest.raises(ModelAPIError):
            run(runtime, "hello")
    finally:
        runtime.close()
    assert runtime.retry_attempts == 0
    assert len(calls) == 1


def test_repeated_drops_stop_at_the_configured_limit():
    save_preferences(retry_attempts="2")
    model, calls = failing_model(5)
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        with pytest.raises(ModelAPIError):
            run(runtime, "hello")
    finally:
        runtime.close()
    assert len(calls) == 3


@pytest.mark.parametrize(
    "error",
    [lambda: ModelAPIError("test:local", "Invalid request."), lambda: ValueError("bad model")],
)
def test_answered_and_programming_errors_are_not_retried(error):
    model, calls = failing_model(1, error)
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        with pytest.raises(Exception):
            run(runtime, "hello")
    finally:
        runtime.close()
    assert len(calls) == 1


def test_cancellation_is_never_retried():
    calls = []

    async def model(messages, info):
        calls.append(1)
        raise asyncio.CancelledError
        yield "unreachable"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        with pytest.raises(asyncio.CancelledError):
            run(runtime, "hello")
    finally:
        runtime.close()
    assert len(calls) == 1


def test_resume_continues_history_without_adding_a_user_message():
    seen = []

    async def model(messages, info):
        seen.append(list(messages))
        yield "done"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        run(runtime, "hello")
        run(runtime, None)
    finally:
        runtime.close()
    assert len(seen) == 2
    # The resumed request asks again from the settled history rather than
    # appending an empty or duplicated prompt.
    assert seen[1] == runtime.history[: len(seen[1])]
    assert not isinstance(seen[1][-1], ModelResponse)


def test_resume_without_history_is_refused():
    async def model(messages, info):
        yield "unreachable"

    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
    try:
        with pytest.raises(SessionError, match="no earlier prompt"):
            run(runtime, None)
    finally:
        runtime.close()


class StubRuntime:
    def __init__(self, history):
        self.history = history

    def resend_prompt(self):
        if not self.history:
            raise SessionError("There is no earlier prompt to resend.")
        return "earlier prompt"


def preview(history):
    return PreviewApp(
        model="test:local",
        runtime=StubRuntime(history),
        console=Console(file=StringIO()),
    )


@pytest.mark.parametrize("name", ["/continue", "/retry"])
def test_continue_routes_to_a_live_run(name):
    app = preview(["earlier turn"])
    assert app.handle(name) is False
    assert app.activity.queued_prompts == ["earlier prompt"]
    assert app.activity.queued_modes == ["continue"]


def test_continue_is_refused_without_history_or_with_arguments():
    output = StringIO()
    app = PreviewApp(
        model="test:local", runtime=StubRuntime([]), console=Console(file=output, width=160)
    )
    assert app.handle("/continue") is False
    assert not app.activity.queued_prompts
    app.runtime.history = ["earlier turn"]
    assert app.handle("/continue now") is False
    assert not app.activity.queued_prompts
    assert "no earlier prompt" in output.getvalue()
    assert "Usage: /continue" in output.getvalue()


@pytest.mark.parametrize("saved", [False, True])
@pytest.mark.parametrize("error", [dropped_connection, streamed_overload])
def test_retry_preserves_tools_and_exact_request_after_partial_stream(tmp_path, saved, error):
    from copy import deepcopy

    from pydantic_ai.messages import UserPromptPart
    from pydantic_ai.models.function import DeltaToolCall

    from pcode.sessions import SavedSession

    save_preferences(retry_attempts="2")
    calls, effects = [], []

    async def model(messages, info):
        calls.append(deepcopy(messages))
        if len(calls) == 1:
            yield {0: DeltaToolCall(name="write_once", json_args="{}")}
        elif len(calls) < 4:
            yield "Abandoned partial answer"
            raise error()
        else:
            yield "done"

    agent = Agent(FunctionModel(stream_function=model))

    @agent.tool_plain
    def write_once() -> str:
        effects.append("written")
        runtime.context.codex_deadline = "2026-12-08T14:00:00Z"
        return "written"

    session = SavedSession.create("test:local", tmp_path, tmp_path / "sessions") if saved else None
    runtime = AgentRuntime(agent, session)
    notices = []
    runtime.retry_notice = notices.append
    try:
        run(runtime, "make one change")
        assert effects == ["written"]
        assert len(calls) == 4
        assert len(notices) == 2
        assert runtime.context.codex_deadline == "2026-12-08T14:00:00Z"
        for messages in calls[1:]:
            prompts = [
                p.content for m in messages for p in m.parts if isinstance(p, UserPromptPart)
            ]
            assert prompts == ["make one change"]
            assert "Abandoned partial answer" not in str(messages)
            assert "written" in str(messages)
        assert runtime.resend_prompt() == "make one change"
    finally:
        runtime.close()


def test_continue_after_restart_preserves_first_failed_prompt(tmp_path):
    from pcode.sessions import SavedSession

    save_preferences(retry_attempts="0")
    model, calls = failing_model(1)
    session = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)), session)
    try:
        with pytest.raises(ModelAPIError):
            run(runtime, "original request")
        identity, root = session.info.id, session.directory.parent
        runtime.close()
        session = SavedSession.open(identity, root)
        restored = AgentRuntime(Agent(FunctionModel(stream_function=model)), session)
        asyncio.run(restored.restore())
        assert restored.resend_prompt() == "original request"
        run(restored, None)
        assert len(calls) == 2
        assert calls == [1, 1]
    finally:
        session.close()


@pytest.mark.parametrize("following", [False, True])
def test_continue_uses_send_pipeline_and_original_prompt_spinner(following):
    from unittest.mock import patch

    from prompt_toolkit.input import create_pipe_input
    from prompt_toolkit.output import DummyOutput
    from pydantic_ai.messages import UserPromptPart

    from pcode.ui import create_prompt

    save_preferences(retry_attempts="0")

    async def drive():
        release = asyncio.Event()
        started = asyncio.Event()
        calls = []

        async def model(messages, info):
            calls.append(
                [p.content for m in messages for p in m.parts if isinstance(p, UserPromptPart)]
            )
            if len(calls) == 1:
                raise dropped_connection()
            started.set()
            await release.wait()
            yield "done"

        runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
        app = PreviewApp(model="test:local", runtime=runtime, console=Console(file=StringIO()))

        app.typed.send_mode = "queue"

        async def wait(predicate):
            async with asyncio.timeout(5):
                while not predicate():
                    await asyncio.sleep(0.01)

        with create_pipe_input() as pipe:
            session = None

            def prompt(*args, **kwargs):
                nonlocal session
                session = create_prompt(*args, input=pipe, output=DummyOutput(), **kwargs)
                return session

            with patch("pcode.app.create_prompt", prompt):
                task = asyncio.create_task(app.run_async())
                try:
                    await wait(lambda: session is not None and session.app.is_running)
                    pipe.send_text("make the requested change\r")
                    await wait(
                        lambda: app.activity.prompt_state == "failed" and not app.activity.busy
                    )
                    assert app.activity.turn_outcome == "failed"
                    pipe.send_text("/continue\r" + ("next message\r" if following else ""))
                    await asyncio.wait_for(started.wait(), 5)
                    queued = ["next message"] if following else []
                    await wait(
                        lambda: (
                            app.activity.prompt_state == "running"
                            and app.activity.queued_prompts == queued
                        )
                    )
                    assert app.activity.busy
                    assert app.activity.prompt == "make the requested change"
                    assert app.activity.prompt_kind == "user"
                    assert app.activity.prompt_state == "running"
                    fragments = app.activity.status_fragments("⠋", 100)
                    # The row spins for the resent turn without echoing its prompt.
                    assert fragments[0] == ("class:activity.spinner", "⠋ ")
                    assert "make the requested change" not in "".join(t for _, t in fragments)
                    assert app.activity.queued_prompts == (["next message"] if following else [])
                    # A second resend while busy must not queue or steer anything.
                    pipe.send_text("/continue\rdraft")
                    await wait(lambda: session.default_buffer.text == "draft")
                    release.set()
                    await wait(lambda: not app.activity.busy)
                    assert calls[:2] == [
                        ["make the requested change"],
                        ["make the requested change"],
                    ]
                    assert len(calls) == (3 if following else 2)
                    if following:
                        assert calls[2] == ["make the requested change", "next message"]
                    assert app.activity.prompt_state == "done"
                    assert app.activity.turn_outcome == "done"
                    assert session.default_buffer.text == "draft"
                    pipe.send_text("\x15/quit\r")
                    await asyncio.wait_for(task, 5)
                finally:
                    if not task.done():
                        task.cancel()
                    await asyncio.gather(task, return_exceptions=True)
                    runtime.close()

    asyncio.run(drive())


@pytest.mark.parametrize("saved", [False, True])
def test_continue_briefs_interrupted_tool_effects(tmp_path, saved):
    from pydantic_ai.messages import UserPromptPart
    from pydantic_ai.models.function import DeltaToolCall

    from pcode.sessions import SavedSession

    async def drive():
        changed = asyncio.Event()
        effects = []
        prompts = []

        async def model(messages, info):
            sent = [p.content for m in messages for p in m.parts if isinstance(p, UserPromptPart)]
            prompts.append(sent)
            if len(prompts) == 1:
                yield {0: DeltaToolCall(name="change_then_wait", json_args="{}")}
            else:
                yield "checked; already done"

        agent = Agent(FunctionModel(stream_function=model))

        @agent.tool_plain
        async def change_then_wait() -> str:
            effects.append("changed")
            changed.set()
            await asyncio.Event().wait()
            return "unreachable"

        session = (
            SavedSession.create("test:local", tmp_path, tmp_path / "sessions") if saved else None
        )
        runtime = AgentRuntime(agent, session)

        async def turn():
            return [event async for event in runtime.stream("make a change")]

        task = asyncio.create_task(turn())
        try:
            await asyncio.wait_for(changed.wait(), 5)
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
            if saved:
                # The calls that started come back from the journal.
                identity, root = session.info.id, session.directory.parent
                runtime.close()
                session = SavedSession.open(identity, root)
                runtime = AgentRuntime(agent, session)
                await runtime.restore()
            assert runtime.resend_prompt() == "make a change"
            # A briefing that fails before reaching the model still leaves the
            # next /continue a briefing, not a replay of the request.
            refresh = runtime.refresh_context

            async def broken_setup():
                raise OSError("setup failed")

            runtime.refresh_context = broken_setup
            with pytest.raises(OSError):
                [event async for event in runtime.stream(None)]
            runtime.refresh_context = refresh
            assert len(prompts) == 1
            failed = runtime.tree.nodes[runtime.tree.active]
            assert (failed.status, failed.request) == ("failed", "make a change")
            # /continue sends a briefing rather than replaying the request
            # that called the tool, which would have it called again.
            [event async for event in runtime.stream(None)]
            assert effects == ["changed"]
            briefing = prompts[-1][-1]
            assert briefing.startswith("Your previous turn was interrupted")
            assert "- change_then_wait" in briefing
            assert "(no result, interrupted)" in briefing
            assert briefing.endswith("\n\nmake a change")
            # Another /continue asks for the request, not the briefing.
            assert runtime.resend_prompt() == "make a change"
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)
            runtime.close()

    asyncio.run(drive())


def test_failed_resend_setup_does_not_duplicate_original_prompt(tmp_path, monkeypatch):
    from pydantic_ai.messages import UserPromptPart

    from pcode.sessions import SavedSession

    prompts = []

    async def model(messages, info):
        prompts.append(
            [p.content for m in messages for p in m.parts if isinstance(p, UserPromptPart)]
        )
        yield "done"

    session = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)), session)
    try:
        run(runtime, "original request")
        refresh = runtime.refresh_context

        async def broken_setup():
            raise OSError("setup failed")

        monkeypatch.setattr(runtime, "refresh_context", broken_setup)
        with pytest.raises(OSError):
            run(runtime, None)
        monkeypatch.setattr(runtime, "refresh_context", refresh)
        run(runtime, None)
        assert prompts == [["original request"], ["original request"]]
    finally:
        runtime.close()


def test_continue_kind_recorded_for_retry_checkpoint_regenerate_and_interrupted_tools(tmp_path):
    from pydantic_ai.models.function import DeltaToolCall

    from pcode.sessions import SavedSession

    save_preferences(retry_attempts="0")
    calls = 0

    async def model(messages, info):
        nonlocal calls
        calls += 1
        if calls == 1:
            raise dropped_connection()
        if calls == 2:
            yield {0: DeltaToolCall(name="settled_tool", json_args="{}")}
            return
        if calls == 3:
            raise dropped_connection()
        yield f"answer-{calls}"

    agent = Agent(FunctionModel(stream_function=model))

    @agent.tool_plain
    def settled_tool() -> str:
        return "ok"

    session = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
    runtime = AgentRuntime(agent, session)
    try:
        # 1. Fail before anything settles -> /continue retries unanswered request.
        with pytest.raises(ModelAPIError):
            run(runtime, "fix the parser")
        assert runtime.continue_kind() == "retry"

        # 2. Retry settles tool, then fails on next model call -> /continue resumes checkpoint.
        with pytest.raises(ModelAPIError):
            run(runtime, None)
        assert runtime.continue_kind() == "checkpoint"

        # 3. Checkpoint resume completes -> /continue regenerates the final response.
        run(runtime, None)
        assert runtime.continue_kind() == "regenerate"
        run(runtime, None)

        starts = [r for r in session.transcript_records() if r["kind"] == "turn_started"]
        assert [(r.get("continue_kind"), r.get("continuation")) for r in starts] == [
            (None, False),
            ("retry", True),
            ("checkpoint", True),
            ("regenerate", True),
        ]
    finally:
        runtime.close()


def test_controller_continue_emits_continuation_metadata_on_turn_started():
    from pcode.controller import SessionController
    from pcode.ui import Activity

    seen: list[tuple[str, dict]] = []

    class View:
        def turn_started(
            self,
            text: str,
            *,
            echo: bool,
            continuation: bool = False,
            continue_kind: str = "",
        ) -> None:
            seen.append(
                (
                    text,
                    {
                        "echo": echo,
                        "continuation": continuation,
                        "continue_kind": continue_kind,
                    },
                )
            )

        def turn_event(self, event) -> None:
            pass

        def turn_ended(self) -> None:
            pass

        def redraw(self) -> None:
            pass

        def session_changed(self) -> None:
            pass

    class Runtime:
        session = None
        recovery_blocked = None

        def continue_kind(self) -> str:
            return "checkpoint"

        async def stream(self, text):
            assert text is None
            if False:
                yield

    controller = SessionController(View(), Activity(), Runtime())
    asyncio.run(controller.run_turn("fix the parser", continuing=True))
    assert seen == [
        (
            "fix the parser",
            {"echo": True, "continuation": True, "continue_kind": "checkpoint"},
        )
    ]


def test_host_client_kwargs_strip_continuation_metadata_for_older_terminals():
    from pcode.host_protocol import client_kwargs

    raw = {"echo": True, "continuation": True, "continue_kind": "checkpoint"}
    assert client_kwargs("turn_started", raw) == {"echo": True}
    assert client_kwargs("note", raw) is raw


def continuing_controller(output):
    app = PreviewApp(
        model="test:local",
        runtime=StubRuntime(["earlier turn"]),
        console=Console(file=output, width=200),
    )
    app.controller.view.after_command = lambda tag=None: asyncio.sleep(0)  # No editor to flush.
    app.controller.running = True
    app.controller.open_queue()
    return app.controller


async def run_commands(controller):
    """Run the session's command loop until nothing it was sent is left to run."""
    consumer = asyncio.create_task(controller.consume_commands())
    try:
        async with asyncio.timeout(5):
            await controller.holds.until_free(HoldKind.COMMAND)
    finally:
        consumer.cancel()
        await asyncio.gather(consumer, return_exceptions=True)


@pytest.mark.parametrize("name", ["/continue", "/retry"])
def test_continue_waits_for_mcp_servers_rather_than_being_refused(name):
    async def go():
        output = StringIO()
        controller = continuing_controller(output)
        ready = asyncio.Event()
        controller.mcp_servers.start_task("docs", ready.wait(), status="Enabling", cancelled="")
        assert controller.activity.busy
        controller.command(name)
        await run_commands(controller)
        assert controller.activity.queued_modes == ["continue"]
        assert controller.activity.prompt_state == "running"
        assert controller.holds.held(HoldKind.MCP)  # Its turn does not start yet.
        ready.set()
        async with asyncio.timeout(5):
            await controller.queue.message_ready()
        assert controller.activity.queued_modes == ["continue"]
        assert "unavailable" not in output.getvalue()

    asyncio.run(go())


def test_continue_sent_twice_continues_once_without_a_warning():
    async def go():
        output = StringIO()
        controller = continuing_controller(output)
        controller.command("/continue")
        controller.command("/continue")
        await run_commands(controller)
        assert controller.activity.queued_modes == ["continue"]
        # Taken for its turn, which has yet to begin (a reload may hold it up).
        controller.turns.take(controller.queue.take())
        controller.refresh_busy()
        controller.command("/continue")
        await run_commands(controller)
        assert controller.activity.queued_modes == []
        assert "unavailable" not in output.getvalue()

    asyncio.run(go())


def test_continue_after_one_stopped_before_it_began_is_not_taken_for_a_repeat():
    async def go():
        controller = continuing_controller(StringIO())
        controller.command("/continue")
        await run_commands(controller)
        controller.turns.take(controller.queue.take())
        controller.turns.ask_to_stop(Stop.CTRL_C)
        assert not controller._about_to_continue()

    asyncio.run(go())


def test_continue_yet_to_start_goes_along_when_the_session_moves():
    async def go():
        controller = continuing_controller(StringIO())
        controller.command("/continue")
        await run_commands(controller)
        assert controller.queue.take_typed() == [("/continue", COMMAND_MODE)]

    asyncio.run(go())


def test_continue_is_still_refused_while_a_turn_runs():
    async def go():
        output = StringIO()
        controller = continuing_controller(output)
        controller.queue.put("hello", "queue")
        controller.turns.take(controller.queue.take())
        work = controller.turns.run(asyncio.sleep(60))
        controller.refresh_busy()
        controller.command("/continue")
        await run_commands(controller)
        work.cancel()
        assert controller.activity.queued_modes == []
        assert "/continue is unavailable while working" in output.getvalue()

    asyncio.run(go())
