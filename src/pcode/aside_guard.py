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

In a user-initiated side thread (`/side` or `/btw`), the guard also intercepts
`send_to_host(target="self", prompt=..., wait=False)`, storing the summary on
the guard and delivering it to this conversation once the answer settles without
touching a host socket. When called with `wait=True`, interactive side threads
pass through to conductor's `send_to_host` (bounded by `MAX_SELF_ROUND_TRIPS`
per side turn, shared with `ask_host(target="self")`) for two-way discussion
with the main session.
"""

from dataclasses import dataclass

from pydantic_ai import ModelRetry
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.exceptions import ToolFailed

from pcode.claude_sdk import session_pool
from pcode.claude_sdk.workspace import disable_keep_warm_wrapper
from pcode.conductor_tools import PARENT_ONLY_TOOLS as WORKSPACE_MUTATING_TOOLS
from pcode.conversation_ids import base_conversation
from pcode.tool_display import PLAN_TOOLS
from pcode.user_messages import MESSAGE_USER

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
    frozenset(
        {
            "ask_host",
            "send_to_host",
            "wait_for_hosts",
            "stop_host",
            "start_session",
            "project_resources",
            "request_conductor",
            "cancel_request",
        }
    )
    | WORKSPACE_MUTATING_TOOLS
)
# Project-session board mutations are fine in interactive `/btw`, but must not run
# from headless side questions (`ask_host`, `/rename`) or `/summarize`.
TASK_MUTATING_TOOLS = frozenset({"task_create", "task_update", "task_delete"})
MEMORY_MUTATING_TOOLS = frozenset({"memory_save", "memory_delete"})
HEADLESS_REFUSED_TOOLS = CONDUCTOR_TOOLS | TASK_MUTATING_TOOLS | MEMORY_MUTATING_TOOLS
NOTIFY_TOOLS = frozenset({"ask_user", "notify_user", "request_secret", "browser_request"})
# A side answer is itself the message; the main transcript is not its to write in.
REFUSED_TOOLS = (
    (PLAN_TOOLS - PLAN_READS) | DELEGATION_TOOLS | ADVISOR_TOOLS | NOTIFY_TOOLS | {MESSAGE_USER}
)
# Cap live self-round-trips (`send_to_host(target='self', wait=True)` and
# `ask_host(target='self')`) per side turn so autonomous two-way discussions stay bounded.
MAX_SELF_ROUND_TRIPS = 6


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
    `self_round_trips` counts live self-targeting calls (`send_to_host` with
    `wait=True`, or `ask_host`) within this side turn against `max_self_round_trips`.
    """

    thread: str
    headless: bool
    allow_conductor: bool
    summary: str
    max_self_round_trips: int
    self_round_trips: int

    def __init__(
        self,
        *,
        thread: str = "",
        headless: bool = False,
        allow_conductor: bool | None = None,
        max_self_round_trips: int = MAX_SELF_ROUND_TRIPS,
    ) -> None:
        self.thread = thread
        self.headless = headless
        self.allow_conductor = (not headless) if allow_conductor is None else allow_conductor
        self.summary = ""
        self.max_self_round_trips = max_self_round_trips
        self.self_round_trips = 0

    def consume_self_round_trip(self) -> tuple[int, int]:
        """Reserve one live round-trip to the main session, or fail at the cap."""
        if self.self_round_trips >= self.max_self_round_trips:
            raise ToolFailed(
                f"Reached the limit of {self.max_self_round_trips} self-round-trips to the "
                "main session in this side turn. Summarize where things stand for the user, "
                "or call send_to_host(target='self', prompt=..., wait=False) for a final handoff."
            )
        self.self_round_trips += 1
        return self.self_round_trips, self.max_self_round_trips

    def get_wrapper_model(self, model):
        return disable_keep_warm_wrapper(model)

    async def wrap_model_request(self, ctx, *, request_context, handler):
        run_id = getattr(ctx, "run_id", None)
        run_token = session_pool.bind_run(run_id) if run_id else None
        warm_token = session_pool.bind_keep_warm(False)
        try:
            return await handler(request_context)
        finally:
            session_pool.unbind_keep_warm(warm_token)
            if run_token is not None:
                session_pool.unbind_run(run_token)

    async def wrap_run(self, ctx, *, handler):
        run_id = getattr(ctx, "run_id", None)
        if not run_id:
            return await handler()
        try:
            return await handler()
        finally:
            session_pool.drop_parked_for_run(run_id)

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
                if not self.allow_conductor:
                    raise ToolFailed(
                        "send_to_host(target='self', wait=True) is unavailable while summarizing "
                        "a side thread; call it with wait=False or answer directly."
                    )
                return await handler(args)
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
