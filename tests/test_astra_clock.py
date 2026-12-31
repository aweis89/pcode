import asyncio
import json

import httpx2
import pytest
from pydantic_ai.messages import (
    ModelMessagesTypeAdapter,
    ModelRequest,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.models import ModelRequestParameters
from pydantic_ai.providers.openai import OpenAIProvider
from pydantic_ai.providers.openai_codex import OpenAICodexCredentials, OpenAICodexProvider

from pcode.agent import openai_model
from pcode.compaction import reasoning_deadline
from pcode.persistent import AstraCodexModel, PersistentError

NAME = "gpt-6.3-astra"
DEADLINE = {
    "id": "rd_1",
    "type": "reasoning_deadline",
    "deadline": "2026-12-08T14:00:00Z",
    "reason": "activated",
}
OUTPUT = [
    DEADLINE,
    {"id": "ctr_1", "type": "current_time_reminder", "current_time": "2026-12-07T14:00:00Z"},
    {"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "encrypted"},
    {"type": "clock_call", "id": "cc_1", "call_id": "call_1"},
    {
        "type": "clock_call_output",
        "id": "cco_1",
        "call_id": "call_1",
        "output": "2026-12-07T14:20:00Z",
    },
    {
        "type": "function_call",
        "id": "fc_2",
        "call_id": "call_2",
        "name": "check",
        "arguments": "{}",
        "status": "completed",
    },
]


def reply(stream, expired=False, output=OUTPUT):
    status = "incomplete" if expired else "completed"
    body = dict(
        id="resp_1",
        object="response",
        model=NAME,
        created_at=1796652000,
        status=status,
        output=[] if expired else output,
        store=False,
    )
    if expired:
        body["incomplete_details"] = {"reason": "reasoning_deadline_exceeded"}
    if not stream:
        return httpx2.Response(200, json=body)
    events = [
        dict(type="response.created", response={**body, "status": "in_progress", "output": []})
    ]
    for i, item in enumerate(body["output"]):
        for event in ("added", "done"):
            events.append(dict(type="response.output_item." + event, output_index=i, item=item))
    events.append(dict(type="response." + status, response=body))
    return httpx2.Response(
        200,
        headers={"content-type": "text/event-stream"},
        text="".join(
            "data: " + json.dumps(dict(event, sequence_number=i)) + "\n\n"
            for i, event in enumerate(events)
        ),
    )


@pytest.mark.parametrize("failure", [None, "expired", "unsupported"])
def test_clock_round_trip(failure):
    bodies = []

    def handle(request):
        body = json.loads(request.content)
        bodies.append(body)
        if failure == "unsupported":
            return httpx2.Response(400, json={"detail": "Unsupported tool type: clock"})
        return reply(body["stream"], failure == "expired")

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            m = openai_model(
                "openai:" + NAME, lambda _: OpenAIProvider(api_key="test", http_client=client)
            )
            history = [ModelRequest(parts=[UserPromptPart("check")])]
            settings = {
                "pcode_persistent": True,
                "openai_reasoning_effort": "high",
                "openai_reasoning_summary": "auto",
            }
            params = ModelRequestParameters()
            if failure:
                with pytest.raises(
                    PersistentError, match="expired" if failure == "expired" else "clock"
                ):
                    await m.request(history, settings, params)
                return
            response = await m.request(history, settings, params)
            history.append(response)
            history = ModelMessagesTypeAdapter.validate_json(
                ModelMessagesTypeAdapter.dump_json(history)
            )
            assert reasoning_deadline(history)["item"] == DEADLINE
            history.append(
                ModelRequest(parts=[ToolReturnPart("check", "ok", tool_call_id="call_2")])
            )
            await m.request(history, settings, params)
            await m.request(history, {"openai_reasoning_effort": "high"}, params)
            for body in bodies[:2]:
                assert body["reasoning"]["experimental"] == {"persistent": {"deadline": "24h"}}
                assert body["reasoning"]["summary"] == "auto"
                assert "effort" not in body["reasoning"]
                assert {"type": "clock"} in body["tools"]
                assert "reasoning.encrypted_content" in body["include"]
            replay = bodies[1]["input"][1:]
            assert [i["type"] for i in replay] == [i["type"] for i in OUTPUT] + [
                "function_call_output"
            ]
            assert replay[2]["encrypted_content"] == "encrypted"
            assert replay[0] == DEADLINE
            assert "clock" not in json.dumps(bodies[2])
            assert "reasoning_deadline" not in json.dumps(bodies[2])

            compacted = ModelRequest(
                parts=[UserPromptPart("summary")],
                metadata={"pcode_deadline": reasoning_deadline(history)},
            )
            await m.request([compacted], settings, params)
            assert bodies[-1]["input"][-1] == DEADLINE
            history[1].provider_name = "other"
            for part in history[1].parts:
                part.provider_name = "other"
            compacted.metadata["pcode_deadline"] = reasoning_deadline(history)
            await m.request([compacted, *history], settings, params)
            assert "reasoning_deadline" not in json.dumps(bodies[-1])

    asyncio.run(run())


MESSAGE = {
    "type": "message",
    "id": "msg_1",
    "role": "assistant",
    "status": "completed",
    "content": [{"type": "output_text", "text": "done", "annotations": []}],
}
ON = {
    "type": "configuration_update",
    "reasoning": {"experimental": {"persistent": {"deadline": "24h"}}},
    "tools": {"add": [{"definition": {"type": "clock"}}]},
}
SWITCH_ERROR = (
    "Use a configuration_update to switch to persistent reasoning after the first request."
)


def astra(body):
    """The rules live probes of the Responses API showed for replayed windows.

    A deadline before any model output opens the window in Persistent mode,
    which then needs request-level reasoning and the clock. Any later deadline
    needs a switch on ahead of it. Returns the error, or whether this request
    is persistent.
    """
    items = body["input"]
    start = next(
        (
            i
            for i, x in enumerate(items)
            if x.get("role") == "assistant" or x.get("type") in ("reasoning", "function_call")
        ),
        len(items),
    )
    opens = any(x.get("type") == "reasoning_deadline" for x in items[:start])
    top = "experimental" in body.get("reasoning", {})
    clock = {"type": "clock"} in body.get("tools", [])
    if top != opens and start < len(items):
        return SWITCH_ERROR if top else "Include a hosted clock", None
    if clock != top:
        return "The hosted clock requires persistent reasoning.", None
    switched = False
    for x in items[start:]:
        switched = switched or x == ON
        if x.get("type") == "reasoning_deadline" and not (opens or switched):
            return SWITCH_ERROR, None
    return None, top or ON in items


@pytest.mark.parametrize("starts_persistent", [False, True])
def test_switching_to_persistent_after_the_first_request(starts_persistent):
    """Turning /persistent on after a normal turn was a 400 (SWITCH_ERROR)."""
    bodies = []

    def handle(request):
        body = json.loads(request.content)
        bodies.append(body)
        error, persistent = astra(body)
        if error:
            return httpx2.Response(400, json={"error": {"message": error}})
        last = body["input"][-1]
        if persistent and last.get("role") == "user":
            return reply(body["stream"], output=[DEADLINE, OUTPUT[-1]])
        return reply(body["stream"], output=[MESSAGE])

    persistent = {"pcode_persistent": True}
    normal = {"openai_reasoning_effort": "high"}
    modes = (
        [persistent, normal, persistent]
        if starts_persistent
        else [normal, persistent, normal, persistent]
    )

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            m = openai_model(
                "openai:" + NAME, lambda _: OpenAIProvider(api_key="test", http_client=client)
            )
            params = ModelRequestParameters()
            history = []
            for i, settings in enumerate(modes):
                history.append(ModelRequest(parts=[UserPromptPart(f"turn {i}")], run_id=f"r{i}"))
                while True:
                    response = await m.request(history, settings, params)
                    response.run_id = f"r{i}"
                    history.append(response)
                    history = ModelMessagesTypeAdapter.validate_json(
                        ModelMessagesTypeAdapter.dump_json(history)
                    )
                    if not response.tool_calls:
                        break
                    history.append(
                        ModelRequest(
                            parts=[ToolReturnPart("check", "ok", tool_call_id="call_2")],
                            run_id=f"r{i}",
                        )
                    )

    asyncio.run(run())
    persistent_bodies = [b for b in bodies if astra(b)[1]]
    assert len(persistent_bodies) == 4
    for body in bodies:
        if not astra(body)[1]:
            assert "clock" not in json.dumps(body)
            assert "reasoning_deadline" not in json.dumps(body)
    if starts_persistent:
        # The window opened persistent, so its deadline stays replayed up front.
        assert DEADLINE in bodies[-1]["input"]
        assert ON not in bodies[-1]["input"]
    else:
        # Each persistent request switches once, before its run's prompt, the
        # same place on the run's tool-result continuation.
        for first, then in (bodies[1:3], bodies[4:6]):
            assert first["input"].count(ON) == then["input"].count(ON) == 1
            assert then["input"][: len(first["input"])] == first["input"]
            assert first["input"][-2] == ON
        # An earlier persistent run's deadline is not replayed ahead of the switch.
        assert bodies[-1]["input"].count(DEADLINE) == 1


def test_switch_precedes_the_prompt_of_a_request_without_a_run_id():
    """Harness's in-context compaction request has no run id after a response."""
    bodies = []

    def handle(request):
        body = json.loads(request.content)
        bodies.append(body)
        error, _ = astra(body)
        if error:
            return httpx2.Response(400, json={"error": {"message": error}})
        return reply(body["stream"], output=[MESSAGE])

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            m = openai_model(
                "openai:" + NAME, lambda _: OpenAIProvider(api_key="test", http_client=client)
            )
            params = ModelRequestParameters()
            history = [ModelRequest(parts=[UserPromptPart("turn 0")], run_id="r0")]
            response = await m.request(history, {"openai_reasoning_effort": "high"}, params)
            response.run_id = "r0"
            history += [response, ModelRequest(parts=[UserPromptPart("summarize")])]
            await m.request(history, {"pcode_persistent": True}, params)

    asyncio.run(run())
    assert bodies[-1]["input"][-2] == ON
    assert bodies[-1]["input"][-1]["role"] == "user"


def test_codex_uses_local_budget_instead_of_hosted_clock():
    from types import SimpleNamespace

    from pydantic_ai import Agent

    from pcode.compaction import ContextTracking
    from pcode.preferences import apply_effort
    from pcode.turn import TurnContext

    bodies = []

    def handle(request):
        body = json.loads(request.content)
        bodies.append(body)
        return reply(body["stream"], output=OUTPUT[-1:])

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            provider = OpenAICodexProvider(
                credentials=OpenAICodexCredentials(
                    access_token="test", refresh_token="test", account_id="test"
                ),
                http_client=client,
            )
            model = AstraCodexModel(NAME, provider=provider)
            state = TurnContext()
            agent = Agent(model, capabilities=[ContextTracking(SimpleNamespace(), state)])
            apply_effort(agent, "openai-codex:" + NAME, "persistent")

            @agent.tool_plain
            def check() -> str:
                return "ok"

            # Stop after the second request; the mock always returns another check.
            from pydantic_ai.exceptions import UsageLimitExceeded
            from pydantic_ai.usage import UsageLimits

            with pytest.raises(UsageLimitExceeded):
                await agent.run("check", usage_limits=UsageLimits(request_limit=2))
            assert len(bodies) == 2
            assert state.codex_deadline
            for body in bodies:
                assert body["reasoning"]["effort"] == "disabled"
                assert "experimental" not in body["reasoning"]
                assert {"type": "clock"} not in body.get("tools", [])
                assert state.codex_deadline in body["input"][-1]["content"]
            assert any(i.get("type") == "function_call_output" for i in bodies[1]["input"])
            state.codex_deadline = "2020-01-01T00:00:00Z"
            with pytest.raises(PersistentError, match="expired"):
                await agent.run("check")
            assert len(bodies) == 2

    asyncio.run(run())


def test_other_openai_models_stay_strings_for_pydantic_ai():
    assert openai_model("openai:gpt-6.2-astra") == "openai:gpt-6.2-astra"


def test_a_clock_call_cut_off_before_its_output_is_not_replayed():
    bodies = []

    def handle(request):
        bodies.append(json.loads(request.content))
        return reply(bodies[-1]["stream"], output=OUTPUT[:4])

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            m = openai_model(
                "openai:" + NAME, lambda _: OpenAIProvider(api_key="test", http_client=client)
            )
            settings, params = {"pcode_persistent": True}, ModelRequestParameters()
            history = [ModelRequest(parts=[UserPromptPart("check")])]
            history.append(await m.request(history, settings, params))
            history.append(ModelRequest(parts=[UserPromptPart("go on")]))
            await m.request(history, settings, params)

    asyncio.run(run())
    assert DEADLINE in bodies[-1]["input"]
    assert "clock_call" not in json.dumps(bodies[-1]["input"])
