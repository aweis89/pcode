import asyncio
import json

from pydantic_ai import Agent
from pydantic_ai.messages import ToolReturnPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from pydantic_ai.usage import RunUsage, UsageLimits

from pcode.agent import create_agent, create_coder
from pcode.ext import ExtensionAPI, ExtensionUI

# Past the parent's spent default of 50 and the worker's former cap of 120.
LONG_CHILD_REQUESTS = 130


def test_worker_has_its_own_uncapped_budget_and_no_timeout(tmp_path):
    from pydantic_ai_harness.sub_agents import SubAgents

    coder = create_coder(tmp_path)
    (worker,) = next(c for c in coder.capabilities if isinstance(c, SubAgents)).agents
    # `usage_limits` must be present: it is what gives the child its own counter.
    assert worker.usage_limits == UsageLimits(request_limit=None)
    assert worker.timeout_seconds is None


def test_child_runs_past_the_parents_near_exhausted_request_budget(tmp_path):
    (tmp_path / "sample.txt").write_text("evidence")
    child_requests = 0

    async def model(messages, info):
        nonlocal child_requests
        # Workers can delegate too, so tell them apart by their own instructions.
        if "You are a general-purpose worker." not in info.instructions:
            if any(isinstance(part, ToolReturnPart) for msg in messages for part in msg.parts):
                yield "Done"
                return
            yield {
                0: DeltaToolCall(
                    name="delegate_task",
                    json_args=json.dumps({"agent_name": "worker", "task": "Read"}),
                )
            }
            return
        child_requests += 1
        if child_requests < LONG_CHILD_REQUESTS:
            yield {0: DeltaToolCall(name="read_file", json_args='{"path":"sample.txt"}')}
            return
        yield "Found evidence"

    agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    usage = RunUsage(requests=50)
    result = asyncio.run(
        agent.run("Explore", usage=usage, usage_limits=UsageLimits(request_limit=None))
    )
    assert result.output == "Done"
    # The parent starts 50 requests in, which is the library's default cap. The
    # child is unaffected and uncapped: it runs to its own stopping point.
    assert child_requests == LONG_CHILD_REQUESTS
    # The child counts against its own budget while it runs; Harness adds its
    # requests to the parent's ledger once it ends. pcode's turns set no request
    # cap, so that total cannot end the turn. Tokens aggregate the same way (see
    # tests/test_delegation_cache.py).
    assert result.usage.requests == 52 + LONG_CHILD_REQUESTS
    assert usage.input_tokens == result.usage.input_tokens


def test_extension_delegate_runs_past_the_parents_spent_request_budget(tmp_path, monkeypatch):
    """A delegate registered without `usage_limits` must not inherit the parent's ledger.

    Regression: the browser delegate shared the parent run's usage counter under
    the library's default 50-request cap, so a long session raised
    `UsageLimitExceeded` inside the delegation. With no budget of its own,
    Harness propagates that instead of steering the parent, aborting the turn.
    """
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    child = Agent(name="helper", description="Helps out", instructions="Help.")

    @child.tool_plain
    def look() -> str:
        """Look at something."""
        return "evidence"

    api = ExtensionAPI("mine", tmp_path, ExtensionUI())
    api.subagent(child)
    (delegate,) = api.subagents
    assert delegate.usage_limits == UsageLimits(request_limit=None)
    child_requests = 0

    async def model(messages, info):
        nonlocal child_requests
        if any(tool.name == "delegate_task" for tool in info.function_tools):
            if any(isinstance(part, ToolReturnPart) for msg in messages for part in msg.parts):
                yield "Done"
                return
            yield {
                0: DeltaToolCall(
                    name="delegate_task",
                    json_args=json.dumps({"agent_name": "helper", "task": "Look"}),
                )
            }
            return
        child_requests += 1
        if child_requests <= 50:
            yield {0: DeltaToolCall(name="look", json_args="{}")}
            return
        yield "Found evidence"

    agent = create_agent("test", tmp_path, subagents=[delegate])
    usage = RunUsage(requests=50)
    result = asyncio.run(
        agent.run(
            "Explore",
            model=FunctionModel(stream_function=model),
            usage=usage,
            usage_limits=UsageLimits(request_limit=None),
        )
    )
    # The parent starts 50 requests in, which is the library's default cap. The
    # child runs to its own stopping point and the turn survives.
    assert result.output == "Done"
    assert child_requests == 51
