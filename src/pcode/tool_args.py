"""`StringifiedArgs`: decode a list or object argument the model sent as a JSON string.

Claude models sometimes send a nested argument JSON-encoded, for example
`{"items": "[{\\"content\\": ...}]"}` for `write_plan`. Through the `claude:`
CLI, where tool schemas cannot be strict, about 6% of `write_plan` calls failed
with "Input should be a valid array", costing a retry each time.

Only a top-level argument is decoded, only when its schema does not accept a
string, and only when the decoded value is the list or object the schema wants,
so a valid call never changes. History keeps the model's own arguments.
"""

import json
from typing import Any

from pydantic_ai.capabilities import AbstractCapability

JSON_TYPES = {list: "array", dict: "object"}


def _types(schema: Any, root: dict, seen: frozenset = frozenset()) -> set[str]:
    """The JSON types `schema` accepts, following local `$ref`s and unions.

    A schema that names no type (`{}`, a bare `enum`) may accept a string, so
    it counts as one.
    """
    if not isinstance(schema, dict):
        return set()
    ref = schema.get("$ref")
    if isinstance(ref, str) and ref.startswith("#/") and ref not in seen:
        target: Any = root
        for key in ref[2:].split("/"):
            target = target.get(key) if isinstance(target, dict) else None
        return _types(target, root, seen | {ref})
    kind = schema.get("type")
    found = {kind} if isinstance(kind, str) else set(kind) if isinstance(kind, list) else set()
    if "properties" in schema:
        found.add("object")
    for key in ("anyOf", "oneOf", "allOf"):
        for branch in schema.get(key) or ():
            found |= _types(branch, root, seen)
    return found or {"string"}


def decode_stringified(args: dict[str, Any], schema: dict) -> dict[str, Any]:
    """`args` with each JSON-string list or object argument decoded, if any."""
    properties = schema.get("properties") or {}
    decoded = {}
    for name, value in args.items():
        if not isinstance(value, str) or name not in properties:
            continue
        accepted = _types(properties[name], schema)
        if not accepted & {"array", "object"} or "string" in accepted:
            continue
        try:
            parsed = json.loads(value)
        except ValueError:
            continue
        if JSON_TYPES.get(type(parsed)) in accepted:
            decoded[name] = parsed
    return {**args, **decoded} if decoded else args


class StringifiedArgs(AbstractCapability):
    """Decode JSON-string list and object arguments before validation."""

    async def before_tool_validate(self, ctx, *, call, tool_def, args):
        parsed = args
        if isinstance(args, str):
            try:
                parsed = json.loads(args) if args.strip() else {}
            except ValueError:
                return args
        if not isinstance(parsed, dict):
            return args
        fixed = decode_stringified(parsed, tool_def.parameters_json_schema or {})
        return fixed if fixed is not parsed else args
