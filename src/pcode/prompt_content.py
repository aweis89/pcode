"""What the model is sent for a prompt: the skill it invokes and the images it names.

Only the model gets these. The transcript, titles, history and resends keep the
prompt as it was typed, so sending it again reads the files again.
"""

from __future__ import annotations

import asyncio
from typing import TYPE_CHECKING
from uuid import uuid4

from pcode.inspection import capture
from pcode.prompt_images import attach
from pcode.runtime import ToolSummary
from pcode.skills import load_skill, skill_prompt

if TYPE_CHECKING:
    from pcode.live import AgentRuntime

# What `/continue`'s briefing puts before the request it repeats.
BRIEFED_REQUEST = (
    "\n\nCheck the current state before repeating any of them, then carry on with the request:\n\n"
)


async def model_content(runtime: AgentRuntime, prompt: str | None, model) -> str | list | None:
    """`prompt` with its skill and images, saying what came along and what could not."""
    if prompt is None:
        return None
    # A retried attempt that sends the prompt again reads its files again,
    # but the user heard about them the first time.
    report = prompt not in runtime.prompts_reported
    runtime.prompts_reported.add(prompt)
    briefing, marker, request = prompt.partition(BRIEFED_REQUEST)
    if marker:
        # The interrupted turn already showed the skill.
        text = briefing + marker + await _with_skill(runtime, request, show=False)
    else:
        text = await _with_skill(runtime, prompt, show=report)
    # From the prompt alone: images a skill mentions were not attached by the user.
    attached = await asyncio.to_thread(attach, prompt, runtime._workspace_dir())
    if attached.names:
        from pcode.model_metadata import refresh_context

        # The account's own answer decides what the report says.
        await refresh_context(model)
    if report:
        note, warnings = attached.report(model)
        if note:
            runtime.notice(note)
        for warning in warnings:
            runtime.warning_notice(warning)
    if isinstance(attached.content, str):
        return text
    return [text, *attached.content[1:]]


async def _with_skill(runtime: AgentRuntime, prompt: str, *, show: bool) -> str:
    """`prompt` with the text of the skill it invokes; `show` gives that a row."""
    workspace = runtime._workspace_dir()
    try:
        loaded = await asyncio.to_thread(load_skill, prompt, workspace)
    except OSError as error:
        runtime.warning_notice(f"Could not read the skill: {error.strerror or error}")
        return prompt
    if loaded is None:
        return prompt
    skill, text = loaded
    if show:
        run_id = runtime.context.run_id
        event = ToolSummary(
            "skill",
            f"{skill.name} · {skill.path}",
            call_id=f"skill_{uuid4().hex[:12]}",
            result=capture(text),
            run_id=run_id,
            outcome="success",
        )
        if runtime.session is not None:
            runtime.session.event(event, run_id=run_id)
        else:
            runtime.inspections.event(event)
        runtime.tool_notice(event)
    return skill_prompt(skill, text, prompt, workspace)
