"""Agent tool a /btw side thread uses to send its summary to the conversation.

Asking a side thread in plain words ("send main the gist") does what
`/summarize` does, without the command: the side model writes the summary as
the tool's argument, and once its answer settles the controller sends it to the
conversation's model as steering (`Controller.send_side_summary`). A run that
fails or is stopped after the call sends nothing, as a stopped `/summarize` does.
Of the questions one `/btw $a $b` fans out, only the first summary is sent.

The tool is declared on every agent, not just side runs, because a side
question shares the conversation's tool definitions to reuse its prompt cache
(see `pcode.aside`). Outside a side question it refuses. Antigravity bridges it
to side questions only (`pcode.antigravity_tools._exposed_names`).
"""

from __future__ import annotations

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed

from pcode.aside_guard import SIDE_SUMMARY_TOOL, AsideGuard


def _guard(ctx: RunContext) -> AsideGuard | None:
    """The side question's guard, which carries the summary; `None` outside one."""
    capabilities = getattr(ctx, "capabilities", None) or {}
    return next((c for c in capabilities.values() if isinstance(c, AsideGuard)), None)


async def send_summary_to_conversation(ctx: RunContext, summary: str) -> str:
    """Send a summary of this /btw side thread to the main conversation.

    Only in a side question, and only when the user asks for this thread (or
    its gist, findings, or decision) to be sent, passed, or summarized back to
    the main conversation or agent. The summary arrives there as the user's
    next message once your answer finishes, so write it for the main agent,
    following any focus the user gave.

    Args:
        summary: The summary, written for the main agent to act on.
    """
    guard = _guard(ctx)
    if guard is None:
        raise ToolFailed("Only a /btw side thread can send a summary to the conversation.")
    text = summary.strip()
    if not text:
        raise ModelRetry("Write the summary to send in `summary`.")
    guard.summary = text
    return (
        "The summary will be sent to the main conversation once your answer "
        "completes. Tell the user briefly; don't repeat it."
    )


def setup(pcode) -> None:
    if pcode.is_worker:
        return
    pcode.bridge_to_acp = True
    pcode.add_capability(
        Capability(
            id=pcode.id,
            tools=[Tool(send_summary_to_conversation, takes_ctx=True, name=SIDE_SUMMARY_TOOL)],
        )
    )
