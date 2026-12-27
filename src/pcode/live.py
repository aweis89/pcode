"""Translate Pydantic streams to UI-independent application events."""

import asyncio
import json
import logging
import re
import warnings
from collections.abc import AsyncIterator, Callable, Sequence
from contextlib import aclosing, asynccontextmanager, nullcontext
from copy import deepcopy
from dataclasses import asdict, dataclass, replace
from functools import partial
from pathlib import Path
from typing import Literal
from uuid import uuid4

from pydantic_ai import (
    Agent,
    AgentRunResultEvent,
    FunctionToolCallEvent,
    FunctionToolResultEvent,
    PartDeltaEvent,
    PartEndEvent,
    PartStartEvent,
    TextPart,
    TextPartDelta,
    ThinkingPart,
    ThinkingPartDelta,
    ToolReturn,
)
from pydantic_ai.capabilities import AbstractCapability, LocalWorkspace
from pydantic_ai.exceptions import ContentFilterError, ModelHTTPError, UsageLimitExceeded
from pydantic_ai.messages import (
    ModelMessage,
    ModelMessagesTypeAdapter,
    ModelRequest,
    ModelResponse,
    NativeToolCallPart,
    NativeToolReturnPart,
    RetryPromptPart,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.usage import RunUsage, UsageLimits
from pydantic_ai_harness.file_system import FileSystem
from pydantic_ai_harness.planning import InMemoryPlanStore, Planning
from pydantic_ai_harness.shell import Shell
from pydantic_ai_harness.step_persistence import ContinuableSnapshot, StepPersistence
from pydantic_ai_harness.sub_agents import SubAgents
from pydantic_ai_harness.tool_output_limits import ToolOutputLimits

from pcode import change_events, retries, session_changes, session_prs
from pcode.agent import SideModel, is_unknown_model, worker_toolsets
from pcode.app_control_notes import AppControlNotes
from pcode.aside import SideReply
from pcode.background_delegation import AbandonedDelegations
from pcode.compaction import (
    AutoCompaction,
    ContextTracking,
    WorkerCompaction,
    compact_conversation,
    compact_native,
)
from pcode.conversation_ids import model_conversation
from pcode.conversation_tree import ConversationTree
from pcode.diagnostics import (
    error_details,
    mixed_code_error,
    provider_context,
    quota_message,
    transient,
    transport_types,
)
from pcode.edit_preview import StreamingEditPreview
from pcode.inspection import ToolArchive
from pcode.job_notices import JobNotices
from pcode.jobs import registry as job_registry
from pcode.mcp import MCPConnectError, MCPState, deferred_schemas_rejected
from pcode.mcp_errors import OAUTH_PACKAGES, find_cause, registration_message
from pcode.mcp_notice import enabled_servers
from pcode.native_results import (
    drop_orphaned_native_parts,
    drop_unreadable_results,
    unreadable_native_results,
)
from pcode.openai_region import DEFAULT_HOST as OPENAI_DEFAULT_HOST
from pcode.openai_region import follow as follow_region
from pcode.openai_region import track
from pcode.openai_region import wrong_host as wrong_openai_host
from pcode.outside.turns import Turn
from pcode.plan_preview import StreamingPlanPreview
from pcode.planning import SizedPlanItem
from pcode.preferences import SETTINGS, load_preferences, parse_token_count
from pcode.profiling import activity as profiled_activity
from pcode.prompt_content import BRIEFED_REQUEST, model_content
from pcode.response_boundary import ResponseBoundary
from pcode.retries import RequestCheckpoint
from pcode.review_policy import review_instruction
from pcode.runtime import (
    ChildPlan,
    ChildText,
    CommandOutput,
    EditCompleted,
    EditPreview,
    Event,
    Message,
    PlanPreview,
    ResponseEnd,
    TextDelta,
    ThinkingDelta,
    ToolStarted,
    ToolSummary,
    WorkerStatus,
)
from pcode.session_secrets import STORE
from pcode.sessions import SavedSession, SessionError, SessionInfo
from pcode.shell_mode import ShellRun, reduce_result, shell_exchange
from pcode.shell_tools import JobShell
from pcode.steering import SIDE_STEERING_REMINDER, STEERING_REMINDER, Steering
from pcode.stream_events import EventTranslator, refusal_text
from pcode.token_accounting import TokenAccounting, TokenTotals
from pcode.tool_display import label, target
from pcode.turn import TurnContext
from pcode.worker_channel import WorkerHub

# Pydantic AI already recovered (it resent without the stale thinking) and
# recorded the drop on the response, so the warning is noise even in the
# library log, and a wall of stderr where that log is not installed. Matched by
# message: its category lives in `pydantic_ai.models.anthropic`, and importing
# that loads the Anthropic SDK (~80 MB) into sessions on other providers.
warnings.filterwarnings("ignore", message=r".* rejected a replayed thinking block:")


_SIGNING_PROVIDERS = frozenset({"anthropic", "claude"})


def _drop_interrupted_thinking(messages: list[ModelMessage]) -> list[ModelMessage]:
    """`messages` without unsigned thinking from providers that always sign it.

    Anthropic only leaves a thinking block unsigned when its stream was cut
    off. Pydantic AI replays such a block as `<assistant_thinking>` text in a
    user turn, which Anthropic's classifier refuses as `reasoning_extraction`
    on every later request, so one dropped connection bricked the session.
    Other providers' thinking is legitimately unsigned and stays.
    """
    cleaned = []
    for message in messages:
        if isinstance(message, ModelResponse) and message.provider_name in _SIGNING_PROVIDERS:
            parts = [
                p for p in message.parts if not (isinstance(p, ThinkingPart) and not p.signature)
            ]
            if len(parts) != len(message.parts):
                message = replace(message, parts=parts)
        cleaned.append(message)
    return cleaned


def _for_run(messages: list[ModelMessage]) -> list[ModelMessage]:
    """`messages` ready to replay: interrupted thinking dropped, older `claude:` saves restamped."""
    messages = _drop_interrupted_thinking(messages)
    # Imported only when needed: the `claude:` package is otherwise unused.
    if any(isinstance(m, ModelResponse) and m.provider_name == "claude" for m in messages):
        from pcode.claude_sdk.model import restamp

        restamp(messages)
    return messages


def _local_workspace(agent) -> Path | None:
    """The directory of the agent's own `LocalWorkspace` capability, if it has one."""
    for capability in agent.root_capability.capabilities:
        if isinstance(capability, LocalWorkspace):
            return Path(capability.working_dir)
    return None


@dataclass(frozen=True)
class TurnModel:
    """What one turn runs on in place of the conversation's model, from `$MODEL` or `+EFFORT`.

    `model` is another model, with its own settings; `settings` alone replace
    the conversation model's for this turn, at another effort.
    `conversation_id` is the one that model's requests carry; see
    `AgentRuntime._model_conversation`.
    """

    model: SideModel | None
    settings: dict | None
    conversation_id: str
    keep_autocompact: bool = False

    @property
    def borrowed(self) -> bool:
        """Whether this turn runs on something other than the conversation's agent."""
        return self.model is not None or self.settings is not None

    @asynccontextmanager
    async def applied(self, agent):
        settings = self.model.settings if self.model is not None else self.settings
        if self.model is None and settings is None:
            yield
            return
        overrides = {"model_settings": settings}
        if self.model is not None:
            # Override `agent.model` before `async with agent:` so entering the
            # agent enters only the active candidate rather than every model in
            # a `FailoverModel` chain.
            overrides["model"] = self.model.model
        with agent.override(**overrides):
            yield


class FollowAgent(AbstractCapability):
    """Send each request of a run to the runtime's current agent's model.

    `/model` replaces the agent while a turn runs, and the turn's next request
    goes to the new model, as steering reaches it. The request in flight keeps
    its model. Pydantic AI evaluates the selector before every request step and
    enters a newly selected model for the rest of the run. Its settings follow
    through `AgentRuntime._following`. Only the model and settings follow: the
    run keeps the agent it started with for tools, instructions and sub-agents,
    which pcode builds the same way for every model.
    """

    def __init__(self, agent: Callable[[], Agent], context: TurnContext) -> None:
        self.agent = agent
        self.context = context

    def get_model(self):
        return lambda ctx: self.agent().model

    async def before_model_request(self, ctx, request_context):
        self.context.model = request_context.model
        return request_context


def _agent_has_tool(agent: object, name: str) -> bool:
    """Whether `agent` currently exposes a tool named `name` (directly or via capabilities)."""
    seen: set[int] = set()

    def walk(obj: object) -> bool:
        if obj is None or id(obj) in seen:
            return False
        seen.add(id(obj))
        tools = getattr(obj, "tools", None)
        if isinstance(tools, dict) and name in tools:
            return True
        get_toolset = getattr(obj, "get_toolset", None)
        if callable(get_toolset):
            try:
                if walk(get_toolset()):
                    return True
            except TypeError:
                pass
        for attr in ("wrapped", "_root_capability", "_function_toolset"):
            if walk(getattr(obj, attr, None)):
                return True
        for attr in ("capabilities", "toolsets"):
            items = getattr(obj, attr, None)
            if isinstance(items, (list, tuple)) and any(walk(item) for item in items):
                return True
        return False

    return walk(agent)


class AgentRuntime:
    def __init__(
        self,
        agent: Agent,
        session: SavedSession | None = None,
        *,
        session_factory: Callable[[], SavedSession] | None = None,
    ) -> None:
        self.agent = agent
        self.session = session
        if session is not None and session_factory is None:
            model, workspace, root = (
                session.info.model,
                Path(session.info.workspace),
                session.directory.parent,
            )

            def session_factory():
                return SavedSession.create(model, workspace, root)

        self.session_factory = session_factory
        preferences = load_preferences()
        self.auto_compact = preferences.get("autocompact", "on") == "on"
        # Tokens at which to compact even when the window has more room; None
        # leaves the threshold to the model's window.
        limit = preferences.get("autocompact_tokens")
        self.auto_compact_limit: int | None = parse_token_count(limit) if limit else None
        # Snapshotted like autocompact: a saved default applies to the next launch.
        self.retry_attempts = int(
            preferences.get("retry_attempts", SETTINGS["retry_attempts"].default)
        )
        self.compaction_notice = lambda text: None
        self.retry_notice = lambda text: None
        self.warning_notice = lambda text: None
        # Called as each of the conversation's responses ends, with its `ResponseEnd`.
        self.response_ended: Callable[[ResponseEnd], None] = lambda event: None
        # Called when a non-borrowed turn switches to a fallback model because of a
        # rate limit: (from_spec, to_spec).
        self.failover_activated: Callable[[str, str], None] = lambda from_spec, to_spec: None
        # A plain transcript note, such as the images a prompt brought along.
        self.notice = lambda text: None
        # Shows a finished row that no model call produced, such as a skill's text.
        self.tool_notice: Callable[[ToolSummary], None] = lambda event: None
        # A note that survives redraws, for output a model sends between turns.
        self.retained_notice = lambda text: None
        # A saved turn is on disk under its id, before the model is asked anything.
        self.turn_journaled = lambda: None
        # Copies session settings (the /advisor choice) into the manifest a turn saves.
        self.record_settings: Callable[[SessionInfo], None] = lambda info: None
        # The session's model team (`pcode.teams.Team`), set by the controller
        # before each turn; None runs the conversation without one.
        self.team = None
        # Dynamic concurrency gate shared between WorkspaceSubAgents and TeamCapability.
        from pcode.agent_policy import DynamicWorkerSlots

        self._worker_slots = DynamicWorkerSlots(self._max_concurrent)
        # A session title reported by a model that names its own sessions (`antigravity:`).
        self.title_notice = lambda title: None
        # Callback invoked when `antigravity:` emits unsolicited post-turn updates.
        self._provider_wake_notice: Callable[[], None] | None = None
        # Prompts whose skill and images were reported this turn; see `pcode.prompt_content`.
        self.prompts_reported: set[str] = set()
        # Set by the controller when cancelling a turn due to shutdown/handoff rather than Ctrl+C.
        self.interrupt_cancel: bool = False
        # Whether the last turn ended via shutdown/handoff interruption (also covers --no-save).
        self.last_turn_interrupted: bool = False
        # Shell jobs outlive both the run and the conversation, so the registry
        # is not reset by `_clear`, `/new`, or conversation checkout.
        self.jobs = job_registry()
        self.take_steering = lambda **_: []
        self.commit_steering = lambda messages: None
        self.has_steering = lambda: False
        # Prompt overhead describes the agent's configuration, not one
        # conversation, so it outlives /new and conversation checkout.
        self.request_parameters = None
        self._clear()
        self.replace_agent(agent)

    @property
    def provider_wake_notice(self) -> Callable[[], None] | None:
        return self._provider_wake_notice

    @provider_wake_notice.setter
    def provider_wake_notice(self, callback: Callable[[], None] | None) -> None:
        from pcode.antigravity import unwrap

        self._provider_wake_notice = callback
        agent = getattr(self, "agent", None)
        model = unwrap(agent.model) if agent is not None else None
        if model is not None:
            model.wake_listener = callback

    def has_provider_wake(self) -> bool:
        """Whether the current model has buffered unsolicited post-turn updates."""
        from pcode.antigravity import unwrap

        model = unwrap(self.agent.model)
        return model is not None and model.has_pending_wake(self.history)

    def has_provider_work(self) -> bool:
        """Whether the current model's agent is still running something in the background."""
        from pcode.antigravity import unwrap

        model = unwrap(self.agent.model)
        return model is not None and model.has_background_work()

    def clear_provider_wake(self, *, quarantine: bool = False) -> None:
        """Drop any buffered unsolicited post-turn updates on the current model."""
        from pcode.antigravity import unwrap

        model = unwrap(self.agent.model)
        if model is not None:
            model.clear_wake(quarantine=quarantine)

    def replace_agent(self, agent: Agent) -> None:
        """Change the agent without resetting conversation-scoped state."""
        from pcode.antigravity import unwrap

        previous = getattr(self, "agent", None)
        if previous is not None and previous.model is not agent.model:
            # An `antigravity:` model's `agy` process would otherwise run until exit.
            retire = getattr(previous.model, "retire", None)
            if callable(retire):
                retire()
        if hasattr(agent.model, "listener"):
            # What `antigravity:` says between turns, as a transcript note.
            agent.model.listener = lambda text: self.retained_notice(text)
        if hasattr(agent.model, "title_listener"):
            # Titles `antigravity:` assigns its own session via `session_info_update`.
            agent.model.title_listener = lambda title: self.title_notice(title)
        ag_model = unwrap(agent.model)
        if ag_model is not None:
            # Unsolicited post-turn updates open a continuation turn when a controller is wired.
            ag_model.wake_listener = self._provider_wake_notice
        self.agent = agent
        # The agent's capabilities are flattened by Pydantic AI. A resolver
        # keeps the store conversation-scoped, including after /new. It resolves
        # per request, so this is also where a second turn would be handed its
        # own store: `ctx` names the run the tools are being called for.
        for capability in self.agent.root_capability.capabilities:
            if isinstance(capability, Planning):
                capability.store_resolver = lambda ctx: self.plan_store

    def _policy_dir(self) -> Path | None:
        return self.session.directory if self.session is not None else None

    def _max_concurrent(self) -> int:
        from pcode.agent_policy import load_policy

        return load_policy(self._policy_dir()).max_concurrent

    def worker_tokens(self) -> int:
        """Cumulative worker tokens spent in the active session's top-level hub."""
        for capability in self.agent.root_capability.capabilities:
            if isinstance(hub := getattr(capability, "hub", None), WorkerHub):
                return hub.total_tokens()
        return 0

    def _persist_child_runs(self, agent: Agent) -> None:
        """Record delegated runs in the current session's store.

        Sub-agents receive `shared_capabilities`, not the per-run capabilities the
        parent passes to `run_stream_events`, so child requests are otherwise
        absent from the store: their tokens reach session totals but nothing says
        how they were spent. The store changes with `/new`, so this is resolved
        per turn rather than at construction. `agent_name` is left unset: one
        shared capability serves every sub-agent, and `parent_run_id` already
        marks a run as delegated.
        """
        from pcode.teams import NestedPolicyGuard

        for capability in agent.root_capability.capabilities:
            if not isinstance(capability, SubAgents):
                continue
            hub = getattr(capability, "hub", None)
            top_hub = hub if isinstance(hub, WorkerHub) else None
            # Finished workers are saved with the session, for follow-ups after a restart.
            if top_hub is not None:
                top_hub.attach(self.session.directory if self.session is not None else None)
            shared = [
                shared_capability
                for shared_capability in capability.shared_capabilities
                if not isinstance(
                    shared_capability,
                    (StepPersistence, TokenAccounting, NestedPolicyGuard, WorkerCompaction),
                )
            ]
            if self.session is not None:
                shared.append(StepPersistence(store=self.session.store))
            # Count a delegated request where it happens. Child tokens also
            # aggregate into the parent's run usage, which nothing reads.
            shared.append(TokenAccounting(record=self.totals.add))
            shared.append(WorkerCompaction(self))
            # Enforce hard sub-agent policy limits (`usage=off`, `token_budget`,
            # `allowed_models`) on nested workers too.
            shared.append(
                NestedPolicyGuard(
                    session_dir=self._policy_dir,
                    top_hub=top_hub,
                    token_spent=self.worker_tokens,
                )
            )
            capability.shared_capabilities = shared
            if hasattr(capability, "worker_slots") and not getattr(capability, "nested", False):
                capability.worker_slots = self._worker_slots
            if hasattr(capability, "record_error"):
                capability.record_error = (
                    self.session.record_error if self.session is not None else None
                )

    async def refresh_context(self) -> None:
        """Refresh optional metadata outside rendering and before model requests."""
        from pydantic_ai.models import infer_model

        from pcode.model_metadata import refresh_context

        if isinstance(self.agent.model, str):
            try:
                # Retain the resolved provider so the UI and future requests
                # share its identity-scoped metadata, including deferred login.
                self.agent.model = infer_model(self.agent.model)
            except Exception:
                # Optional discovery must not prevent reaching /login.
                pass
        # Agent() already resolved most names, so this catches a rebuilt
        # agent (/model, resume) before its first request hits the wrong host.
        track(self.agent.model)
        await refresh_context(self.agent.model)

    def instruction_files(self) -> list[str]:
        """Labels of the instruction files loaded by this agent's repo context."""
        from pcode.repo_context import AutomaticRepoContext

        labels = []
        for capability in self.agent.root_capability.capabilities:
            if isinstance(capability, AutomaticRepoContext):
                labels.extend(capability.instruction_files())
        return labels

    def instruction_paths(self) -> list[str]:
        """Absolute paths of those files; may walk the disk, so not for the event loop."""
        from pcode.repo_context import AutomaticRepoContext

        paths = []
        for capability in self.agent.root_capability.capabilities:
            if isinstance(capability, AutomaticRepoContext):
                paths.extend(capability.instruction_paths())
        return paths

    def _mcp_connect_failed(self, mcp: MCPState, name: str, error: BaseException) -> None:
        """One server is down; the turn continues with every other tool."""
        if mcp is not self.mcp:
            return  # A run the last conversation left behind.
        text = mcp.statuses[name].error
        saved = self.session
        path = saved.record_error(error, run_id=f"mcp:{name}") if saved else None
        if path is not None:
            text += f" Diagnostics: {path}"
        self.warning_notice(text)

    def _clear(self) -> None:
        info = self.session.info if self.session else None
        self.tree = self.session.tree if self.session else ConversationTree()
        self.inspections = ToolArchive()
        # The active branch's turn state. Everything a turn reads and writes
        # back lives here rather than on the runtime; see `TurnContext`.
        self.context = TurnContext()
        self.conversation_id = info.id if info else str(uuid4())
        self.turns = info.turns if info else 0
        self.totals = TokenTotals(
            input=info.input_tokens if info else 0,
            output=info.output_tokens if info else 0,
            cache_read=info.cache_read_tokens if info else 0,
            cache_write=info.cache_write_tokens if info else 0,
        )
        self.recovery_blocked = ""
        # A new conversation starts without the old one's servers or their processes.
        if (previous := getattr(self, "mcp", None)) is not None:
            previous.close()
        self.mcp = MCPState()
        self.mcp.on_connect_failure = partial(self._mcp_connect_failed, self.mcp)

    # The active branch's turn state, under the names callers already use.
    @property
    def history(self) -> list[ModelMessage]:
        return self.context.history

    @history.setter
    def history(self, messages: list[ModelMessage]) -> None:
        self.context.history = messages

    @property
    def pending_shell(self) -> list[ModelMessage]:
        return self.context.pending_shell

    @pending_shell.setter
    def pending_shell(self, messages: list[ModelMessage]) -> None:
        self.context.pending_shell = messages

    @property
    def plan_store(self) -> InMemoryPlanStore:
        return self.context.plan_store

    @plan_store.setter
    def plan_store(self, store: InMemoryPlanStore) -> None:
        self.context.plan_store = store

    @property
    def context_history(self) -> list[ModelMessage] | None:
        return self.context.context_history

    @context_history.setter
    def context_history(self, messages: list[ModelMessage] | None) -> None:
        self.context.context_history = messages

    @property
    def input_tokens(self) -> int:
        return self.totals.input

    @property
    def output_tokens(self) -> int:
        return self.totals.output

    def _save_totals(self, info) -> None:
        info.input_tokens = self.totals.input
        info.output_tokens = self.totals.output
        info.cache_read_tokens = self.totals.cache_read
        info.cache_write_tokens = self.totals.cache_write

    def reset(self) -> None:
        reset = getattr(self.agent.model, "reset", None)
        if callable(reset):
            reset()
        if self.session:
            self.session.close()
            self.session = None
        self._clear()

    async def restore(self) -> None:
        if self.session:
            # A turn cut short by a crash never saved what it changed.
            session_changes.record_in_background(self.session.directory, self._workspace_dir())
            self.history = await self.session.recover(repair=True)
            await self.plan_store.set_items(
                [SizedPlanItem.model_validate(item) for item in self.session.latest_plan()]
            )
            active = self.tree.nodes.get(self.tree.active) if self.tree.active else None
            self.context.abandoned_delegations = (
                deepcopy(active.abandoned_delegations)
                if active is not None and active.abandoned_delegations
                else []
            )

    async def navigate(self, identity: str | None, *, edit: bool = False) -> str:
        """Restore a safe checkpoint without running a model or replaying tools."""
        if self.recovery_blocked:
            raise SessionError(self.recovery_blocked)
        self.tree.path(identity)
        node = self.tree.nodes[identity] if identity else None
        target = node.parent if edit and node else identity
        draft = node.prompt if edit and node else ""
        history = (
            await self.session.history_at(target)
            if self.session
            else deepcopy(self.tree.nodes[target].history or [])
            if target
            else []
        )
        plan = InMemoryPlanStore()
        await plan.set_items(
            [
                SizedPlanItem.model_validate(item)
                for item in (self.tree.nodes[target].plan if target else [])
            ]
        )
        # Publish the cursor only after all restoration/validation succeeds.
        if self.session:
            self.session.append("tree_selected", node_id=target, sync=True)
            self.session.fork_draft = ""  # It belonged to where the fork was left.
        else:
            self.tree.active = target
        self.history = history
        self.plan_store = plan
        target_node = self.tree.nodes.get(target) if target else None
        self.context.abandoned_delegations = (
            deepcopy(target_node.abandoned_delegations)
            if target_node is not None and target_node.abandoned_delegations
            else []
        )
        from pcode.antigravity import unwrap

        ag_model = unwrap(self.agent.model)
        if ag_model is not None:
            ag_model.sync_history(history)
        return draft

    async def add_outside_turns(
        self, turns: Sequence[Turn], *, label: str, after: str | None
    ) -> tuple[str, bool]:
        """Add turns made in another tool after our turn `after`; the last one's ID.

        If the conversation has moved on since, they become a branch and it stays
        where it was, which the second value says.
        """
        from pcode.outside.store import write_turns

        if self.recovery_blocked:
            raise SessionError(self.recovery_blocked)
        session, tip = self.session, self.tree.active
        history = await session.history_at(after)
        last = await write_turns(session, turns, label=label, parent=after, history=history)
        self.turns += len(turns)
        session.info.turns = self.turns
        branched = tip != after
        await self.navigate(tip if branched else last)
        return last, branched

    def aside_context(self) -> list[ModelMessage]:
        """The newest context a side question can be asked against.

        `context_history` is the request in flight, so a question asked mid-turn
        sees what the model is working on rather than the state before the turn
        began. Only the settled prefix is usable; see `settled_context`.

        The copy is not a precaution but the isolation itself: a side question is
        appended to the last request the way steering is, and these message
        objects belong to the running turn's own history.
        """
        from pcode.aside import settled_context

        history = self.context_history if self.context_history is not None else self.history
        return deepcopy(settled_context(list(history)))

    async def aside(
        self,
        question: str,
        *,
        report=None,
        model: SideModel | None = None,
        settings: dict | None = None,
        after: SideReply | None = None,
        fresh: bool = False,
        framing: Callable[[str], str] | None = None,
        headless: bool = False,
        allow_conductor: bool | None = None,
        steers: list[str] | None = None,
    ) -> SideReply:
        """Answer `question` beside the conversation, recording nothing.

        Returns the answer with the run's messages, conversation id, model and
        settings: everything `after` needs to ask a follow-up to it.

        Nothing here touches conversation state: no journal record, no tree
        node, no plan, and `self.history` is only read. The run is billed to the
        session's token totals, because the tokens were really spent. `report`
        receives `(answer_so_far, activity)` as the answer streams.

        The run is set up the way `_stream` sets up a turn -- same agent, MCP
        toolsets, server list, conversation id, and model settings -- because
        the provider caches a request prefix, and a side question whose
        instructions or tool definitions differ by a byte re-bills the whole
        conversation. Per-run capabilities here add neither instructions nor
        tools; `AsideGuard` refuses the plan and delegation tools at execution
        instead of hiding them.

        `model` runs the question on another model instead. It keeps the same
        agent, tools and history but has no cache to share, so it takes that
        model's own settings rather than the conversation's, and a conversation
        id of its own (see `pcode.conversation_ids`).

        `settings` replaces the conversation's model settings for this question
        alone, which is how `/btw +EFFORT` asks the conversation's own model at
        another effort. It keeps the conversation id: the cache may not match
        at a different effort, but the user asked for that trade.

        `after` asks a follow-up to that earlier reply instead, continuing its
        messages rather than the conversation's newest context, on the agent,
        model, settings and conversation id it ran with. Its history is exactly
        what that run sent plus what it answered, so the follow-up reuses its
        cache, even after /model replaced the conversation's agent. A `model`
        or `settings` given with it, or `fresh` for the conversation's own
        model as it is now, switches the follow-up the way they switch a new
        question: on the conversation's agent and with the conversation id that
        model would get, at the price of that cache.

        `framing` turns `question` into the message sent, in place of the side
        question or follow-up framing; a thread's summary is asked that way.

        `steers` is where the caller puts messages sent while this runs. Each
        model request takes what is there, as steering a turn does, and the
        answer quotes it at that point. What is left when the run ends was
        never sent.
        """
        from pydantic_ai.models import Model

        from pcode.aside import framed, framed_follow_up
        from pcode.aside_guard import SEND_TO_HOST_TOOL, AsideGuard

        agent = self.agent
        inherit = after is not None and not fresh and model is None and settings is None
        if inherit:
            agent = agent if after.agent is None else after.agent
            model = after.model
            settings = after.settings
        from pcode.fallback_chains import FailoverModel

        target_model = model.model if model is not None else agent.model
        created_side_model = None
        from pcode.antigravity import unwrap

        if isinstance(target_model, FailoverModel) and target_model.has_non_side_antigravity():
            # Rebuild any `antigravity:` candidate inside the chain with `side=True`
            # so `/btw` never shares the main conversation's `agy` session or lock.
            created_side_model = target_model.side_copy()
            if model is None:
                model = SideModel(
                    target_model.spec,
                    created_side_model,
                    settings if settings is not None else agent.model_settings,
                )
            else:
                model = SideModel(model.name, created_side_model, model.settings)
        elif (native := unwrap(target_model)) is not None:
            # Never share the main conversation's AcpModel: its lock is
            # held mid-turn and its session would be polluted by the side chat.
            if model is None:
                created_side_model = native.fresh(side=True)
                model = SideModel(
                    f"{native.system}:{native.model_name}",
                    created_side_model,
                    settings if settings is not None else agent.model_settings,
                )
            elif not native._side:
                created_side_model = native.fresh(side=True)
                model = SideModel(model.name, created_side_model, model.settings)
        if after is not None:
            messages = list(after.messages)
        else:
            messages = self.aside_context()
        # A turn in flight ends on a user-role request: its new prompt, or the
        # tool results it is working through. A second user message after one of
        # those is what providers reject as non-alternating roles, so the
        # question joins that request the way steering does, and the run
        # continues from history instead of adding a message of its own.
        joined = bool(messages) and isinstance(messages[-1], ModelRequest)
        if framing is not None:
            framed_question = framing(question)
        else:
            allow_send_to_main = not headless and _agent_has_tool(agent, SEND_TO_HOST_TOOL)
            allow_read_self = not headless and _agent_has_tool(agent, "read_session")
            frame = framed_follow_up if after is not None else framed
            framed_question = frame(
                question,
                allow_send_to_main=allow_send_to_main,
                allow_read_self=allow_read_self,
            )
        pending = [framed_question]
        guard = AsideGuard(headless=headless, allow_conductor=allow_conductor)
        capabilities = [guard, TokenAccounting(record=self.totals.add)]
        if joined:
            capabilities.append(Steering(lambda: [pending.pop()] if pending else []))
        delivered: list[str] = []
        if steers is not None:

            def take_steers() -> list[str]:
                taken = steers[:]
                steers.clear()
                delivered.extend(taken)
                return taken

            # After the question's own, so a steer sent before the first
            # request still follows it.
            capabilities.append(
                Steering(take_steers, lambda: bool(steers), reminder=SIDE_STEERING_REMINDER)
            )
        conversation_id = self._model_conversation(model, "btw")
        other: dict = {}
        if model is not None:
            other = {"model": model.model}
            override = agent.override(model=model.model, model_settings=model.settings)
        elif settings is not None:
            override = agent.override(model_settings=settings)
        else:
            override = nullcontext()
        if inherit:
            # A follow-up belongs to its thread's session, not a fresh one.
            conversation_id = after.conversation_id
        try:
            with override:
                # Hold the model itself too: a turn already in this agent may have
                # entered it for one model of a chain, so the others would close
                # under this run when the turn that switched to them ends.
                held = model.model if model is not None else agent.model
                async with (
                    agent,
                    held if isinstance(held, Model) else nullcontext(),
                    worker_toolsets([self.mcp.live()]),
                    enabled_servers(self.mcp.servers, lambda mcp=self.mcp: mcp.unavailable),
                    agent.run_stream_events(
                        None if joined else pending.pop(),
                        message_history=_for_run(messages),
                        workspace=self._run_workspace(agent),
                        toolsets=[self.mcp.live()],
                        conversation_id=conversation_id,
                        capabilities=capabilities,
                        # Explicit: left out, the library's 50-request default applies.
                        usage_limits=UsageLimits(request_limit=None),
                        **other,
                    ) as events,
                ):
                    answer, messages = await self._aside_answer(events, report, delivered)
        except BaseException:
            if created_side_model is not None:
                created_side_model.retire()
            elif not inherit and model is not None:
                retire = getattr(model.model, "retire", None)
                if callable(retire):
                    retire()
            raise
        return SideReply(
            answer=answer,
            messages=messages,
            conversation_id=conversation_id,
            agent=agent,
            model=model,
            settings=settings,
            summary=guard.summary,
        )

    def _model_conversation(self, model: SideModel | None, kind: str) -> str:
        """The conversation id a run on `model` carries; `None` is the conversation's model.

        Another model gets an id of its own; see `pcode.conversation_ids`.
        """
        if model is None:
            return self.conversation_id
        return model_conversation(self.conversation_id, kind)

    async def _aside_answer(
        self, events, report, delivered: list[str] | None = None
    ) -> tuple[str, list[ModelMessage]]:
        """Collect a side question's answer and its run's messages, reporting progress.

        `delivered` fills with steering as the model is sent it; each message is
        quoted between what was said before and after it.
        """
        from pcode.aside import quoted_steer

        messages: list[ModelMessage] = []
        blocks: list[str] = []
        partial = ""
        activity = "Waiting for model…"
        tools: dict[str, str] = {}

        def publish() -> None:
            if report is not None:
                # Pcode.app takes any other phase to mean the text so far is whole, so
                # a tool that settles beside unfinished text must not replace this one.
                phase = "Responding…" if partial else activity
                report("\n\n".join([*blocks, partial] if partial else blocks), phase)

        def quote_delivered() -> None:
            if delivered:
                blocks.extend(quoted_steer(text) for text in delivered)
                delivered.clear()

        # The phases are the main status row's words, since the viewer draws
        # them with that row: `Thinking…`, `Responding…`, `Run shell · ls`.
        try:
            async for event in events:
                if delivered and not partial:
                    quote_delivered()
                if partial and (
                    isinstance(event, FunctionToolCallEvent)
                    or (isinstance(event, PartStartEvent) and not isinstance(event.part, TextPart))
                ):
                    # Some providers add text to a part that already ended, and no
                    # second end follows: whatever comes next ends it.
                    blocks.append(partial)
                    partial = ""
                if isinstance(event, PartStartEvent) and isinstance(event.part, TextPart):
                    partial += event.part.content
                    activity = "Responding…"
                elif isinstance(event, PartDeltaEvent) and isinstance(event.delta, TextPartDelta):
                    partial += event.delta.content_delta
                    activity = "Responding…"
                elif (
                    isinstance(event, PartStartEvent) and isinstance(event.part, ThinkingPart)
                ) or (
                    isinstance(event, PartDeltaEvent) and isinstance(event.delta, ThinkingPartDelta)
                ):
                    if activity == "Thinking…":
                        continue  # Nothing new to show: thoughts are not the answer.
                    activity = "Thinking…"
                elif isinstance(event, PartEndEvent) and isinstance(event.part, TextPart):
                    if event.part.content:
                        blocks.append(event.part.content)
                    partial = ""
                    if event.next_part_kind is not None:
                        # Such as a tool call, whose arguments can take a while to arrive.
                        activity = "Waiting for model…"
                elif isinstance(event, PartStartEvent) and isinstance(
                    event.part, NativeToolReturnPart
                ):
                    tools.pop(event.part.tool_call_id, None)
                    activity = "Waiting for model…" if not tools else activity
                elif isinstance(event, FunctionToolCallEvent) or (
                    isinstance(event, PartStartEvent) and isinstance(event.part, NativeToolCallPart)
                ):
                    try:
                        args = event.part.args_as_dict()
                    except ValueError, TypeError:
                        args = {}
                    where = target(event.part.tool_name, args)
                    tools[event.part.tool_call_id] = event.part.tool_name
                    activity = label(event.part.tool_name) + (f" · {where}" if where else "")
                elif isinstance(event, FunctionToolResultEvent):
                    tools.pop(event.tool_call_id, None)
                    activity = "Waiting for model…" if not tools else activity
                elif isinstance(event, AgentRunResultEvent):
                    messages = event.result.all_messages()
                    continue
                else:
                    continue
                publish()
        finally:
            # Also when stopped or failed: a steer the model took is in no other list.
            if partial:
                blocks.append(partial)
                partial = ""
            quote_delivered()
            activity = ""
            publish()
        return "\n\n".join(blocks), messages

    async def record_aside(self, aside, conversation: str) -> bool:
        """Journal a settled side question as a branch off its parent; whether it was.

        It becomes a node like a turn's, flagged `side` (see `side_record`):
        the question, what of the answer arrived, the history a follow-up
        continues from, and how it ended. The active node never moves, so a
        turn running meanwhile records on as before. Nothing is recorded for
        a question asked in another conversation, or before this one had a
        turn, since there is no node here for it to branch from; nor for one
        stopped before any answer arrived, which would only be clutter.
        """
        from pcode.diagnostics import strip_controls

        session = self.session

        def recordable() -> bool:
            # Asked again after the snapshot's await: /new or /resume may have
            # replaced the session meanwhile, and its journal is not ours.
            return (
                not self.recovery_blocked
                and self.session is session
                and conversation == self.conversation_id
                and aside.id not in self.tree.nodes
                and aside.parent in self.tree.nodes
                and (session is not None or self.session_factory is None)
            )

        if not recordable() or (aside.status == "cancelled" and not aside.answer.strip()):
            return False
        reply = aside.reply
        started = {
            "prompt": aside.question,
            "run_id": aside.id,
            "parent_id": aside.parent,
            "continuation": False,
            "aside": True,
            "side": {
                "thread": aside.thread,
                "model": aside.model,
                "label": aside.label,
                "effort": aside.effort,
                "session_id": reply.conversation_id if reply is not None else "",
                "elapsed": round(aside.elapsed, 1),
            },
        }
        outcome = {"answered": "turn_completed", "cancelled": "turn_cancelled"}.get(
            aside.status, "turn_failed"
        )
        ending = {
            "run_id": aside.id,
            "side_status": aside.status,
            "side_error": strip_controls(aside.error),
        }
        messages = reply.messages if reply is not None else None
        if session is not None:
            if messages:
                # First, and the only wait: the records below then go in
                # together, so nothing can close the session between them.
                await session.store.save_snapshot(
                    ContinuableSnapshot(
                        run_id=aside.id,
                        step_index=0,
                        messages=messages,
                        conversation_id=self.conversation_id,
                    )
                )
                if not recordable():
                    return False
            session.append("turn_started", sync=True, **started)
            if aside.answer:
                session.event(Message(aside.answer), run_id=aside.id)
            session.append(outcome, sync=True, **ending)
        else:
            tree = self.tree
            tree.consume({"kind": "turn_started", **started})
            if aside.answer:
                tree.consume({"kind": "Message", "run_id": aside.id, "markdown": aside.answer})
            tree.consume({"kind": outcome, **ending})
            tree.nodes[aside.id].history = deepcopy(messages) if messages else None
        if messages and aside.reply is reply:
            # Journaled: a follow-up reads the history back rather than every
            # thread's newest answer holding a copy of the conversation.
            aside.reply = replace(reply, history=self._side_history_reader(aside.id)).released()
        return True

    def _side_history_reader(self, identity: str):
        """Read back what `record_aside` journaled, from that session even after /new."""
        session, tree = self.session, self.tree

        async def read() -> list[ModelMessage]:
            if session is not None:
                return await session.history_at(identity)
            return deepcopy(tree.nodes[identity].history or [])

        return read

    async def side_history(self, identity: str) -> list[ModelMessage]:
        """The history a recorded side question ended with, for a follow-up to continue."""
        if self.session:
            return await self.session.history_at(identity)
        node = self.tree.nodes[identity]
        return deepcopy(node.history or [])

    def mark_side(self, identity: str, how: str) -> None:
        """Note on a side question's node how its thread was kept: merged or summarized."""
        if self.session:
            self.session.append("side_kept", run_id=identity, how=how, sync=True)
        else:
            self.tree.consume({"kind": "side_kept", "run_id": identity, "how": how})

    async def merge_aside(self, leaf: str, base: str | None) -> bool:
        """Continue the conversation from a side thread's `leaf`, if it extends it exactly.

        The thread is already a branch off `base`. When it was asked at the
        active node with nothing since, the conversation moves onto it and
        continues from its last answer. Otherwise the active node stays put --
        moving would drop what the conversation did after the thread was
        asked -- and the branch waits in /tree. Returns whether it moved.
        """
        if self.recovery_blocked:
            raise SessionError(self.recovery_blocked)
        history = await self.side_history(leaf)
        extends = base == self.tree.active and history[: len(self.history)] == self.history
        if extends:
            await self.navigate(leaf)
            self.mark_side(leaf, "merged")
        return extends

    async def summarize_aside(
        self, reply: SideReply, instructions: str = "", *, report=None
    ) -> str:
        """Ask a side thread to summarize itself; returns the summary, recording nothing.

        Asked in the thread, after `reply`, where the questions and answers
        are and its cache is warm. Like any side question it only reads the
        conversation, so it can run beside a turn; the caller sends the
        summary on as a message.
        """
        from pcode.aside import framed_summary, retire_reply

        summary = await self.aside(
            instructions,
            report=report,
            after=reply,
            framing=framed_summary,
            allow_conductor=False,
        )
        retire_reply(summary, keep=reply)
        # Asked to summarize, the model may hand it over through the tool instead.
        return summary.summary or summary.answer

    def _open_session(self) -> SavedSession | None:
        """The session to record in, created on first use as a turn creates it."""
        if self.session is None and self.session_factory is not None:
            self.session = self.session_factory()
            self.conversation_id = self.session.info.id
            self.tree = self.session.tree
        return self.session

    async def compact(self, focus: str = ""):
        """Persist a new branch-local context checkpoint before publishing it."""
        if self.recovery_blocked:
            raise SessionError(self.recovery_blocked)
        from pcode.antigravity import unwrap

        if (native := unwrap(self.agent.model)) is not None:
            return await compact_native(native, self.history, str(self._workspace_dir()), focus)
        usage = RunUsage()
        try:
            async with self.agent:
                result, made = await compact_conversation(self, focus, usage)
        finally:
            # A cancelled/failed summary can still have incurred provider usage.
            self.totals.add(usage)
            if self.session:
                self._save_totals(self.session.info)
                self.session.save_info()
        if not result.changed:
            return result
        record = {
            "node_id": str(uuid4()),
            "parent_id": self.tree.active,
            **made,
            "messages": ModelMessagesTypeAdapter.dump_python(result.messages, mode="json"),
            "plan": [item.model_dump(mode="json") for item in await self.plan_store.get_items()],
        }
        if self.session:
            self.session.append("compaction_checkpoint", sync=True, **record)
        else:
            self.tree.consume({"kind": "compaction_checkpoint", **record})
        self.history = result.messages
        return result

    def close(self) -> None:
        if self.session:
            self.session.close()
        self.mcp.close()
        # `/resume` closes this runtime rather than replacing its agent.
        retire = getattr(self.agent.model, "retire", None)
        if callable(retire):
            retire()
        # Drops the logs of finished jobs only. A still-running job is the
        # whole point of the design and is left alone, still writing its log.
        self.jobs.shutdown()

    def shell_environment(self) -> tuple[Path, dict[str, str] | None]:
        """Where and with what environment `!command` runs: the agent's own shell settings."""
        for capability in self.agent.root_capability.capabilities:
            if isinstance(capability, JobShell):
                return Path(capability.workdir), capability.env
            if isinstance(capability, Shell):
                return self._workspace_dir(), capability.env
        return Path.cwd(), None

    def _workspace_dir(self) -> Path:
        """The directory the agent's `LocalWorkspace` works in, else the process's own."""
        return _local_workspace(self.agent) or Path.cwd()

    @staticmethod
    def _run_workspace(agent) -> Literal["new"] | None:
        """Ask the agent's own `LocalWorkspace` capability for a fresh workspace.

        Pydantic AI records each run's workspace on its responses and, left to
        choose, refuses history recorded in another directory. pcode continues
        sessions elsewhere on purpose (a removed worktree's session moves to the
        mainline, `-C DIR --continue`), and the history stays byte-identical.

        Passing `'new'` (rather than an explicit bare `LocalWorkspaceBackend`)
        still ignores the historical ref while letting `LocalWorkspace` wrap
        the backend with its configured `authority` (e.g. `'none'` in untrusted
        folders) and `path_authority`.
        """
        return "new" if _local_workspace(agent) is not None else None

    async def record_shell(self, run: ShellRun) -> str | ToolReturn:
        """Queue a finished `!command` as a shell tool exchange for the next request.

        It is not written to history yet: nothing has been sent, and a turn
        that fails before its first request must not leave a tool call the
        session's snapshots never saw. `_stream` appends it to the request's
        message history, so the turn's own persistence carries it from then on.
        Returns what the model will see, reduced by the agent's output limits.
        """
        call_id = f"shell_mode_{uuid4().hex[:12]}"
        # What the user's own command printed is saved and sent like any tool result.
        content: str | ToolReturn = STORE.redact(run.tool_result())
        limits = next(
            (c for c in self.agent.root_capability.capabilities if isinstance(c, ToolOutputLimits)),
            None,
        )
        if limits is not None:
            content = await reduce_result(
                limits, call_id=call_id, command=run.command, result=content
            )
        first = not self.history and not self.pending_shell
        self.pending_shell.extend(
            shell_exchange(run.command, content, call_id=call_id, first=first)
        )
        return content

    def continue_kind(self) -> str:
        """What `/continue` will do from the current checkpoint, for UI labelling."""
        from pcode.antigravity import PROVIDER_CONTINUATION_PROMPT

        active = self.tree.nodes.get(self.tree.active)
        if active is None:
            return "checkpoint"
        if self._interrupted_tools() is not None:
            return "interrupted_tools"
        if not self.history:
            return "retry"
        last = self.history[-1]
        if isinstance(last, ModelResponse):
            if active.status != "completed" and not active.continuation:
                return "retry"
            return "regenerate"
        if (
            isinstance(last, ModelRequest)
            and not active.tools
            and not any(
                isinstance(part, (ToolReturnPart, NativeToolReturnPart, RetryPromptPart))
                for part in last.parts
            )
            and not (
                len(last.parts) == 1
                and isinstance(last.parts[0], UserPromptPart)
                and last.parts[0].content == PROVIDER_CONTINUATION_PROMPT
            )
        ):
            return "retry"
        return "checkpoint"

    def resend_prompt(self) -> str:
        """The request /continue asks for again, which labels the resent turn.

        It is not sent again unless the history no longer holds it. After an
        interrupt left tool effects unsettled, `stream` sends it inside a
        briefing on those tools instead.
        """
        if self.recovery_blocked:
            raise SessionError(self.recovery_blocked)
        active = self.tree.nodes.get(self.tree.active)
        if active and active.kind == "aside":
            # Regenerating it here would answer a side question, or a summary
            # of a thread this history does not hold, as a conversation turn.
            raise SessionError(
                "The last exchange came from a side thread; send a message instead of /continue."
            )
        for identity in reversed(self.tree.path(self.tree.active)):
            node = self.tree.nodes[identity]
            if node.kind == "turn" and (request := node.request or node.prompt):
                return request
        raise SessionError("There is no earlier prompt to resend; send a message instead.")

    def _interrupted_tools(self) -> list[dict] | None:
        """The calls an interrupt left unsettled, or None when replaying is safe.

        A briefing turn that did not complete may never have reached the model,
        so it carries its interrupted parent's calls forward along with its own.
        Including them when it did is only repetition; dropping them could
        replay the request that started them.
        """
        tools: list[dict] = []
        blocked = False
        identity = self.tree.active
        while identity is not None:
            node = self.tree.nodes[identity]
            if node.kind != "turn" or node.status == "completed":
                break
            if not (node.resend_blocked or node.request):
                break
            blocked = blocked or node.resend_blocked
            tools[:0] = node.tools
            if not node.request:
                # The interrupted turn the briefings went back to.
                break
            identity = node.parent
        return tools if blocked else None

    async def stream(
        self,
        prompt: str | None,
        *,
        model: SideModel | None = None,
        settings: dict | None = None,
        provider_continuation: bool = False,
        source: str = "",
    ) -> AsyncIterator[Event]:
        """Retry only failed provider requests, with one budget per submitted turn.

        `model` runs this turn alone on another model, and `settings` replaces
        the conversation's model settings for it; see `TurnModel`. Retries keep
        them, so a retried request goes where the failed one went.

        `provider_continuation=True` drains unsolicited post-turn updates from
        a provider that keeps working after a turn settles (such as `agy acp`)
        without sending a new user prompt.

        A history the current credential cannot replay is the exception: the
        same request would be rejected every time, so it is repaired once and
        resent outside that budget. Provider errors arrive here rather than at a
        capability because the model request is streamed, and its failure
        surfaces while the event stream is consumed.

        The whole generator is one profiled span, including the consumer's
        rendering of each event, so a capture separates a session's working cost
        from what it burns sitting at an idle prompt.
        """
        if self.recovery_blocked:
            raise SessionError(self.recovery_blocked)
        # Each checkpoint retry gets a fresh run_id, not a fresh time budget.
        self.context.codex_deadline = ""
        send = prompt
        request = ""
        continue_kind = ""
        if provider_continuation:
            from pcode.antigravity import PROVIDER_CONTINUATION_PROMPT

            if not self.has_provider_wake():
                return
            send = PROVIDER_CONTINUATION_PROMPT
            continue_kind = "background"
        elif send is None:
            from pcode.antigravity import CONTINUE, PROVIDER_CONTINUATION_PROMPT

            original = self.resend_prompt()
            node = self.tree.nodes[self.tree.active]
            continue_kind = self.continue_kind()
            if (tools := self._interrupted_tools()) is not None:
                # The settled history may predate tools that already ran, and
                # resuming it would have the model call them again. Tell it
                # what started instead, as a new message.
                send, request = interrupted_briefing(tools, original), original
            elif not self.history:
                send = original
            # A completed text response would short-circuit Agent.run(None).
            # Regenerate just that response, retaining all settled tool results.
            elif isinstance(self.history[-1], ModelResponse):
                if self.history[-1].tool_calls:
                    raise SessionError("The checkpoint has unsettled tools; cannot resend safely.")
                if node.status != "completed" and not node.continuation:
                    send = original
                else:
                    self.history = self.history[:-1]
            # Never replay a synthetic provider-continuation request as a real
            # user prompt (to Antigravity or after switching models): pop it and
            # send a clean continuation instead.
            if (
                send is None
                and self.history
                and isinstance(self.history[-1], ModelRequest)
                and len(self.history[-1].parts) == 1
                and isinstance(self.history[-1].parts[0], UserPromptPart)
                and self.history[-1].parts[0].content == PROVIDER_CONTINUATION_PROMPT
            ):
                self.history = self.history[:-1]
                send = CONTINUE
        from pcode.fallback_chains import (
            FailoverCandidate,
            FailoverModel,
            expand_profile_fallbacks,
            failover_notice,
            is_rate_limit_error,
            next_failover_index,
        )

        attempt = self.retry_attempts if provider_continuation else 0
        repaired = False
        orphans_checked = False
        undeferred = False
        rehosted = False
        reloaded_auth = False
        self.prompts_reported.clear()
        chosen = None
        failover: FailoverModel | None = None
        failover_borrowed = False
        failover_effort = ""
        failover_conversation_id = self.conversation_id
        failover_settings_override: dict | None = None
        if model is not None and isinstance(model.model, FailoverModel):
            failover = model.model
            failover_borrowed = True
            failover_effort = model.effort
            failover_conversation_id = self._model_conversation(model, "turn")
        elif model is None and isinstance(self.agent.model, FailoverModel):
            failover = self.agent.model
            failover_borrowed = False
            failover_settings_override = settings
            failover_conversation_id = self.conversation_id
        elif model is not None or settings is not None:
            chosen = TurnModel(model, settings, self._model_conversation(model, "turn"))
            if model is not None:
                failover_borrowed = True
                failover_effort = model.effort
                failover_conversation_id = self._model_conversation(model, "turn")
        candidates: list[FailoverCandidate] = (
            list(failover.candidates) if failover is not None else []
        )
        prebound: dict[int, object] = dict(failover.prebound_models) if failover is not None else {}
        cand_settings: dict[int, dict | None] = (
            dict(failover.candidate_settings) if failover is not None else {}
        )
        using_candidates = failover is not None
        profile_backups_loaded = False
        rate_limit_failover = False
        rate_limit_origin = ""
        adopted_candidate_index: int | None = None
        ephemeral_models: list[object] = []
        candidate_index = 0
        # Why the next attempt runs at all. The failed one is already journaled
        # as `turn_failed`; the next attempt's `turn_started` carries this so a
        # reader of the journal sees that attempt superseded, not the turn failed.
        # Only once an attempt was journaled: a first model that fails to
        # resolve has no failed attempt to supersede. Chained notices (a 429,
        # then a backup that fails to resolve) are joined so the cause survives.
        recovery = ""
        attempted = False

        def recovering(text: str) -> None:
            nonlocal recovery
            if attempted:
                recovery = f"{recovery} {text}" if recovery else text
            self.retry_notice(text)

        try:
            while True:
                if using_candidates:
                    try:
                        chosen = self._failover_turn_model(
                            candidates,
                            candidate_index,
                            failover=failover,
                            prebound=prebound,
                            candidate_settings_map=cand_settings,
                            ephemeral_models=ephemeral_models,
                            borrowed=failover_borrowed,
                            effort_override=failover_effort,
                            settings_override=(
                                None
                                if candidates[candidate_index].is_profile_backup
                                else failover_settings_override
                            ),
                            conversation_id=failover_conversation_id,
                        )
                    except Exception as resolve_error:
                        if (
                            not provider_continuation
                            and (
                                nxt := next_failover_index(
                                    candidates, candidate_index, resolve_error, resolving=True
                                )
                            )
                            is not None
                        ):
                            next_idx, kind = nxt
                            recovering(
                                failover_notice(
                                    candidates[candidate_index].spec,
                                    candidates[next_idx].spec,
                                    resolve_error,
                                    kind=kind,
                                )
                            )
                            candidate_index = next_idx
                            attempt = 0
                            reloaded_auth = False
                            continue
                        raise
                turn_had_events = False
                attempt_recovery, recovery, attempted = recovery, "", True
                try:
                    with profiled_activity("turn"):
                        async with aclosing(
                            self._turn(
                                send,
                                chosen,
                                request,
                                provider_continuation=provider_continuation,
                                continue_kind=continue_kind,
                                source=source,
                                recovery=attempt_recovery,
                            )
                        ) as turn:
                            async for event in turn:
                                turn_had_events = True
                                if (
                                    rate_limit_failover
                                    and not failover_borrowed
                                    and using_candidates
                                    and self.context.checkpoint.emitted_output
                                    and adopted_candidate_index != candidate_index
                                ):
                                    adopted_candidate_index = candidate_index
                                    self.failover_activated(
                                        rate_limit_origin or candidates[0].spec,
                                        candidates[candidate_index].spec,
                                    )
                                yield event
                except Exception as error:
                    if provider_continuation:
                        raise
                    # Deferred MCP schemas are this request's shape, not its history:
                    # a provider that rejects them rejects the next turn too, and the
                    # session is stuck until they are sent in full. Repairing before
                    # the checkpoint guard is what keeps a failed *first* request
                    # recoverable, since there is no history to continue from yet.
                    if (
                        not undeferred
                        and not self.recovery_blocked
                        and deferred_schemas_rejected(error)
                    ):
                        if servers := self.mcp.undefer():
                            undeferred = True
                            if self.context.checkpoint.messages is not None:
                                send = None
                            continue_kind = "checkpoint" if send is None else "retry"
                            listed = ", ".join(servers)
                            recovering(
                                "This model rejected hidden MCP tool schemas, so "
                                f"{listed} now {'sends' if len(servers) == 1 else 'send'} "
                                "every tool up front. Retrying…"
                            )
                            continue
                    # A data-residency project rejects the default host on every
                    # request, the first included, so this also runs before the
                    # checkpoint guard. See `openai_region`.
                    if (
                        not rehosted
                        and not self.recovery_blocked
                        and (host := self._follow_region(error, chosen))
                    ):
                        rehosted = True
                        if self.context.checkpoint.messages is not None:
                            send = None
                        continue_kind = "checkpoint" if send is None else "retry"
                        recovering(
                            "This OpenAI key's saved regional host refused it, so pcode "
                            f"sends its requests to {host} again. Retrying…"
                            if host == OPENAI_DEFAULT_HOST
                            else f"This OpenAI project only accepts requests at {host}, so "
                            "pcode now sends them there. Retrying…"
                        )
                        continue
                    if self.context.checkpoint.messages is not None and not self.recovery_blocked:
                        # Results the current login cannot decrypt fail identically on
                        # every attempt, so repair the history once rather than spend
                        # the retry budget on a request that cannot succeed.
                        if not repaired and unreadable_native_results(error):
                            dropped = drop_unreadable_results(self.context.history)
                            if dropped:
                                repaired = True
                                send = None
                                continue_kind = "checkpoint"
                                recovering(
                                    f"Dropped {dropped} unreadable web search "
                                    f"{'result' if dropped == 1 else 'results'} from an earlier "
                                    "sign-in, and retrying…"
                                )
                                continue
                        # A history compacted before the cut learned about native
                        # calls spanning responses still holds the orphans. Checking
                        # the history rather than the wording also covers a 400 that
                        # names an orphaned result instead of a caller.
                        if (
                            not orphans_checked
                            and isinstance(error, ModelHTTPError)
                            and error.status_code == 400
                        ):
                            orphans_checked = True
                            if dropped := drop_orphaned_native_parts(self.context.history):
                                send = None
                                continue_kind = "checkpoint"
                                recovering(
                                    f"Dropped {dropped} server tool "
                                    f"{'block' if dropped == 1 else 'blocks'} whose originating "
                                    "call was compacted away, and retrying…"
                                )
                                continue
                    # Google Cloud ADC credentials cached in memory go stale once
                    # the user reauthenticates on disk (`gcloud auth application-default login`).
                    # Always clear cached credentials on `RefreshError` (even after
                    # earlier steps emitted output) so a later `/continue` reads fresh
                    # ADC, and retry immediately once when disk credentials changed
                    # before any output was emitted.
                    from pcode.google_cloud_login import (
                        is_google_refresh_error,
                        reset_google_cloud_credentials,
                    )

                    if is_google_refresh_error(error):
                        active_target = (
                            chosen.model.model if chosen and chosen.model else self.agent.model
                        )
                        found_gc, should_retry_gc = reset_google_cloud_credentials(active_target)
                        if chosen and chosen.model:
                            # Clear the session model's cache too without letting its stamp
                            # trigger a retry on a freshly resolved borrowed turn model.
                            reset_google_cloud_credentials(self.agent.model)
                        if (
                            not reloaded_auth
                            and not self.recovery_blocked
                            and not self.context.checkpoint.emitted_output
                            and found_gc
                            and should_retry_gc
                        ):
                            reloaded_auth = True
                            if self.context.checkpoint.messages is not None:
                                send = None
                            continue_kind = "checkpoint" if send is None else "retry"
                            recovering(
                                "Google Cloud credentials updated on disk; reloading and retrying…"
                            )
                            continue
                        reloaded_auth = True
                    # Failover across explicit fallback chains, wildcard account
                    # profiles, or the active profile's rate-limit backups before
                    # partial output is emitted (or on stream-start/auth errors).
                    if (
                        not self.recovery_blocked
                        and not self.context.checkpoint.emitted_output
                        and (self.context.checkpoint.messages is not None or not turn_had_events)
                    ):
                        nxt = (
                            next_failover_index(candidates, candidate_index, error)
                            if using_candidates
                            else None
                        )
                        if (
                            nxt is None
                            and not profile_backups_loaded
                            and is_rate_limit_error(error)
                        ):
                            profile_backups_loaded = True
                            from pcode.profiles import active_profile_fallback_models

                            backup_entries = active_profile_fallback_models()
                            if backup_entries:
                                if using_candidates:
                                    tried = [c.spec for c in candidates]
                                    start_group = max((c.group for c in candidates), default=0) + 1
                                else:
                                    current_spec = self._turn_model_spec(model)
                                    tried = [current_spec] if current_spec else []
                                    start_group = 1
                                backups = expand_profile_fallbacks(
                                    backup_entries,
                                    exclude_specs=tried,
                                    start_group=start_group,
                                )
                                if backups:
                                    if not using_candidates:
                                        primary_spec = (
                                            self._turn_model_spec(model) or "current model"
                                        )
                                        candidates = [
                                            FailoverCandidate(primary_spec, group=0),
                                            *backups,
                                        ]
                                        candidate_index = 0
                                        using_candidates = True
                                    else:
                                        candidates.extend(backups)
                                    nxt = next_failover_index(candidates, candidate_index, error)
                        if nxt is not None:
                            next_idx, kind = nxt
                            failed_spec = candidates[candidate_index].spec
                            next_spec = candidates[next_idx].spec
                            if not rate_limit_failover and is_rate_limit_error(error):
                                rate_limit_failover = True
                                rate_limit_origin = failed_spec
                            if self.context.checkpoint.messages is not None:
                                send = None
                            continue_kind = "checkpoint" if send is None else "retry"
                            candidate_index = next_idx
                            attempt = 0
                            reloaded_auth = False
                            recovering(failover_notice(failed_spec, next_spec, error, kind=kind))
                            continue
                    if self.recovery_blocked or self.context.checkpoint.messages is None:
                        raise
                    if attempt == self.retry_attempts or not transient(error):
                        raise
                    # _turn saved the exact failed request, including steering and
                    # compaction. Never infer progress from the length of history.
                    attempt += 1
                    send = None
                    continue_kind = "checkpoint"
                    recovering(
                        f"{error_message(error)} Retrying provider request "
                        f"{attempt}/{self.retry_attempts}…"
                    )
                    await asyncio.sleep(retries.RETRY_DELAY)
                else:
                    if (
                        rate_limit_failover
                        and not failover_borrowed
                        and using_candidates
                        and adopted_candidate_index != candidate_index
                    ):
                        adopted_candidate_index = candidate_index
                        self.failover_activated(
                            rate_limit_origin or candidates[0].spec,
                            candidates[candidate_index].spec,
                        )
                    return
        finally:
            for ephemeral in ephemeral_models:
                retire = getattr(ephemeral, "retire", None)
                if callable(retire):
                    retire()

    def _turn_model_spec(self, model: SideModel | None) -> str:
        """Best-effort `provider[@profile]:model` spec for the model that ran this turn."""
        if model is not None:
            return model.name
        target = self.context.model if self.context.model is not None else self.agent.model
        if isinstance(target, str):
            return target
        tagged = getattr(target, "_pcode_model_spec", None)
        if isinstance(tagged, str) and tagged:
            return tagged
        spec = getattr(target, "spec", None)
        if isinstance(spec, str) and spec:
            return spec
        return str(getattr(target, "model_id", "") or getattr(target, "model_name", "") or "")

    def _failover_turn_model(
        self,
        candidates,
        index: int,
        *,
        failover,
        prebound: dict[int, object],
        candidate_settings_map: dict[int, dict | None],
        ephemeral_models: list[object],
        borrowed: bool,
        effort_override: str = "",
        settings_override: dict | None = None,
        conversation_id: str,
    ) -> TurnModel:
        """Resolve one failover candidate with its own per-model settings."""
        from types import SimpleNamespace

        from pcode.agent import resolve_candidate_model, with_effort
        from pcode.cache_settings import model_settings
        from pcode.preferences import apply_thinking, effort_for, thinking_mode_preference

        candidate = candidates[index]
        if index in prebound:
            candidate_model = prebound[index]
        else:
            # Profile backups always resolve with `side=False` so `antigravity:`
            # can continue mid-turn tool checkpoints; `stream()` retires them
            # in its `finally` block so no `agy` subprocess leaks.
            use_side = False if candidate.is_profile_backup else borrowed
            candidate_model = resolve_candidate_model(candidate.spec, side=use_side)
            prebound[index] = candidate_model
            if candidate.is_profile_backup:
                ephemeral_models.append(candidate_model)
            elif failover is not None and index < len(failover.candidates):
                failover.prebound_models[index] = candidate_model
        if failover is not None and index < len(failover.candidates):
            failover.active_index = index
        if index in candidate_settings_map:
            candidate_settings = candidate_settings_map[index]
        else:
            base_settings = model_settings(candidate.spec)
            effort = effort_override or effort_for(candidate.spec)
            candidate_settings = with_effort(candidate.spec, candidate_model, base_settings, effort)
            holder = SimpleNamespace(model=candidate_model, model_settings=candidate_settings)
            apply_thinking(holder, candidate.spec, thinking_mode_preference())
            candidate_settings = holder.model_settings
        if settings_override is not None:
            candidate_settings = {**(candidate_settings or {}), **settings_override}
        side = SideModel(
            candidate.spec, candidate_model, candidate_settings, effort=effort_override
        )
        return TurnModel(
            side,
            None,
            conversation_id,
            keep_autocompact=not borrowed,
        )

    def _follow_region(self, error: BaseException, chosen: TurnModel | None) -> str | None:
        """The regional host this turn's OpenAI requests now go to, if the error named one."""
        if not wrong_openai_host(error):
            return None
        if isinstance(self.agent.model, str):
            from pydantic_ai.models import infer_model

            # A model still held by name has no client yet to repoint.
            try:
                self.agent.model = infer_model(self.agent.model)
            except Exception:
                return None
        turn = chosen.model.model if chosen and chosen.model else None
        return follow_region(error, [self.agent.model, turn])

    async def _turn(
        self,
        send: str | None,
        chosen: TurnModel | None = None,
        request: str = "",
        *,
        provider_continuation: bool = False,
        continue_kind: str = "",
        source: str = "",
        recovery: str = "",
    ) -> AsyncIterator[Event]:
        """Run one attempt. A `None` prompt continues from history without adding to it.

        `request` is the user's request when `send` is a briefing wrapping it.
        `recovery` is the notice for an automatic retry or failover after the
        previous attempt failed.
        """
        prompt = "" if provider_continuation else (send or "")
        is_continuation = send is None or provider_continuation
        # This turn's state, read and written through one object rather than
        # through the runtime. One turn runs at a time, so it is still the
        # active branch's context; a second turn would be given its own.
        context = self.context
        # Restored if this turn fails before sending anything, so the marker
        # never outlives the prompt it was added for.
        self.interrupt_cancel = False
        self.last_turn_interrupted = False
        unmarked = marked = context.history
        if send is not None:
            context.history = marked = mark_unanswered(context.history, self._last_turn())
            # Kept when a failed request is resumed: it may carry the user's message.
            context.held_results.reset()
        context.checkpoint = RequestCheckpoint()
        saved = self._open_session()
        run_id = str(uuid4())
        extra: dict[str, str] = {}
        if continue_kind:
            extra["continue_kind"] = continue_kind
        if source:
            extra["source"] = source
        if recovery:
            extra["recovery"] = recovery
        if saved:
            saved.append(
                "turn_started",
                prompt=prompt,
                run_id=run_id,
                parent_id=self.tree.active,
                continuation=is_continuation,
                request=request,
                sync=True,
                **extra,
            )
            saved.fork_draft = ""
            if not is_continuation:
                from pcode.notifications import message_arrived

                message_arrived(saved.directory.parent, saved.info.id, source)
            saved.info.status = "running"
            self.record_settings(saved.info)
            saved.save_info()
            self.turn_journaled()
        else:
            self.tree.consume(
                {
                    "kind": "turn_started",
                    "prompt": prompt,
                    "continuation": is_continuation,
                    "request": request,
                    "run_id": run_id,
                    "parent_id": self.tree.active,
                    **extra,
                }
            )
        self.inspections.run_id = run_id
        context.run_id = run_id
        context.worker_sources.clear()
        resolved_workers: dict[str, str] = {}
        context.compaction_usage = RunUsage()
        tools_started = False
        try:
            async with (
                session_changes.following(
                    saved.directory if saved else None, self._workspace_dir()
                ),
                aclosing(
                    self._stream(
                        send,
                        context,
                        chosen,
                        source=source,
                        provider_continuation=provider_continuation,
                    )
                ) as stream,
            ):
                async for event in stream:
                    if isinstance(event, ToolStarted):
                        tools_started = True
                    if isinstance(event, (TextDelta, ThinkingDelta, Message, ToolStarted)):
                        context.checkpoint.emitted_output = True
                    if (
                        isinstance(event, WorkerStatus)
                        and event.model
                        and (event.workspace or event.reason or event.call_id in resolved_workers)
                        and resolved_workers.get(event.call_id) != event.model
                    ):
                        # A fallback can change the final model after workspace selection.
                        resolved_workers[event.call_id] = event.model
                        # Only the resolved identity belongs in replay. Never journal a
                        # worker's questions, fallback text or other transient updates.
                        lead, default_reason = context.worker_sources.get(
                            event.call_id, (None, None)
                        )
                        reason = event.reason or default_reason
                        event = replace(event, lead=lead, reason=reason)
                        if saved:
                            saved.event(
                                WorkerStatus(
                                    event.call_id,
                                    event.worker_id,
                                    model=event.model,
                                    lead=lead,
                                    reason=reason,
                                ),
                                run_id=run_id,
                            )
                    if isinstance(
                        event,
                        (
                            PlanPreview,
                            ChildPlan,
                            ChildText,
                            WorkerStatus,
                            CommandOutput,
                            EditPreview,
                        ),
                    ):
                        # Unexecuted arguments and a sub-agent's transient plan
                        # and prose must never enter replay/tree history.
                        yield event
                        continue
                    if isinstance(event, ResponseEnd):
                        # The reverse: a journal record nothing draws. Not
                        # yielded, so a client attached with older code never
                        # meets an event kind it cannot decode.
                        if saved:
                            saved.event(event, run_id=run_id)
                        # Showing which model answered must never end the turn.
                        try:
                            self.response_ended(event)
                        except Exception:
                            logging.getLogger(__name__).warning(
                                "Could not show the served model", exc_info=True
                            )
                        continue
                    if saved:
                        saved.event(event, run_id=run_id)
                    if saved is None:
                        # Named with its turn, the way the journal records it.
                        record = {"kind": type(event).__name__, **asdict(event)}
                        record["run_id"] = record.get("run_id") or run_id
                        self.tree.consume(record)
                    if saved is None and isinstance(
                        event, (ToolStarted, ToolSummary, EditCompleted)
                    ):
                        self.inspections.event(event)
                    yield event
        except BaseException as error:
            resend_blocked = tools_started and context.checkpoint.messages is None
            cancelled = isinstance(
                error, (asyncio.CancelledError, KeyboardInterrupt, GeneratorExit)
            )
            self.last_turn_interrupted = bool(cancelled and self.interrupt_cancel)
            # The model the failed request went to, which a `$MODEL` turn chose.
            ran_on = context.model or self.agent.model
            if saved:
                self._save_totals(saved.info)
            self.inspections.settle("interrupted" if cancelled else "unknown")
            if saved:
                abandoned = (
                    {"abandoned_delegations": deepcopy(context.abandoned_delegations)}
                    if context.abandoned_delegations
                    else {}
                )
                saved.append(
                    "turn_cancelled" if cancelled else "turn_failed",
                    run_id=run_id,
                    error=error_details(error),
                    provider_context=provider_context(ran_on),
                    resend_blocked=resend_blocked,
                    sync=True,
                    **abandoned,
                )
                if not cancelled:
                    # A bug reaches the user as a type and a message; the frames
                    # that name the responsible line live only in this process.
                    # Stopping on purpose is not a defect worth a traceback.
                    saved.record_error(
                        error,
                        run_id=run_id,
                        provider_context=provider_context(ran_on),
                    )
                if cancelled:
                    saved.info.status = "interrupted" if self.interrupt_cancel else "cancelled"
                else:
                    saved.info.status = "failed"
                saved.save_info()
                try:
                    # Keep completed tool results even if the *following* request
                    # failed. Never silently re-run a side effect on retry.
                    checkpoint = context.checkpoint
                    if checkpoint.messages is not None:
                        # The failed request already carried any shell-mode
                        # exchange; recovering it below must not queue it twice.
                        if not provider_continuation:
                            context.pending_shell = []
                        # Override any partial response saved during unwind. This
                        # also persists a bare first prompt, which Harness omits.
                        await saved.store.save_snapshot(
                            ContinuableSnapshot(
                                run_id=run_id,
                                step_index=checkpoint.step,
                                messages=checkpoint.messages,
                                conversation_id=self.conversation_id,
                            )
                        )
                    context.history = await saved.recover()
                except SessionError as recovery_error:
                    self.recovery_blocked = str(recovery_error)
            else:
                cancelled = isinstance(
                    error, (asyncio.CancelledError, KeyboardInterrupt, GeneratorExit)
                )
                if context.checkpoint.messages is not None:
                    if not provider_continuation:
                        context.pending_shell = []
                    context.history = context.checkpoint.messages
                elif context.history is marked:
                    # Untouched since: nothing was sent. Failed auto-compaction
                    # instead leaves the settled tool results it recovered.
                    context.history = unmarked
                abandoned = (
                    {"abandoned_delegations": deepcopy(context.abandoned_delegations)}
                    if context.abandoned_delegations
                    else {}
                )
                self.tree.consume(
                    {
                        "kind": "turn_cancelled" if cancelled else "turn_failed",
                        "run_id": run_id,
                        "resend_blocked": resend_blocked,
                        **abandoned,
                    }
                )
                self.tree.nodes[run_id].history = deepcopy(context.history)
            raise
        else:
            self.inspections.settle("unknown")
            if saved:
                saved.append("turn_completed", run_id=run_id, sync=True)
                saved.info.status = "complete"
                saved.info.turns = self.turns
                self._save_totals(saved.info)
                saved.save_info()
            else:
                self.tree.consume({"kind": "turn_completed", "run_id": run_id})
                self.tree.nodes[run_id].history = deepcopy(context.history)

        finally:
            self.interrupt_cancel = False
            # The auto-compaction summarizer is its own agent run: its usage
            # reaches neither `after_model_request` nor this run's result. It is
            # reset per attempt, so a retry loop cannot double-count it.
            self.totals.add(context.compaction_usage)
            context.context_history = None

    def _last_turn(self):
        """The active branch's latest turn, looking past compactions of it.

        A compaction node is always `completed`, yet the tail it keeps can still
        end in the request a cancelled turn left unanswered.
        """
        for identity in reversed(self.tree.path(self.tree.active)):
            node = self.tree.nodes[identity]
            if node.kind != "compaction":
                return node
        return None

    @asynccontextmanager
    async def _following(self, agent: Agent):
        """Layer the current agent's settings on each request, as `FollowAgent` does its model.

        A run otherwise captures its agent's settings when it starts, so a
        mid-turn `/model` or `/effort` would reach the next turn only. Read per
        request, the new agent's settings replace the old ones outright: none of
        the old model's keys carry over to the new one.
        """
        with agent.override(model_settings=lambda ctx: self.agent.model_settings):
            yield

    def _consume_steering(self, run_id: str, *, defer_commit: bool = False) -> list:
        if defer_commit:
            # Let TypeError propagate when `take_steering` doesn't accept `defer_commit`,
            # so `Steering.take_deferred` falls back to eager `take()` with a no-op commit.
            messages = self.take_steering(defer_commit=True)
            # Keep `Steer` objects intact so `_commit_steering` records `sent_at`.
            return list(messages)
        try:
            messages = self.take_steering(defer_commit=False)
        except TypeError:
            messages = self.take_steering()
        self._journal_steering(run_id, messages)
        # Plain text onward: the stamp is for the journal, not the model request.
        return [str(text) for text in messages]

    def _commit_steering(self, run_id: str, messages: list) -> None:
        self.commit_steering(messages)
        self._journal_steering(run_id, messages)

    def _journal_steering(self, run_id: str, messages: list) -> None:
        if self.session:
            from pcode.notifications import message_arrived

            for text in messages:
                message_arrived(
                    self.session.directory.parent,
                    self.session.info.id,
                    getattr(text, "source", ""),
                )
                # When it was typed, beside the record's own delivery `time`:
                # the gap is how long the tools ahead of it held it back.
                sent = {"sent_at": text.sent_at} if hasattr(text, "sent_at") else {}
                if getattr(text, "source", ""):
                    sent["source"] = text.source
                self.session.append("steering", run_id=run_id, prompt=str(text), **sent)

    def _run_capabilities(
        self, context: TurnContext, chosen: TurnModel, *, provider_continuation: bool = False
    ) -> list:
        """Per-run capabilities bind to this turn's context, not to the runtime:
        what they publish and rewrite belongs to this turn."""
        run_id = context.run_id
        return (
            ([StepPersistence(store=self.session.store)] if self.session else [])
            + [
                Steering(
                    lambda *, defer_commit=False: self._consume_steering(
                        run_id, defer_commit=defer_commit
                    ),
                    lambda: self.has_steering(),
                    # A message naming images brings them, as a prompt does.
                    prepare=lambda text: model_content(
                        self, text, context.model or self.agent.model
                    ),
                    reminder=STEERING_REMINDER,
                    commit_messages=lambda messages: self._commit_steering(run_id, messages),
                    held_results=context.held_results,
                ),
            ]
            # Provider continuations send no prompt over ACP, so keep pcode's
            # job and abandoned-delegation notices queued for the next real prompt.
            + (
                []
                if provider_continuation
                else [
                    # Finished jobs reach the model here rather than by
                    # being polled for; see `pcode.job_notices`. Ahead of the
                    # checkpoint, so a saved request carries the notices it
                    # was really sent with, as steering and compaction do.
                    JobNotices(self.jobs),
                    AppControlNotes(),
                    AbandonedDelegations(context.abandoned_delegations),
                ]
            )
            # The team's worker default and the lead's reminder; no tools or
            # instructions, so the cached prompt prefix is the same either way.
            + self._team_capabilities(context, remind=not provider_continuation)
            + [
                context.checkpoint,
                TokenAccounting(record=self.totals.add),
                ContextTracking(self, context),
                ResponseBoundary(),
            ]
            # Compaction rewrites the conversation's history, so it is
            # judged on the conversation's model, never on a model one
            # `$MODEL` turn borrowed: its window and summarizer would
            # decide what the conversation keeps from then on.
            # Installed whatever `auto_compact` says; it checks that per request.
            + (
                [AutoCompaction(self, context)]
                if chosen.model is None or chosen.keep_autocompact
                else []
            )
            # A borrowed turn or provider continuation keeps its model to the end.
            # Pydantic AI refuses to resume a suspended response under a model
            # selector, so a turn continuing one stays on its model too.
            + (
                []
                if provider_continuation or chosen.borrowed or ends_suspended(context.messages())
                else [FollowAgent(lambda: self.agent, context)]
            )
        )

    def _team_capabilities(
        self, context: TurnContext | None = None, *, remind: bool = True
    ) -> list:
        from pcode.teams import TeamCapability

        return [
            TeamCapability(
                lambda: self.team,
                sources=(context or self.context).worker_sources,
                session_dir=self._policy_dir,
                worker_slots=self._worker_slots,
                warning_notice=lambda text: self.warning_notice(text),
                token_spent=self.worker_tokens,
                remind=remind,
            )
        ]

    async def _translator(
        self, context: TurnContext, agent: Agent, *, provider_continuation: bool = False
    ) -> EventTranslator:
        capabilities = agent.root_capability.capabilities
        plan_items = [item.model_dump(mode="json") for item in await context.plan_store.get_items()]
        plan_preview = (
            StreamingPlanPreview() if any(isinstance(c, Planning) for c in capabilities) else None
        )
        # Relative edit paths resolve from the workspace, whatever `root_dir` bounds.
        writable = any(isinstance(c, FileSystem) and not c.read_only for c in capabilities)
        edit_preview = StreamingEditPreview(self._workspace_dir()) if writable else None
        from pcode.ext import user_extension_tool_names

        return EventTranslator(
            self,
            context,
            plan_items,
            plan_preview=plan_preview,
            edit_preview=edit_preview,
            provider_continuation=provider_continuation,
            extension_tools=user_extension_tool_names(capabilities),
        )

    async def _stream(
        self,
        prompt: str | None,
        context: TurnContext,
        chosen: TurnModel | None = None,
        *,
        source: str = "",
        provider_continuation: bool = False,
    ) -> AsyncIterator[Event]:
        from pcode.antigravity import unwrap

        context.model = None
        await self.refresh_context()
        # One agent for the whole entry: a `/model` landing at one of these
        # awaits must not set up one agent and run another.
        agent = self.agent
        self._persist_child_runs(agent)
        translator = await self._translator(
            context, agent, provider_continuation=provider_continuation
        )
        chosen = chosen or TurnModel(None, None, self.conversation_id)
        context.model = chosen.model.model if chosen.model is not None else agent.model
        ag_model = unwrap(context.model) if provider_continuation else None
        if provider_continuation and (
            ag_model is None or not ag_model.has_pending_wake(context.history)
        ):
            # Model switched or wake cleared during `refresh_context()`: exit cleanly
            # rather than sending the synthetic placeholder to another provider.
            return
        content = (
            prompt if provider_continuation else await model_content(self, prompt, context.model)
        )
        continuation_ctx = ag_model.continuation() if ag_model is not None else nullcontext()
        history_for_run = context.history if provider_continuation else context.messages()
        # Use the session ID, not a borrowed model's conversation ID. Keep this
        # on the lead run only, not the reusable agent or the user's prompt.
        review = None
        if agent.name != "pcode-conductor":
            workspace = _local_workspace(agent)
            if workspace is None and self.session is not None:
                workspace = Path(self.session.info.workspace)
            if workspace is not None:
                review = await asyncio.to_thread(
                    review_instruction, workspace, self.conversation_id
                )
        # Unlike run_stream(), this completes the tool loop even when the model
        # sends explanatory text alongside its tool calls.
        # Enter the agent too: a run alone does not own a statically supplied
        # model's HTTP client. Exit closes it on success, failure, or cancellation.
        async with (
            chosen.applied(agent) if chosen.borrowed else self._following(agent),
            agent,
            chosen.model.model if chosen.model is not None else nullcontext(),
            worker_toolsets([self.mcp.live()]),
            enabled_servers(self.mcp.servers, lambda mcp=self.mcp: mcp.unavailable),
        ):
            with (
                continuation_ctx,
                change_events.capture(self.session, context.run_id),
                session_prs.capture(self.session.directory if self.session else None),
            ):
                async with agent.run_stream_events(
                    content,
                    message_history=_for_run(history_for_run),
                    instructions=review,
                    workspace=self._run_workspace(agent),
                    toolsets=[self.mcp.live()],
                    conversation_id=chosen.conversation_id,
                    # A borrowed model's conversation may predate opening the session.
                    # Give session-bound tools the actual owner and trigger of this run.
                    metadata={
                        "pcode_session_id": self.session.info.id if self.session else "",
                        "pcode_source": source,
                    },
                    run_id=context.run_id,
                    **({"model": chosen.model.model} if chosen.model is not None else {}),
                    capabilities=self._run_capabilities(
                        context, chosen, provider_continuation=provider_continuation
                    ),
                    # Explicitly disable the cap; omitting this restores the library default.
                    usage_limits=UsageLimits(request_limit=None),
                ) as events:
                    async for event in events:
                        # Closed here, not by GC, when the consumer stops mid-event.
                        async with aclosing(translator.translate(event)) as outputs:
                            async for out in outputs:
                                yield out


def ends_suspended(history: list[ModelMessage]) -> bool:
    """Whether `history` ends in a response a provider paused, which the next run resumes."""
    last = history[-1] if history else None
    return isinstance(last, ModelResponse) and last.state == "suspended"


CANCELLED_MARKER = "[Request interrupted by user]"
UNANSWERED_MARKER = "[Request ended without a response]"


def mark_unanswered(history: list[ModelMessage], node) -> list[ModelMessage]:
    """Close a request the previous turn left unanswered before a new prompt follows it.

    A cancelled or failed turn keeps the request it sent, so completed tool
    results are never re-run. Without a marker the next prompt lands right
    after it as another user message; providers merge the two, and the model
    reads the abandoned prompt and the new one as a single message ("is" then
    "ci is failing" arrives as "isci is failing"). The marker goes on the
    trailing request itself, so its `interrupted` state, which tells Pydantic
    AI to close out dangling tool calls, is kept. `/continue` sends no new prompt,
    so it still repeats the request exactly as it was.
    """
    if node is None or node.status == "completed" or not history:
        return history
    last = history[-1]
    if not isinstance(last, ModelRequest):
        return history
    marker = CANCELLED_MARKER if node.status == "cancelled" else UNANSWERED_MARKER
    tail = last.parts[-1] if last.parts else None
    if isinstance(tail, UserPromptPart) and tail.content in (CANCELLED_MARKER, UNANSWERED_MARKER):
        return history
    return [*history[:-1], replace(last, parts=[*last.parts, UserPromptPart(marker)])]


def interrupted_briefing(tools: list[dict], request: str) -> str:
    """What /continue sends after a turn stopped with tool effects its history lacks."""
    lines = [
        "Your previous turn was interrupted after it had started tools, so some of "
        "their effects may already be in place even where no result came back:"
    ]
    for tool in tools:
        outcome = tool["outcome"] or "no result, interrupted"
        label = f": {tool['label']}" if tool["label"] else ""
        lines.append(f"- {tool['name']}{label} ({outcome})")
    if not tools:
        lines.append("- (the calls were not recorded)")
    return "\n".join(lines) + BRIEFED_REQUEST + request


RETRY_CEILING = re.compile(r"^Tool '(?P<tool>[^']+)' exceeded max retries count of (?P<limit>\d+)")


def retry_ceiling(error: Exception) -> str | None:
    """Explain a turn that ended because a tool call could not be corrected in time.

    This is a local failure, not a provider one: the model kept sending
    arguments the tool's schema rejected (or the tool kept raising ModelRetry),
    and Pydantic AI stopped offering corrections. Saying "check your
    credentials and connectivity" for it sends the reader to the wrong place.

    Name the tool and the fields that failed, never their values: a rejected
    argument is model-authored content that can quote a file or a secret.
    """
    from pydantic_ai.exceptions import ToolRetriesExceeded

    cause = error.__cause__
    if cause is None:
        return None
    if isinstance(error, ToolRetriesExceeded):
        # Pydantic AI 2.82 on: the tool and limit come structured.
        tool, limit = error.tool_name, error.max_retries
    elif type(error).__name__ == "UnexpectedModelBehavior" and (
        match := RETRY_CEILING.match(str(error))
    ):
        tool, limit = match["tool"], int(match["limit"])
    else:
        return None
    fields = ""
    if callable(getattr(cause, "errors", None)):
        try:
            names = {
                ".".join(str(part) for part in entry.get("loc", ()))
                for entry in cause.errors()
                if entry.get("loc")
            }
        except Exception:
            names = set()
        if names:
            fields = " Rejected argument: " + ", ".join(sorted(names)) + "."
    last_cause = getattr(error, "last_cause", None)
    if last_cause in ("unknown_tool", "unavailable_tool"):
        # The name is the model's own text; say so rather than present it as a tool.
        return (
            f"The model kept calling a tool that isn't available here (`{tool}`) more times "
            f"than the retry limit ({limit}) allowed, so the turn stopped. Nothing is wrong "
            "with the model or the connection; rephrasing the request usually clears it."
        )
    reason = (
        "arguments that failed validation"
        if type(cause).__name__ == "ValidationError"
        else "a call the tool rejected"
    )
    return (
        f"The model sent {reason} to `{tool}` more times than the retry limit "
        f"({limit}) allowed, so the turn stopped.{fields} "
        "Nothing is wrong with the model or the connection; rephrasing the request "
        "usually clears it. Raise the budget with `/config set tool_retries N`. "
        "See the saved session diagnostics."
    )


CODEX_LOGIN_HINT = "Run `/login openai-codex` (or `codex login`, then restart pcode)."

# Packages whose exceptions mean an MCP server failed, not the model or provider.
_MCP_AUTH_PACKAGES = OAUTH_PACKAGES
_MCP_PACKAGES = ("mcp", "fastmcp", "pydantic_ai.mcp", "pcode.mcp", *_MCP_AUTH_PACKAGES)


def _mcp_failure(error: BaseException) -> str | None:
    """`"auth"` or `"server"` when an MCP client raised the error or its explicit cause.

    Recognized by the raising package, never by message text: an MCP tool call
    that fails mid-turn otherwise reaches the generic guess, which blames the
    model and provider.
    """
    found = None
    for _ in range(8):
        module = type(error).__module__
        if any(module == pkg or module.startswith(f"{pkg}.") for pkg in _MCP_AUTH_PACKAGES):
            return "auth"
        if any(module == pkg or module.startswith(f"{pkg}.") for pkg in _MCP_PACKAGES):
            found = "server"
        if error.__cause__ is None:
            break
        error = error.__cause__
    return found


def content_filter_message(error: ContentFilterError) -> str:
    """Name the refusal and its category from the response in `error.body`.

    Only `provider_details`' refusal fields are read; the rest of the body
    (the serialized response) stays in the diagnostics log.
    """
    details = None
    try:
        responses = json.loads(error.body or "")
        details = responses[0].get("provider_details")
    except Exception:  # noqa: BLE001 - describing an error must not raise (RecursionError too).
        pass
    return refusal_text(
        "The provider's content filter refused this request. Not a login or connection "
        "problem: it judged the conversation's content.",
        details if isinstance(details, dict) else None,
    )


_MISSING_ENV = re.compile(r"Set the `([A-Z][A-Z0-9_]*)` environment variable")


def error_message(error: Exception, *, unexpected: str | None = None) -> str:
    """Don't print raw provider bodies/validation inputs; they can contain secrets.

    `unexpected` replaces the closing guess for an unrecognized error, which
    otherwise blames the model or provider: right for a turn, wrong for a
    slash command that never reached one.
    """
    if isinstance(error, BaseExceptionGroup) and error.exceptions:
        return error_message(error.exceptions[0], unexpected=unexpected)
    if getattr(type(error), "sanitized", False):
        # Already passed through here in the session host that raised it.
        return str(error)
    from pcode.auth import LoginError
    from pcode.compaction import CompactionError
    from pcode.workspace import WorkspaceGoneError
    from pcode.worktree import WorktreeError

    if isinstance(error, (CompactionError, WorktreeError, WorkspaceGoneError)):
        # All three carry only local paths and git's own messages.
        return str(error)
    name = type(error).__name__
    if isinstance(error, (SessionError, LoginError)):
        # LoginError contains only fixed, sanitized setup/refresh guidance.
        return str(error)
    if message := registration_message(error):
        return message
    if (mcp := _mcp_failure(error)) is not None:
        # SDK messages can carry token-endpoint bodies; the diagnostics log has them.
        if mcp == "auth":
            return (
                f"MCP server sign-in failed ({name}), not the model or provider. "
                "Retry with `/mcp enable NAME`, or `/mcp logout NAME` to start over. "
                "See the saved session diagnostics."
            )
        if (failed := find_cause(error, MCPConnectError)) is not None:
            # Fixed text, the server name, and the config path only.
            return f"{failed} Not the model or provider. See the saved session diagnostics."
        return (
            f"MCP server request failed ({name}), not the model or provider. "
            "Check it with `/mcp list`, or turn it off with `/mcp disable NAME`. "
            "See the saved session diagnostics."
        )
    if isinstance(error, UsageLimitExceeded):
        # A budget the run was given, not the provider failing; the generic
        # closing guess below sent people checking credentials. The library's message
        # is fixed text plus the limit, followed by a docs pointer we drop.
        reason = str(error).split(". ", 1)[0].rstrip(".")
        return f"Stopped at a usage limit, not a provider error: {reason}."
    if isinstance(error, ContentFilterError):
        # A policy refusal, not a failure: the generic closing guess below sent
        # people re-running /login, which cannot help.
        return content_filter_message(error)
    from pcode.claude_sdk import failure_hint

    if (hint := failure_hint(error)) is not None:
        return hint
    if is_unknown_model(error):
        # A saved session or preference can name a provider pcode has dropped.
        text = str(error)
        return f"{text}{'' if text.endswith(('.', '?')) else '.'} Pick one with /model."
    if name == "UserError" and "Codex CLI credentials" in str(error):
        return f"Provider login missing or invalid. {CODEX_LOGIN_HINT}"
    if name == "UserError" and "ANTHROPIC_API_KEY" in str(error):
        # pcode defers the model check so the terminal opens without a key;
        # the failure then surfaces here, on the first prompt.
        from pcode.models import anthropic_credential_hint

        return f"ANTHROPIC_API_KEY is not set. {anthropic_credential_hint()}"
    if name == "UserError" and (missing := _MISSING_ENV.search(str(error))):
        # Pydantic AI's providers say "Set the `X` environment variable ...";
        # echo only the variable's name. A session host inherits the environment
        # of whatever started it, so a key exported by one project's .envrc is
        # absent from a host launched elsewhere.
        return (
            f"{missing[1]} is not set in this session's environment. Export it "
            "(e.g. in the project's .envrc) where pcode or the session was started, "
            "then restart, or pick another model with /model."
        )
    if name == "CredentialsRefreshError":
        # Recognize only fixed public error codes, never echo token-endpoint bodies.
        for code in (
            "refresh_token_invalidated",
            "refresh_token_reused",
            "refresh_token_expired",
            "invalid_grant",
        ):
            if code in str(error):
                return f"Provider login is no longer valid ({code}). {CODEX_LOGIN_HINT}"
        return f"Provider token refresh failed. {CODEX_LOGIN_HINT}"
    from pcode.google_cloud_login import GOOGLE_CLOUD_LOGIN_HINT, is_google_refresh_error

    if is_google_refresh_error(error):
        return f"Google Cloud credentials expired. {GOOGLE_CLOUD_LOGIN_HINT}"
    if "Credential" in name or "Authentication" in name:
        return f"Authentication failed ({name}). Refresh your provider login and restart."
    if (quota := quota_message(error)) is not None:
        return quota
    if "AcpError" in transport_types(error) and transient(error):
        from pcode.antigravity import AcpError

        agy_cause = find_cause(error, AcpError)
        text = str(agy_cause if agy_cause is not None else error).lower()
        if "network issue" in text:
            return (
                "Could not communicate with Antigravity. "
                "Check network/proxy settings and provider availability, then retry when ready. "
                "See the saved session diagnostics."
            )
        return (
            "Antigravity's backend returned a transient error. See the saved session diagnostics."
        )
    status = getattr(error, "status_code", None)
    if status is not None:
        details = error_details(error)
        detail = details.get("provider_message", "")
        suffix = f" {detail}" if detail else " See the saved session diagnostics."
        if "reasoning summar" in detail.lower():
            # An unverified OpenAI organisation, refused the summaries that
            # `/show-thinking activity-panel` and `scrollback` ask for.
            suffix += " `/show-thinking off` stops asking for them."
        return f"Provider request failed (HTTP {status}).{suffix}"
    if mixed_code_error(error):
        return f"Part of pcode did not load: {str(error).partition(' (/')[0]}."
    if isinstance(error, ImportError):
        return "Provider dependency missing. Install its pydantic-ai-slim extra and try again."
    if (exhausted := retry_ceiling(error)) is not None:
        return exhausted
    # SDKs wrap transport failures in ModelAPIError. Classify the bounded cause
    # chain, but never echo transport text: it may contain URLs or credentials.
    names = transport_types(error)
    if "RemoteProtocolError" in names:
        return (
            "Provider connection closed or returned an incomplete/invalid response. "
            "Check provider/proxy connectivity and retry when ready. "
            "See the saved session diagnostics."
        )
    if "ModelRequestTimeout" in names:
        from pydantic_ai.exceptions import ModelRequestTimeout

        # Pydantic AI's own message: the model name and the seconds, nothing private.
        return f"{find_cause(error, ModelRequestTimeout)}."
    if "StreamIdleTimeout" in names:
        from pcode.stream_timeout import StreamIdleTimeout

        cause = find_cause(error, StreamIdleTimeout)
        return f"{cause.message}." if cause is not None else "Model stream went idle."
    if names & {"APITimeoutError", "ConnectTimeout", "ReadTimeout", "WriteTimeout"}:
        return (
            "Provider request timed out. Check provider/proxy connectivity and retry when ready. "
            "See the saved session diagnostics."
        )
    if names & {"APIConnectionError", "ConnectError", "ReadError", "WriteError"}:
        return (
            "Could not communicate with the provider. "
            "Check network/proxy settings and provider availability, then retry when ready. "
            "See the saved session diagnostics."
        )
    if unexpected is not None:
        return f"{unexpected} ({name})."
    return f"Run failed ({name}). Check the model string, provider credentials, and connectivity."
