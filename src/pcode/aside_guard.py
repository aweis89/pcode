"""Refuse the tools a side question would use to change this conversation's state.

A side question runs on the conversation's own agent so its requests share the
provider cache with the turns around it, which means it also shares their
capability instances. Most tools are safe to share: a shell command or a file
edit changes the workspace, which the user asked about anyway, and in a
user-initiated `/btw` the user can also use conductor tools to query, steer,
manage, or start other sessions. The plan, delegated workers, advisor, and
notification tools are different: they belong to this conversation's main turn,
so a write from a side thread would silently clobber what the main turn is
doing.

Headless side questions (started via `ask_host` or `/rename`, with nobody
interactively watching) also refuse cross-session conductor controls and
Conductor workspace mutations (including `send_to_host(target="self")`) so
`ask_host` cannot recurse across hosts or silently mutate other sessions.
`/summarize` runs with `allow_conductor=False` so it blocks cross-session and
workspace mutations while still accepting `send_to_host(target="self")` and
keeping a warm `/btw` thread's tool signature unchanged.

The tools stay declared -- dropping them would change the request prefix and
break the cache -- and a call is answered with a failed result instead, so the
model reads why and carries on answering.

In a user-initiated `/btw`, the guard also intercepts
`send_to_host(target="self", prompt=...)`, storing the summary on the guard and
delivering it to this conversation once the answer settles without touching a
host socket.
"""

from dataclasses import dataclass

from pydantic_ai import ModelRetry
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ToolFailed

from pcode.conductor_tools import PARENT_ONLY_TOOLS as WORKSPACE_MUTATING_TOOLS
from pcode.conversation_ids import base_conversation
from pcode.tool_display import PLAN_TOOLS

# Reading the plan is how a side question learns what the turn is doing.
PLAN_READS = frozenset({"read_plan", "get_available_tasks"})
DELEGATION_TOOLS = frozenset({"delegate_task"})
# Tools with read and write actions: listing stays available, like the plan reads.
ACTION_TOOLS = frozenset({"task_worktree", "manage_worker"})
# The local advisor tool: a consultation is the turn's to spend, not a side question's.
ADVISOR_TOOLS = frozenset({"advisor"})
SEND_TO_HOST_TOOL = "send_to_host"
# Cross-session conductor controls and Conductor workspace mutations are allowed
# in user-initiated `/btw`, but refused in headless side questions (`ask_host`,
# `/rename`) and `/summarize` runs to prevent cross-host cycles and unintended mutations.
CONDUCTOR_TOOLS = (
    frozenset({"ask_host", "send_to_host", "wait_for_hosts", "stop_host", "start_session"})
    | WORKSPACE_MUTATING_TOOLS
)
HEADLESS_REFUSED_TOOLS = CONDUCTOR_TOOLS
NOTIFY_TOOLS = frozenset({"notify_user"})
REFUSED_TOOLS = (PLAN_TOOLS - PLAN_READS) | DELEGATION_TOOLS | ADVISOR_TOOLS | NOTIFY_TOOLS


def _is_self_target(ctx, target: str) -> bool:
    """Whether `target` addresses the current conversation (`self` or its session id)."""
    cleaned = target.strip()
    if not cleaned:
        return False
    if cleaned.lower() == "self":
        return True
    my_session = base_conversation(getattr(ctx, "conversation_id", None)) or ""
    if not my_session:
        return False
    return cleaned == my_session or (len(cleaned) >= 8 and my_session.startswith(cleaned))


@dataclass(init=False)
class AsideGuard(AbstractCapability):
    """Per-run capability for side questions; see the module docstring.

    `headless` is True for unattended side runs (`ask_host`, `/rename`), which
    refuse all cross-session conductor and workspace-mutating tools (including
    `send_to_host(target="self")`) and omit them from Antigravity's bridge.
    `allow_conductor` defaults to `not headless`; passing `allow_conductor=False`
    with `headless=False` (used by `/summarize`) blocks cross-session/workspace
    mutations while still intercepting `send_to_host(target="self")` and keeping
    a warm `/btw` thread's Antigravity tool signature unchanged.
    `summary` is what the run asked to send to the conversation, if anything.
    """

    headless: bool
    allow_conductor: bool
    summary: str

    def __init__(self, *, headless: bool = False, allow_conductor: bool | None = None) -> None:
        self.headless = headless
        self.allow_conductor = (not headless) if allow_conductor is None else allow_conductor
        self.summary = ""

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        if self.headless and call.tool_name in HEADLESS_REFUSED_TOOLS:
            raise ToolFailed(
                f"{call.tool_name} is unavailable in a headless side question: "
                "cross-session conductor controls and workspace mutations cannot run "
                "from ask_host or background side prompts. Answer without it."
            )
        if call.tool_name == SEND_TO_HOST_TOOL and _is_self_target(
            ctx, str(args.get("target") or "")
        ):
            if args.get("wait"):
                raise ModelRetry(
                    "In a side question, call send_to_host(target='self', prompt=...) with "
                    "wait=False; the summary is sent once your answer completes."
                )
            text = str(args.get("prompt") or "").strip()
            if not text:
                raise ModelRetry("Write the summary to send in `prompt`.")
            self.summary = text
            return (
                "The summary will be sent to the main conversation once your answer "
                "completes. Tell the user briefly; don't repeat it."
            )
        if not self.allow_conductor and call.tool_name in HEADLESS_REFUSED_TOOLS:
            raise ToolFailed(
                f"{call.tool_name} is unavailable while summarizing a side thread: "
                "cross-session conductor controls and workspace mutations are disabled here. "
                "Finish the summary without it."
            )
        refused = call.tool_name in REFUSED_TOOLS or (
            call.tool_name in ACTION_TOOLS and args.get("action") != "list"
        )
        if refused:
            # A failed result rather than `ModelRetry`: nothing about the call
            # can be corrected, and a retry would spend the tool's retry budget.
            raise ToolFailed(
                f"{call.tool_name} is unavailable in a side question: the plan, "
                "delegated tasks, the advisor, and attention notifications "
                "belong to the main conversation. Answer without it."
            )
        return await handler(args)
