"""Say what a `load_capability` call added, for the call's row.

The model gets only "loaded" back from the call: the capability's tools and
instructions reach it with the next request. A reader would see none of that, so
the result carries a summary of it as metadata, which is never sent to a model.
"""

import asyncio
import logging
import re
from dataclasses import replace

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import InstructionPart, ToolReturn
from pydantic_ai.toolsets._deferred_capability_loader import (
    owned_toolsets,
    resolve_loaded_capability_instructions,
)

from pcode.session_secrets import STORE

LOAD_CAPABILITY = "load_capability"
_METADATA_KEY = "pcode_loaded_capability"

# The load waits for the summary, which can ask a toolset for its tools again.
_TIMEOUT = 5.0

log = logging.getLogger(__name__)


class LoadedCapabilityDetails(AbstractCapability):
    """Attach what a deferred capability brought to the result of loading it."""

    async def after_tool_execute(self, ctx, *, call, tool_def, args, result):
        if call.tool_name != LOAD_CAPABILITY or not isinstance(result, ToolReturn):
            return result
        if args["id"] in ctx.active_capability_ids:
            return result  # Loaded by an earlier step: this call added nothing.
        try:
            async with asyncio.timeout(_TIMEOUT):
                summary = await _summary(ctx, args["id"], result.tools or [])
        except Exception:
            # Only the row's text is lost; the capability did load.
            log.warning("Could not describe capability %r", args.get("id"), exc_info=True)
            return result
        if not summary:
            return result
        # `SecretRedaction` is innermost, so it has already run on this result.
        metadata = {**(result.metadata or {}), _METADATA_KEY: STORE.redact(summary)}
        return replace(result, metadata=metadata)


async def _summary(ctx, capability_id: str, names: list[str]) -> str:
    """Markdown: what the capability is for, the tools it added, its instructions."""
    # Instructions can be functions that queue messages, and the next request runs them
    # again: what they queue here goes nowhere, or the model would get it twice.
    ctx = replace(ctx, pending_messages=[])
    capability = ctx.capabilities[capability_id]
    toolset = ctx.tool_manager.toolset
    sections = []
    description = capability.get_description()
    if isinstance(description, str) and description.strip():
        sections.append(description.strip())
    if names:
        about = {
            name: tool.tool_def.description or ""
            for owned in owned_toolsets(toolset, capability)
            for name, tool in (await owned.list_tools(ctx)).items()
        }
        sections.append(f"**Tools ({len(names)})**")
        sections.append("\n".join(_tool_line(name, about.get(name, "")) for name in names))
    parts = await resolve_loaded_capability_instructions(capability_id, toolset, ctx)
    instructions = InstructionPart.join([part for part in parts if part.content])
    if instructions:
        sections += ["**Instructions**", instructions.strip()]
    return "\n\n".join(sections)


def _tool_line(name: str, description: str) -> str:
    # Pydantic AI wraps a docstring that has a `Returns:` section in tags.
    if match := re.match(r"\s*<summary>(.*?)</summary>", description, re.DOTALL):
        description = match[1]
    # The first paragraph's first sentence: docstrings wrap mid-sentence.
    opening = " ".join(description.strip().partition("\n\n")[0].split())
    sentence, stop, _ = opening.partition(". ")
    return f"- `{name}`: {sentence}{stop.strip()}" if sentence else f"- `{name}`"


def displayed_result(part) -> object:
    """A tool result as its row shows it: the loaded capability's summary, when it has one."""
    if part.tool_name != LOAD_CAPABILITY:
        return part.content
    metadata = getattr(part, "metadata", None)
    if isinstance(metadata, dict) and isinstance(summary := metadata.get(_METADATA_KEY), str):
        return summary
    # Already loaded, so nothing was added: the sentence without its JSON.
    if isinstance(part.content, dict) and isinstance(message := part.content.get("message"), str):
        return message
    return part.content
