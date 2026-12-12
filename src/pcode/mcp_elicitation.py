"""Confirmation-only MCP forms. Never infer consent from a schema or a default."""

import asyncio
from collections.abc import Awaitable, Callable
from contextlib import asynccontextmanager

from fastmcp.client.elicitation import ElicitResult
from mcp_types import ElicitRequestFormParams


def _confirmation(schema: dict) -> tuple[str, dict] | None:
    """An empty form, or one checkbox whose exact affirmative answer we display."""
    if schema.get("type") != "object" or schema.keys() - {
        "type",
        "properties",
        "required",
        "additionalProperties",
        "title",
        "description",
        "$schema",
    }:
        return None
    if not isinstance(schema.get("additionalProperties", False), bool):
        return None
    fields = schema.get("properties", {})
    if not isinstance(fields, dict) or len(fields) > 1:
        return None
    labels = [schema.get("title", ""), schema.get("description", "")]
    content = {}
    if fields:
        key, field = next(iter(fields.items()))
        if (
            not key.strip()
            or "\n" in key
            or not isinstance(field, dict)
            or field.get("type") != "boolean"
            or field.keys() - {"type", "title", "description", "default"}
        ):
            return None
        labels.extend(
            [field.get("title", ""), field.get("description", ""), f"Accept sends {key} = true"]
        )
        content[key] = True
    if schema.get("required", []) not in ([], list(fields)) or not all(
        isinstance(s, str) for s in labels
    ):
        return None
    return "\n".join(filter(None, labels)), content


class Confirmation:
    """Bound to one client. Its receive loop can outlive the turn on held stdio."""

    def __init__(self, server: str, ask: Callable[[str, str], Awaitable[str]]) -> None:
        self.server = server
        self.ask = ask
        self.call_lock = asyncio.Lock()
        self.pending: set[asyncio.Task] = set()

    @asynccontextmanager
    async def calling(self):
        # MCP reverse requests have no reliable parent call ID. Serialize on
        # this client so one call can never inherit another's pending prompt.
        async with self.call_lock:
            try:
                yield
            finally:
                for task in self.pending:
                    task.cancel()
                self.pending.clear()

    async def __call__(self, message, response_type, params, context):
        # FastMCP treats a bare value (even None) as acceptance. Always return an
        # explicit result, and inspect the original schema, not the inferred type.
        cancel = ElicitResult(action="cancel")
        if (
            not self.call_lock.locked()
            or not isinstance(params, ElicitRequestFormParams)
            or not message.strip()
        ):
            return cancel
        form = _confirmation(params.requested_schema)
        if form is None:
            return ElicitResult(action="decline")
        details, content = form
        prompt = "\n".join(filter(None, [message, details]))
        if len(prompt) > 8192 or any(not c.isprintable() and c != "\n" for c in prompt):
            return cancel
        task = asyncio.create_task(self.ask(self.server, prompt))
        self.pending.add(task)
        try:
            action = await task
            if task not in self.pending:  # Late answer after the call ended.
                return cancel
        except asyncio.CancelledError:
            if asyncio.current_task().cancelling():
                raise
            return cancel
        except Exception:
            return cancel
        finally:
            self.pending.discard(task)
        if action == "accept":
            return ElicitResult(action="accept", content=content)
        if action == "decline":
            return ElicitResult(action="decline")
        return cancel
