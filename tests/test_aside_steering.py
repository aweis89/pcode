"""Follow-ups sent while a /btw answer is still running."""

import asyncio
from io import StringIO
from types import SimpleNamespace

import pytest
from pydantic_ai import Agent, Tool
from pydantic_ai.messages import ToolReturnPart, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from rich.console import Console

from pcode.app import PreviewApp
from pcode.aside import ASIDE_TIMEOUT_SECONDS, Aside, quoted_steer
from pcode.live import AgentRuntime
from pcode.remote import RemoteSideQuestions
from pcode.steering import SIDE_STEERING_REMINDER


class Side:
    """A side answer that calls a tool, which blocks until released, then concludes."""

    def __init__(self) -> None:
        self.in_tool = asyncio.Event()
        self.release = asyncio.Event()
        self.last_request = asyncio.Event()
        self.finish = asyncio.Event()
        self.finish.set()
        self.requests: list[list[str]] = []

        async def look() -> str:
            self.in_tool.set()
            await self.release.wait()
            return "seen"

        async def model(messages, info):
            last = messages[-1].parts
            prompts = [str(p.content) for p in last if isinstance(p, UserPromptPart)]
            self.requests.append(prompts)
            if any(isinstance(part, ToolReturnPart) for part in last):
                self.last_request.set()
                await self.finish.wait()
                yield "Done."
            elif "look" in prompts[0]:
                yield "Looking."
                yield {0: DeltaToolCall(name="look", json_args="{}")}
            else:
                yield "Follow-up answer."

        self.app = PreviewApp(
            model="test:local",
            runtime=AgentRuntime(
                Agent(FunctionModel(stream_function=model), tools=[Tool(look)]), None
            ),
            console=Console(file=StringIO(), width=140),
        )
        self.questions = self.app.controller.side_questions

    @property
    def output(self) -> str:
        return self.app.transcript.console.file.getvalue()

    async def start(self):
        await self.questions.start("look around")
        await asyncio.wait_for(self.in_tool.wait(), 30)
        return self.app.asides.items[0]

    async def settle(self) -> None:
        async with asyncio.timeout(30):
            while self.app.asides.running:
                await asyncio.sleep(0.01)


def test_a_follow_up_steers_the_running_answer():
    async def run():
        side = Side()
        aside = await side.start()
        side.questions.follow_up(aside.thread, "only the tests")
        assert aside.steers == ["only the tests"]
        side.release.set()
        await side.settle()
        assert side.requests[1] == ["only the tests", SIDE_STEERING_REMINDER]
        # One answer, showing the message where the model got it.
        assert side.app.asides.items == [aside] and not aside.steers
        assert aside.answer == f"Looking.\n\n{quoted_steer('only the tests')}\n\nDone."
        # A follow-up continues a history that has it.
        assert "only the tests" in str(aside.reply.messages) or aside.recorded

    asyncio.run(run())


def test_a_steer_the_answer_ended_before_taking_becomes_a_follow_up():
    async def run():
        side = Side()
        side.finish.clear()
        aside = await side.start()
        side.release.set()
        await asyncio.wait_for(side.last_request.wait(), 5)
        side.questions.follow_up(aside.thread, "too late?")
        side.finish.set()
        await side.settle()
        asked = side.app.asides.thread(aside.thread)
        assert [item.question for item in asked] == ["look around", "too late?"]
        assert asked[1].answer == "Follow-up answer." and asked[1].parent == aside.id
        assert "too late?" not in aside.answer

    asyncio.run(run())


def test_queued_follow_ups_wait_and_run_in_order():
    async def run():
        side = Side()
        aside = await side.start()
        side.questions.follow_up(aside.thread, "first", "queue")
        side.questions.follow_up(aside.thread, "second", "queue")
        assert aside.queued == ["first", "second"] and not aside.steers
        side.release.set()
        await side.settle()
        asked = [item.question for item in side.app.asides.thread(aside.thread)]
        assert asked == ["look around", "first", "second"]

    asyncio.run(run())


def test_stopping_the_answer_drops_what_was_waiting_and_says_so():
    async def run():
        side = Side()
        aside = await side.start()
        side.questions.follow_up(aside.thread, "never mind this")
        side.questions.cancel()
        # The text would go down with the answer, so it is refused instead.
        with pytest.raises(ValueError, match="stop first"):
            side.questions.follow_up(aside.thread, "and this")
        await side.settle()
        await asyncio.sleep(0)
        assert aside.status == "cancelled" and len(side.app.asides.items) == 1
        assert "Not sent: never mind this" in side.output

    asyncio.run(run())


def test_a_steer_the_model_took_is_kept_when_the_answer_is_stopped():
    async def run():
        side = Side()
        side.finish.clear()
        aside = await side.start()
        side.questions.follow_up(aside.thread, "only the tests")
        side.release.set()
        await asyncio.wait_for(side.last_request.wait(), 5)
        side.questions.cancel()
        await side.settle()
        assert aside.status == "cancelled" and not aside.steers
        assert aside.answer == f"Looking.\n\n{quoted_steer('only the tests')}"

    asyncio.run(run())


@pytest.mark.parametrize("steerable", [False, True])
def test_a_terminal_steers_only_through_a_host_that_can(steerable):
    warnings = []

    async def refuse(*args):
        raise ValueError("Wait for this answer to stop first")

    async def run():
        view = SimpleNamespace(warning=warnings.append)
        remote = RemoteSideQuestions(SimpleNamespace(view=view, query=refuse))
        remote.asides.items.append(aside := Aside("why?"))
        remote.steerable = steerable
        if not steerable:
            # Refused here, before the draft is cleared.
            with pytest.raises(ValueError, match="Wait for this answer first"):
                remote.follow_up(aside.thread, "and this")
            return
        remote.follow_up(aside.thread, "and this")
        await asyncio.sleep(0.01)

    asyncio.run(run())
    assert warnings == (
        ["Wait for this answer to stop first. Not sent: and this"] if steerable else []
    )


def test_another_model_waits_since_a_running_answer_cannot_switch(monkeypatch):
    async def run():
        side = Side()
        aside = await side.start()
        monkeypatch.setattr(side.app.controller.effort, "check", lambda target: None)
        side.questions.follow_up(aside.thread, "+low compare")
        assert aside.queued == ["+low compare"] and not aside.steers
        side.questions.cancel()
        await side.settle()

    asyncio.run(run())


def test_steering_restarts_the_time_limit():
    async def run():
        side = Side()
        aside = await side.start()
        # Read the deadline rather than outwait a short one: a slow runner misses that.
        limit = side.app.asides._limits[aside.id]
        now = asyncio.get_running_loop().time()
        limit.reschedule(now + 60)  # Most of the time is used up.
        side.questions.follow_up(aside.thread, "keep going")
        assert limit.when() >= now + ASIDE_TIMEOUT_SECONDS
        side.release.set()
        await side.settle()
        assert aside.status == "answered"

    asyncio.run(run())


def test_a_quoted_steer_keeps_every_line_in_the_quote():
    assert quoted_steer("one\n\ntwo") == "> **You:** one\n>\n> two"
