import asyncio
import json
from contextlib import asynccontextmanager
from io import StringIO
from types import SimpleNamespace

from pydantic_ai import Agent
from pydantic_ai.messages import (
    ModelResponse,
    NativeToolCallPart,
    PartEndEvent,
    TextPart,
    ToolCallPart,
)
from pydantic_ai.models.function import DeltaToolCall, FunctionModel, FunctionStreamedResponse
from rich.console import Console

from pcode.app import PreviewApp
from pcode.aside import SideTarget
from pcode.host import OBSERVER_SKIPPED_KINDS
from pcode.host_protocol import EVENT_TYPES
from pcode.live import AgentRuntime
from pcode.response_boundary import ResponseBoundary
from pcode.runtime import Message, ResponseEnd
from pcode.sessions import SavedSession
from pcode.stream_events import EventTranslator


def two_responses(calls):
    async def model(messages, info):
        calls.append(len(messages))
        if len(calls) == 1:
            yield "Checking the answer:"
            yield {0: DeltaToolCall(name="lookup", json_args="{}")}
        else:
            yield "It is 42."

    agent = Agent(FunctionModel(stream_function=model))

    @agent.tool_plain
    def lookup() -> str:
        return "42"

    return agent


def journal(session) -> list[dict]:
    lines = (session.directory / "transcript.jsonl").read_text().splitlines()
    return [json.loads(line) for line in lines]


def test_each_response_end_is_journaled_between_its_text_and_the_next_request(tmp_path):
    async def run():
        session = SavedSession.create("test:local", tmp_path, tmp_path / "sessions")
        runtime = AgentRuntime(two_responses([]), session)
        events = [event async for event in runtime.stream("What is it?")]
        runtime.close()
        return session, events

    session, events = asyncio.run(run())

    # Journal only: an attached client running older code cannot decode a new kind.
    assert not any(isinstance(event, ResponseEnd) for event in events)
    assert "ResponseEnd" not in EVENT_TYPES
    assert "ResponseEnd" in OBSERVER_SKIPPED_KINDS

    kinds = ("Message", "ToolStarted", "ToolSummary", "ResponseEnd", "turn_completed")
    records = [record for record in journal(session) if record["kind"] in kinds]
    order = [record["kind"] for record in records]
    # The text that led into a tool call is followed by a boundary that says
    # so; the text the model stopped on is followed by one with no calls left.
    assert order.index("Message") < order.index("ResponseEnd") < order.index("ToolSummary")
    assert order[-3:] == ["Message", "ResponseEnd", "turn_completed"]
    first, last = (record for record in records if record["kind"] == "ResponseEnd")
    # The function model reports no finish reason, as some providers do not:
    # `tool_calls` is what says whether the model stopped.
    assert (first["finish_reason"], first["tool_calls"], first["state"]) == ("", 1, "complete")
    assert (last["finish_reason"], last["tool_calls"], last["state"]) == ("", 0, "complete")
    assert first["run_id"] == last["run_id"] == records[0]["run_id"]
    assert first["model"]


def test_an_unsaved_run_drops_the_boundary_without_drawing_it():
    async def run():
        runtime = AgentRuntime(two_responses([]))
        return [event async for event in runtime.stream("What is it?")]

    events = asyncio.run(run())

    assert [event.markdown for event in events if isinstance(event, Message)] == [
        "Checking the answer:",
        "It is 42.",
    ]
    assert not any(isinstance(event, ResponseEnd) for event in events)


class ClaudeStream(FunctionStreamedResponse):
    provider_name = "claude"


class Swapping(FunctionModel):
    """A `claude:` model whose provider answers with whatever `served` names."""

    served = "claude-haiku-5-5"

    @property
    def system(self):
        return "claude"

    @asynccontextmanager
    async def request_stream(self, *args, **kwargs):
        async with super().request_stream(*args, **kwargs) as stream:
            stream._model_name = self.served
            stream.__class__ = ClaudeStream
            yield stream


def test_the_session_shows_the_model_that_answered_until_its_own_does(tmp_path):
    from pcode.sessions import read_info

    async def say(messages, info):
        yield "hi"

    model = Swapping(stream_function=say, model_name="claude-opus-5-6")

    async def run():
        session = SavedSession.create("claude:claude-opus-5-6", tmp_path, tmp_path / "sessions")
        runtime = AgentRuntime(Agent(model), session)
        app = PreviewApp(
            workspace=tmp_path,
            model="claude:claude-opus-5-6",
            runtime=runtime,
            console=Console(file=StringIO(), width=120),
        )
        controller = app.controller
        runtime.response_ended = controller.session_model.response_ended

        async def ask():
            async for _ in runtime.stream("hello"):
                pass

        await ask()
        assert controller.served_model == "claude:claude-haiku-5-5"
        assert controller.session_state()["served_model"] == "claude:claude-haiku-5-5"
        assert read_info(session.directory).served_model == "claude:claude-haiku-5-5"
        # A `$MODEL` turn runs on its own choice.
        controller.session_model.turn_started(SideTarget("openai:gpt-5"))
        model.served = "claude-opus-5-6"
        await ask()
        assert controller.served_model == "claude:claude-haiku-5-5"
        controller.session_model.turn_ended()
        await ask()
        assert controller.served_model is None
        assert read_info(session.directory).served_model is None
        # Another choice clears it, and a late answer for the old one is not news.
        model.served = "claude-haiku-5-5"
        await ask()
        for other in ("claude:claude-opus-5-5", "claude:opus", "openai:gpt-6.3-astra"):
            controller.session_model.start_on(other)
            assert controller.served_model is None
            await ask()
            assert controller.served_model is None
        # Shown already, but missing from a new session's file: still saved.
        controller.session_model.start_on("claude:claude-opus-5-6")
        await ask()
        session.info.served_model = None
        await ask()
        assert read_info(session.directory).served_model == "claude:claude-haiku-5-5"
        runtime.close()
        return session

    session = asyncio.run(run())
    ends = [record for record in journal(session) if record["kind"] == "ResponseEnd"]
    assert (ends[0]["model"], ends[0]["requested"]) == ("claude-haiku-5-5", "claude-opus-5-6")
    assert ends[1]["requested"] == ""


def test_a_provider_phase_label_is_kept_on_the_message():
    translator = EventTranslator.__new__(EventTranslator)
    translator.emitted_text = False

    labeled = TextPart("Done.", provider_details={"phase": "final_answer"})
    plain = TextPart("Looking.")
    odd = TextPart("Hm.", provider_details={"phase": 3})

    def messages(part):
        return list(translator.on_part_end(PartEndEvent(index=0, part=part)))

    assert messages(labeled) == [Message("Done.", "final_answer")]
    assert messages(plain) == [Message("Looking.")]
    assert messages(odd) == [Message("Hm.")]


class TypedCallPart(ToolCallPart):
    """Stands in for the subclasses Pydantic AI narrows calls to (`read_file`, ...)."""


def test_typed_calls_count_and_provider_run_calls_do_not():
    emitted = []

    class Context:
        async def emit(self, event):
            emitted.append(event)

    response = ModelResponse(
        parts=[
            TextPart("Checking:"),
            TypedCallPart("read_file", {"path": "a"}),
            ToolCallPart("shell", {"command": "ls"}),
            NativeToolCallPart("web_search", {"query": "x"}),
        ]
    )

    async def run():
        return await ResponseBoundary().after_model_request(
            Context(),
            request_context=SimpleNamespace(model=SimpleNamespace(model_name="test")),
            response=response,
        )

    assert asyncio.run(run()) is response
    assert [event.tool_calls for event in emitted] == [2]
