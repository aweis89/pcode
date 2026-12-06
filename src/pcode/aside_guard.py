"""Refuse the tools a side question would use to change the conversation's state.

A side question runs on the conversation's own agent so its requests share the
provider cache with the turns around it, which means it also shares their
capability instances. Most tools are safe to share: a shell command or a file
edit changes the workspace, which the user asked about anyway. The plan and
delegated workers are different: they belong to the conversation, so a write
from a popup nobody is reading would silently replace the plan the main turn is
following, or start a worker billed to a turn that never asked for it.

The tools stay declared -- dropping them would change the request prefix and
break the cache -- and a call is answered with a failed result instead, so the
model reads why and carries on answering.

The guard also carries the one thing a side question may hand the conversation:
a summary the user asked it to send (`SIDE_SUMMARY_TOOL`, see
`pcode.extensions.side_summary`), delivered once the answer settles.
"""

from dataclasses import dataclass

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ToolFailed

from pcode.conductor_tools import PARENT_ONLY_TOOLS as WORKSPACE_MUTATING_TOOLS
from pcode.tool_display import PLAN_TOOLS

# Reading the plan is how a side question learns what the turn is doing.
PLAN_READS = frozenset({"read_plan", "get_available_tasks"})
DELEGATION_TOOLS = frozenset({"delegate_task"})
# Tools with read and write actions: listing stays available, like the plan reads.
ACTION_TOOLS = frozenset({"task_worktree", "manage_worker"})
# The local advisor tool: a consultation is the turn's to spend, not a side question's.
ADVISOR_TOOLS = frozenset({"advisor"})
# Cross-session conductor controls and Conductor workspace mutations belong to the
# main conversation, and allowing ask_host inside a side question would allow
# unbounded cross-host cycles.
CONDUCTOR_TOOLS = (
    frozenset({"ask_host", "send_to_host", "wait_for_hosts", "stop_host"})
    | WORKSPACE_MUTATING_TOOLS
)
NOTIFY_TOOLS = frozenset({"notify_user"})
REFUSED_TOOLS = (
    (PLAN_TOOLS - PLAN_READS) | DELEGATION_TOOLS | ADVISOR_TOOLS | CONDUCTOR_TOOLS | NOTIFY_TOOLS
)
# Sends a side thread's summary to the conversation; meaningless anywhere else.
SIDE_SUMMARY_TOOL = "send_summary_to_conversation"
SIDE_ONLY_TOOLS = frozenset({SIDE_SUMMARY_TOOL})


@dataclass(init=False)
class AsideGuard(AbstractCapability):
    """Per-run capability for side questions; see the module docstring.

    `summary` is what the run asked to send to the conversation, if anything.
    """

    summary: str

    def __init__(self) -> None:
        self.summary = ""

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        refused = call.tool_name in REFUSED_TOOLS or (
            call.tool_name in ACTION_TOOLS and args.get("action") != "list"
        )
        if refused:
            # A failed result rather than `ModelRetry`: nothing about the call
            # can be corrected, and a retry would spend the tool's retry budget.
            raise ToolFailed(
                f"{call.tool_name} is unavailable in a side question: the plan, "
                "delegated tasks, the advisor, and cross-session conductor controls "
                "belong to the main conversation. Answer without it."
            )
        return await handler(args)
