import asyncio
import json

from pydantic import BaseModel
from pydantic_ai import Agent
from pydantic_ai.messages import ModelResponse, TextPart, ToolCallPart, ToolReturnPart
from pydantic_ai.models.function import FunctionModel

from pcode.tool_args import StringifiedArgs, decode_stringified


class Item(BaseModel):
    content: str


SCHEMA = {
    "type": "object",
    "properties": {
        "items": {"type": "array", "items": {"$ref": "#/$defs/Item"}},
        "item": {"$ref": "#/$defs/Item"},
        "maybe": {"anyOf": [{"type": "array"}, {"type": "null"}]},
        "text": {"type": "string"},
        "either": {"anyOf": [{"type": "array"}, {"type": "string"}]},
        "loose": {"anyOf": [{"type": "array"}, {}]},
        "nullable": {"type": ["array", "null"]},
    },
    "$defs": {"Item": {"type": "object", "properties": {"content": {"type": "string"}}}},
}


def test_decodes_stringified_list_and_object():
    args = {
        "items": '[{"content": "a"}]',
        "item": '{"content": "b"}',
        "maybe": "[1]",
        "nullable": "[2]",
    }
    assert decode_stringified(args, SCHEMA) == {
        "items": [{"content": "a"}],
        "item": {"content": "b"},
        "maybe": [1],
        "nullable": [2],
    }


def test_leaves_strings_the_schema_accepts_or_that_do_not_fit():
    args = {
        "text": "[1]",
        "either": "[1]",
        "loose": "[1]",
        "items": "not json",
        "item": "[1]",  # a list where an object belongs
        "unknown": "[1]",
    }
    assert decode_stringified(args, SCHEMA) is args


def test_raw_string_args():
    tool_def = type("T", (), {"parameters_json_schema": SCHEMA})()

    def run(args):
        return asyncio.run(
            StringifiedArgs().before_tool_validate(None, call=None, tool_def=tool_def, args=args)
        )

    assert run(json.dumps({"items": "[]"})) == {"items": []}
    for unchanged in ("", "  ", "[1]", "{bad", json.dumps({"text": "x"})):
        assert run(unchanged) == unchanged


def test_agent_runs_tool_with_stringified_list():
    seen = []

    def model(messages, info):
        if any(isinstance(p, ToolReturnPart) for m in messages for p in m.parts):
            return ModelResponse(parts=[TextPart("done")])
        items = json.dumps([{"content": "a"}, {"content": "b"}])
        return ModelResponse(parts=[ToolCallPart("write", {"items": items})])

    agent = Agent(FunctionModel(model), capabilities=[StringifiedArgs()])

    @agent.tool_plain
    def write(items: list[Item]) -> str:
        seen.append([item.content for item in items])
        return "ok"

    result = asyncio.run(agent.run("go"))
    assert result.output == "done"
    assert seen == [["a", "b"]]
