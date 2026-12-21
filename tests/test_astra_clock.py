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
from pcode.models import unlisted_openai_profile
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


def off(effort):
    return {
        "type": "configuration_update",
        "reasoning": {"effort": effort},
        "tools": {"remove": [{"type": "clock"}]},
    }


@pytest.mark.parametrize("starts_persistent", [False, True])
def test_switching_mode_after_the_first_request_uses_configuration_updates(starts_persistent):
    """The API rejects a request-level switch once a window has started (HTTP 400
    "Use a configuration_update to switch to persistent reasoning after the
    first request"); the first request's reasoning and tools must stay put."""
    bodies = []

    def handle(request):
        body = json.loads(request.content)
        bodies.append(body)
        # Like the API: the latest update decides, else the request-level setting.
        updates = [i for i in body["input"] if i.get("type") == "configuration_update"]
        timed = updates[-1] == ON if updates else "experimental" in body.get("reasoning", {})
        return reply(body["stream"], output=[DEADLINE, MESSAGE] if timed else [MESSAGE])

    persistent = {"pcode_persistent": True}
    normal = {"openai_reasoning_effort": "high"}

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            m = openai_model(
                "openai:" + NAME, lambda _: OpenAIProvider(api_key="test", http_client=client)
            )
            params = ModelRequestParameters()
            history = []
            for i, settings in enumerate(
                [persistent, normal, persistent]
                if starts_persistent
                else [normal, persistent, normal]
            ):
                history.append(ModelRequest(parts=[UserPromptPart(f"turn {i}")], run_id=f"r{i}"))
                response = await m.request(history, settings, params)
                response.run_id = f"r{i}"
                history.append(response)
                history = ModelMessagesTypeAdapter.validate_json(
                    ModelMessagesTypeAdapter.dump_json(history)
                )
            first, second, third = bodies
            for body in bodies:
                # Request-level settings never change from the first request's.
                assert ("experimental" in body.get("reasoning", {})) is starts_persistent
                assert ({"type": "clock"} in body.get("tools", [])) is starts_persistent
            updates = [i for i in third["input"] if i.get("type") == "configuration_update"]
            if starts_persistent:
                assert "effort" not in third["reasoning"]
                assert second["input"][-2] == off("high")
                # A persistent run no longer knows the effort the earlier switch
                # off named; any effort is valid there.
                assert updates == [off("medium"), ON]
            else:
                assert "effort" not in second.get("reasoning", {})
                assert third["reasoning"]["effort"] == "high"
                assert updates == [ON, off("high")]
                # Each update opens its run, so the second request prefixes the third.
                assert third["input"][: len(second["input"])] == second["input"]
                assert second["input"][-2] == ON
            assert third["input"][-2] == updates[1]
            # The persistent run's timing items are replayed in later requests.
            assert DEADLINE in third["input"]

    asyncio.run(run())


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
            model = AstraCodexModel(
                NAME, provider=provider, profile=unlisted_openai_profile(OpenAICodexProvider, NAME)
            )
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
                assert {"type": "clock"} not in body["tools"]
                assert state.codex_deadline in body["input"][-1]["content"]
            assert any(i.get("type") == "function_call_output" for i in bodies[1]["input"])
            state.codex_deadline = "2020-01-01T00:00:00Z"
            with pytest.raises(PersistentError, match="expired"):
                await agent.run("check")
            assert len(bodies) == 2

    asyncio.run(run())
