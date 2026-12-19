"""Only the private, validated portion of an answered request is reusable."""

import asyncio
from copy import deepcopy
from datetime import timedelta
from types import SimpleNamespace

from pydantic_ai.messages import (
    ModelRequest,
    ModelResponse,
    ToolCallPart,
    ToolReturnPart,
    UserPromptPart,
)

from pcode import retries


def pair(i, content):
    return [
        ModelResponse(
            [ToolCallPart("lookup", {"n": i}, tool_call_id=str(i))], duration=timedelta(seconds=1)
        ),
        ModelRequest([ToolReturnPart("lookup", content, tool_call_id=str(i))]),
    ]


def test_only_appended_pairs_are_copied_and_validated(monkeypatch):
    sizes = []
    validate = retries.is_provider_valid

    def counted(messages):
        sizes.append(len(messages))
        return validate(messages)

    monkeypatch.setattr(retries, "is_provider_valid", counted)
    checkpoint = retries.RequestCheckpoint()
    shared = {"result": [1]}
    request = SimpleNamespace(messages=[ModelRequest([UserPromptPart("hi")])])
    ctx = SimpleNamespace(run_step=1)

    async def send(request_context):
        await checkpoint.before_model_request(ctx, request_context)

    async def run():
        for i in range(10):
            await checkpoint.wrap_model_request(ctx, request_context=request, handler=send)
            assert checkpoint.messages is None
            request.messages.extend(pair(i, shared))
            ctx.run_step += 1
        await send(request)

    asyncio.run(run())
    assert sizes == [1] + [2] * 10
    saved = checkpoint.messages
    assert saved == request.messages
    assert saved[2].parts[0].content is saved[-1].parts[0].content
    shared["result"].append(2)
    request.messages[1].parts[0].args["n"] = -1
    assert saved[2].parts[0].content == {"result": [1]}
    assert saved[1].parts[0].args == {"n": 0}


def test_nested_mutation_alias_split_and_invalid_boundary():
    shared = {"result": [1]}
    messages = [*pair(1, shared), *pair(2, shared)]
    previous = retries._checkpoint(messages, None)
    messages[-1].parts[0].content = deepcopy(shared)
    messages[0].parts[0].args["n"] = True  # equal but a different type
    current = retries._checkpoint(messages, previous)
    assert current[0].parts[0].args["n"] is True
    assert current[1].parts[0].content is not current[-1].parts[0].content
    assert current[2] is previous[2]
    messages[1].parts[0].tool_call_id = "orphan"
    assert retries._checkpoint(messages, current) is None
    assert retries._checkpoint(messages[2:], current) == messages[2:]
    assert retries._checkpoint([*messages[2:], messages[-1]], current[2:]) is None


def test_tool_payload_of_message_attributes_has_deepcopy_aliases():
    request = ModelRequest([UserPromptPart("hi")])
    previous = retries._checkpoint([request], None)
    messages = [request, *pair(1, vars(request))]
    saved = retries._checkpoint(messages, previous)
    assert saved == deepcopy(messages)
    payload = saved[-1].parts[0].content
    # deepcopy restores a dataclass from a copy of its state, not that dict itself.
    assert payload["parts"] is saved[0].parts
    payload.clear()
    assert saved[0] == request


def test_a_read_checkpoint_never_becomes_shared_with_another_attempt():
    checkpoint = retries.RequestCheckpoint()
    ctx = SimpleNamespace(run_step=1)
    request = SimpleNamespace(messages=pair(1, ["result"]))

    async def read(request_context):
        await checkpoint.before_model_request(ctx, request_context)
        return checkpoint.messages

    exposed = asyncio.run(checkpoint.wrap_model_request(ctx, request_context=request, handler=read))
    other = asyncio.run(read(request))
    exposed[-1].parts[0].content.clear()
    assert other[-1].parts[0].content == ["result"]
