"""Confirmation-only MCP forms. Never infer consent from a schema or a default."""

import asyncio
from collections.abc import Awaitable, Callable
from contextlib import asynccontextmanager

from fastmcp.client.elicitation import ElicitResult
from mcp_types import ElicitRequestFormParams

# The prompt itself gets `mcp.PROMPT_TIMEOUT`; this adds a wait for another one to close, and
# leaves time for dismissal and the server's response within the 300s read timeout.
PROMPT_TIMEOUT = 240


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


class ConfirmationOutcomes(list[str]):
    """A refusal or failed prompt ends confirmation for this call only."""

    ACCEPTED = "explicitly accepted"

    @property
    def blocked(self) -> bool:
        return any(answer != self.ACCEPTED for answer in self)


class Confirmation:
    """Bound to one client. Its receive loop can outlive the turn on held stdio."""

    def __init__(self, server: str, ask: Callable[[str, str], Awaitable[str]]) -> None:
        self.server = server
        self.ask = ask
        self.call_lock = asyncio.Lock()
        self.pending: set[asyncio.Task] = set()
        self.outcomes = ConfirmationOutcomes()

    @asynccontextmanager
    async def calling(self):
        # MCP reverse requests have no reliable parent call ID. Serialize on
        # this client so one call can never inherit another's pending prompt.
        async with self.call_lock:
            try:
                self.outcomes = ConfirmationOutcomes()
                yield self.outcomes
            finally:
                if self.pending:
                    self.outcomes.append("call ended with a prompt pending")
                for task in self.pending:
                    task.cancel()
                self.pending.clear()

    async def __call__(self, message, response_type, params, context):
        # FastMCP treats a bare value (even None) as acceptance. Always return an
        # explicit result, and inspect the original schema, not the inferred type.
        cancel = ElicitResult(action="cancel")
        if not self.call_lock.locked():
            return cancel
        outcomes = self.outcomes
        if outcomes.blocked:
            return cancel
        if self.pending:
            outcomes.append("overlapping confirmation requests cancelled")
            for task in self.pending:
                task.cancel()
            return cancel
        form = (
            _confirmation(params.requested_schema)
            if isinstance(params, ElicitRequestFormParams)
            else None
        )
        if form is None or not message.strip():
            outcomes.append("unsupported request; not shown")
            return cancel
        details, content = form
        prompt = "\n".join(filter(None, [message, details]))
        if len(prompt) > 8192 or any(not c.isprintable() and c != "\n" for c in prompt):
            outcomes.append("unsafe or oversized prompt; not shown")
            return cancel
        task = asyncio.create_task(self.ask(self.server, prompt))
        self.pending.add(task)
        try:
            async with asyncio.timeout(PROMPT_TIMEOUT) as deadline:
                action = await task
            if asyncio.current_task().cancelling():
                raise asyncio.CancelledError
            if deadline.expired():  # Even if the UI swallowed cancellation.
                action = "timeout"
        except asyncio.CancelledError:
            if asyncio.current_task().cancelling():
                if task in self.pending:
                    outcomes.append("request cancelled while awaiting a reply")
                raise
            action = "cancel"
        except TimeoutError:
            action = "timeout"
        except ConnectionError:
            action = "disconnected"
        except Exception:
            action = "failed"
        finally:
            current = task in self.pending
            self.pending.discard(task)
        if not current or outcomes.blocked:  # Late or superseded answer.
            return cancel
        if action == "accept":
            outcomes.append(outcomes.ACCEPTED)
            return ElicitResult(action="accept", content=content)
        if action == "decline":
            outcomes.append("explicitly declined")
            return ElicitResult(action="decline")
        reasons = {
            "timeout": "prompt timed out",
            "disconnected": "client disconnected",
            "unavailable": "no interactive client available",
            "unsupported": "client could not handle the prompt",
            "cancel": "prompt dismissed or dropped",
        }
        outcomes.append(
            reasons.get(action, "no valid reply") if isinstance(action, str) else "no valid reply"
        )
        return cancel
