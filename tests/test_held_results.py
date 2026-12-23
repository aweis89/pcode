"""Waits that hold back other results just after a mid-turn message."""

import asyncio
import json
import shlex
import sys

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import (
    FunctionToolCallEvent,
    FunctionToolResultEvent,
    ToolCallPart,
    ToolReturnPart,
)
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from test_background_delegation import Harness, delegate, last_request_text
from test_retry import dropped_connection

from pcode import held_results
from pcode.agent import create_coder
from pcode.held_results import STEPS_AFTER_MESSAGE, HeldResults
from pcode.live import AgentRuntime
from pcode.steering import Steering

HELD = "this wait was holding back your other results"
SLEEPER = f"{shlex.quote(sys.executable)} -c 'import time; time.sleep(60)'"
START = ("shell", {"command": SLEEPER, "background": True})
WAIT = ("wait_for_job", {"job_id": "j1", "timeout": 3})
LIST = ("list_jobs", {})


@pytest.fixture(autouse=True)
def short_grace(monkeypatch):
    monkeypatch.setattr(held_results, "GRACE_SECONDS", 0.2)


def run_steps(tmp_path, steps, *, message_at=1, fail_at=None):
    """Run one model step per entry; the message arrives while step `message_at` generates.

    Returns each step's results, by tool name.
    """
    pending = []
    results = []
    failed = []

    async def model(messages, info):
        step = len(results)
        if step == fail_at and not failed:
            failed.append(step)
            raise dropped_connection()
        results.append(
            [(p.tool_name, str(p.content)) for p in messages[-1].parts if hasattr(p, "tool_name")]
        )
        if step == message_at:
            pending.append("Tell the other session")
        if step < len(steps):
            for index, (name, args) in enumerate(steps[step]):
                yield {index: DeltaToolCall(name=name, json_args=json.dumps(args))}
        else:
            yield "Done."

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    )

    def take():
        taken, pending[:] = list(pending), []
        return taken

    runtime.take_steering = take
    runtime.has_steering = lambda: bool(pending)

    async def run():
        async with asyncio.timeout(30):
            async for _ in runtime.stream("go"):
                pass

    try:
        asyncio.run(run())
        assert runtime.jobs.get("j1").running
    finally:
        runtime.jobs.stop_all()
    assert bool(failed) == (fail_at is not None)
    return [dict(step) for step in results[1:]]


def test_a_wait_beside_a_finished_call_ends_early_after_a_message(tmp_path):
    results = run_steps(tmp_path, [[START], [LIST], [LIST, WAIT]])
    assert HELD in results[2]["wait_for_job"]
    assert "[j1 · running · pid " in results[2]["wait_for_job"]
    assert "j1" in results[2]["list_jobs"]


def test_a_foreground_command_ends_early_too(tmp_path):
    steps = [[START], [LIST], [LIST, ("shell", {"command": SLEEPER, "timeout": 3})]]
    result = run_steps(tmp_path, steps)[2]["shell"]
    # Named, because calling `shell` again would run the command twice.
    assert HELD in result and 'To wait again after that, call wait_for_job("j2")' in result


def test_a_readiness_wait_is_told_to_keep_its_pattern(tmp_path):
    ready = ("wait_for_job", {**WAIT[1], "until_output": "ready"})
    results = run_steps(tmp_path, [[START], [LIST], [LIST, ready]])
    assert "passing the same until_output" in results[2]["wait_for_job"]


def test_an_edit_queued_behind_a_wait_does_not_start_under_the_command(tmp_path):
    edit = ("write_file", {"path": "a.txt", "content": "a"})
    results = run_steps(tmp_path, [[START], [LIST], [LIST, WAIT, edit]])
    assert "The wait ended after" in results[2]["wait_for_job"]
    assert (tmp_path / "a.txt").exists()


def test_without_a_message_the_wait_runs_its_course(tmp_path):
    results = run_steps(tmp_path, [[START], [LIST, WAIT]], message_at=None)
    assert "The wait ended after" in results[1]["wait_for_job"]


@pytest.mark.parametrize(
    "beside",
    [
        [],
        [("message_user", {"message": "On it."})],
    ],
)
def test_a_wait_that_holds_nothing_back_is_left_alone(tmp_path, beside):
    results = run_steps(tmp_path, [[START], [LIST], [*beside, WAIT]])
    assert "The wait ended after" in results[2]["wait_for_job"]


def test_a_refused_call_is_a_result_worth_delivering(tmp_path):
    """Bad arguments never reach the tool hooks, but the model still has to hear of them."""
    results = run_steps(tmp_path, [[START], [LIST], [("read_file", {"offset": "x"}), WAIT]])
    assert HELD in results[2]["wait_for_job"]


def test_the_rule_ends_a_few_steps_after_the_message(tmp_path):
    steps = [[START], [LIST], *[[LIST]] * STEPS_AFTER_MESSAGE, [LIST, WAIT]]
    assert "The wait ended after" in run_steps(tmp_path, steps)[-1]["wait_for_job"]


def test_the_rule_survives_a_retried_request(tmp_path, monkeypatch):
    """The retry is a new run whose history already holds the message."""
    monkeypatch.setattr("pcode.retries.RETRY_DELAY", 0)
    results = run_steps(tmp_path, [[START], [LIST], [LIST, WAIT]], fail_at=2)
    assert HELD in results[2]["wait_for_job"]


def test_several_waits_end_together_and_only_when_nothing_else_runs():
    def call(name):
        return FunctionToolCallEvent(ToolCallPart(name, {}, tool_call_id=name))

    def result(name):
        return FunctionToolResultEvent(ToolReturnPart(name, "ok", tool_call_id=name))

    async def run():
        held = HeldResults()
        held.message_delivered()

        async def events():
            for name in ("quick", "slow", "wait1", "wait2"):
                yield call(name)
            yield result("quick")
            yield result("slow")

        stream = held.watch(events())
        for _ in range(5):
            await anext(stream)
        # `slow` is still running, so ending the waits would deliver nothing.
        held.wait_should_end("wait1"), held.wait_should_end("wait2")
        await asyncio.sleep(0.3)
        assert not held.wait_should_end("wait1")
        await anext(stream)
        assert not held.wait_should_end("wait1")
        await asyncio.sleep(0.3)
        assert held.wait_should_end("wait1") and held.wait_should_end("wait2")
        await stream.aclose()
        assert held.steps_left == STEPS_AFTER_MESSAGE - 1

    asyncio.run(run())


def test_closing_a_step_or_starting_a_new_prompt_leaves_nothing_behind(tmp_path):
    async def run():
        held = HeldResults()
        held.message_delivered()

        async def events():
            yield FunctionToolCallEvent(ToolCallPart("wait", {}, tool_call_id="wait"))
            yield FunctionToolCallEvent(ToolCallPart("other", {}, tool_call_id="other"))

        steering = Steering(list, held_results=held)
        stream = steering.wrap_run_event_stream(None, stream=events())
        await anext(stream)
        await stream.aclose()
        assert held == HeldResults(steps_left=STEPS_AFTER_MESSAGE - 1)

        async def model(messages, info):
            yield "Done."

        runtime = AgentRuntime(Agent(FunctionModel(stream_function=model)))
        runtime.context.held_results.message_delivered()
        async for _ in runtime.stream("A new prompt"):
            pass
        assert runtime.context.held_results.steps_left == 0

    asyncio.run(run())


def test_a_foreground_delegation_moves_to_the_background(tmp_path):
    async def run():
        h = Harness()
        requests = []

        async def model(messages, info):
            requests.append(last_request_text(messages))
            if len(requests) == 1:
                h.steering.append("Tell the other session")
                yield {0: DeltaToolCall(name="lookup", json_args="{}", tool_call_id="first")}
            elif len(requests) == 2:
                yield {0: DeltaToolCall(name="lookup", json_args="{}", tool_call_id="second")}
                yield {1: delegate()}
            elif len(requests) == 3:
                h.gate.set()
                yield "Told them"
            else:
                yield "Final answer"

        agent = h.runtime.agent
        agent.tool_plain(lambda: "found it", name="lookup")
        with agent.override(model=FunctionModel(stream_function=model)):
            async with asyncio.timeout(10):
                async for _ in h.runtime.stream("Explore"):
                    pass
        assert "found it" in requests[2]
        assert "this delegation was holding back your other results" in requests[2]
        assert "CHILD REPORT" in requests[3]

    asyncio.run(run())
