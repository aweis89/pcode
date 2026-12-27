"""Translate one agent run's Pydantic AI events into pcode's runtime events.

`agent.run_stream_events` yields typed upstream events: model parts streaming
in, tool calls and results, and the harness's shell, delegation and file
events. `EventTranslator.translate` turns each into the plain dataclasses in
`pcode.runtime` that the terminal renders. It holds the per-run bookkeeping
that pairs a tool's start with its end.
"""

import asyncio
import re
from collections.abc import AsyncIterator, Iterator
from dataclasses import replace
from datetime import datetime, timezone
from time import monotonic
from typing import TYPE_CHECKING, Any

from pydantic_ai import (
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
)
from pydantic_ai.messages import (
    ModelResponse,
    NativeToolCallPart,
    NativeToolReturnPart,
    ToolCallPart,
)
from pydantic_ai_harness.shell import (
    CommandFinishedEvent,
    CommandOutputEvent,
    CommandStartedEvent,
)
from pydantic_ai_harness.sub_agents import DelegationFinishedEvent, DelegationStartedEvent

from pcode import tool_pictures
from pcode.antigravity_tools import BridgedToolFinished, BridgedToolStarted
from pcode.background_delegation import (
    DelegatesPending,
    DelegationDelivered,
    DelegationDetached,
)
from pcode.cache_warnings import CacheBustEvent
from pcode.capability_notice import displayed_result
from pcode.delegation import ChildActivity, ChildOutput
from pcode.diagnostics import strip_controls
from pcode.edit_preview import StreamingEditPreview
from pcode.filesystem import FileChangeEvent
from pcode.images import ImagesRefusedEvent
from pcode.inspection import capture
from pcode.models import OWN_LOOP_PROVIDERS
from pcode.plan_preview import StreamingPlanPreview
from pcode.response_boundary import ResponseEnded
from pcode.runtime import (
    CacheBust,
    ChildPlan,
    ChildText,
    Event,
    Message,
    PlanUpdated,
    ResponseEnd,
    RunStatus,
    RunWarning,
    TextDelta,
    Thinking,
    ThinkingDelta,
    ToolStarted,
    ToolSummary,
    WorkerStatus,
)
from pcode.shell import ShellPreview, shown_result
from pcode.tool_display import (
    COMMAND_TOOLS,
    JOB_HANDLE_TOOLS,
    SPILL_READERS,
    WAIT_PHASES,
    assignment,
    classify_activity_tool,
    command_error,
    command_exit_code,
    delegation_detail,
    execution_mode,
    invocation,
    job_status,
    native_result_detail,
    native_result_projection,
    result_detail,
    spilled_call_id,
    stated_purpose,
    status_phrase,
    subject,
    target,
    tool_outcome,
    tools_status,
)
from pcode.turn import TurnContext
from pcode.user_messages import MESSAGE_USER, UserMessageStream
from pcode.worker_channel import WorkerUpdate

if TYPE_CHECKING:
    from pcode.live import AgentRuntime


def filtered_notice(messages: list) -> RunWarning | None:
    """Say so when the provider's content filter ended the run's last reply.

    A filtered reply with no text fails the run (`ContentFilterError`), but one
    with partial text becomes the output and the turn completes normally: on
    screen it is a reply that stops mid-word, which reads as a rendering bug.
    """
    # Not only the last reply: one that also called tools lets the run carry
    # on, but its text still stops mid-word on screen.
    response = next(
        (
            m
            for m in reversed(messages)
            if isinstance(m, ModelResponse) and m.finish_reason == "content_filter"
        ),
        None,
    )
    if response is None:
        return None
    return RunWarning(
        refusal_text("The provider's content filter cut this reply off.", response.provider_details)
    )


def refusal_text(opening: str, details: dict | None) -> str:
    """`opening`, the provider's stated reason and category, and what to do next."""
    details = details or {}
    text = opening
    # The provider's own words, which pcode prints: no terminal controls.
    # Strings only, capped: anything else could be a whole provider body.
    reason, category = (
        strip_controls(value).strip()[:500] if isinstance(value, str) else ""
        for value in (details.get("refusal"), details.get("refusal_category"))
    )
    if reason or category:
        text += "\n" + (f"{category}: " if category else "") + (reason or "no reason given")
    # The classifier judges the conversation, so the same prompt again usually
    # meets the same refusal.
    return (
        text + "\nRephrase rather than resend, branch from before this turn with /tree,"
        " or switch model."
    )


class EventTranslator:
    """Per-run state and one handler per upstream event kind.

    Besides translating, `on_run_result` records the finished run: it settles
    the turn's history and counts the turn on the runtime.
    """

    def __init__(
        self,
        runtime: "AgentRuntime",
        context: TurnContext,
        plan_items: list[dict],
        *,
        plan_preview: StreamingPlanPreview | None,
        edit_preview: StreamingEditPreview | None,
        provider_continuation: bool = False,
        extension_tools: frozenset[str] = frozenset(),
    ) -> None:
        self.runtime = runtime
        self.context = context
        self.run_id = context.run_id
        self.provider_continuation = provider_continuation
        self.extension_tools = extension_tools
        # The plan as last published; a settled tool republishes it on change.
        self.plan_items = plan_items
        self.plan_preview = plan_preview
        self.edit_preview = edit_preview
        self.emitted_text = False
        self.user_messages = UserMessageStream()
        # Running tools by call id: (name, args, monotonic start).
        self.tools: dict[str, tuple[str, dict, float]] = {}
        # Open thinking parts by response part index: monotonic start.
        self.thinking_started: dict[int, float] = {}
        # Native calls already emitted from `PartStartEvent`, by call id:
        # (name, args, raw_args, started_at). `PartEndEvent` updates them only
        # when new arguments arrived and skips calls already settled.
        self.native_calls: dict[str, tuple[str, dict, Any, str]] = {}
        self.settled_native: set[str] = set()
        # Every tool this run called, by call id, settled or not: a later
        # spill reader (`SPILL_READERS`) names the call whose output it reads.
        self.called: dict[str, str] = {}
        self.delegates: dict[str, ToolStarted] = {}
        self.child_tools: dict[str, ToolStarted] = {}
        self.delegation_ends: dict[str, DelegationFinishedEvent] = {}
        # Delegates whose call returned on steering, by call id, as in `tools`:
        # their rows stay running until the child's result is delivered.
        self.detached: dict[str, tuple[str, dict, float]] = {}
        # Detached delegates settled before their call's own result was
        # translated; that result must not settle them a second time.
        self.settled_detached: set[str] = set()
        self.shell_preview = ShellPreview()
        self.shell_ends: dict[str, CommandFinishedEvent] = {}

    def _classify_tool(
        self,
        name: str,
        args: dict | None,
        *,
        command: str = "",
        is_background_job: bool = False,
    ) -> tuple[str, str, str]:
        from pcode.mcp_notice import enabled_server_names

        servers = enabled_server_names()
        if not servers:
            mcp_state = getattr(self.runtime, "mcp", None)
            raw_servers = getattr(mcp_state, "enabled", None)
            if isinstance(raw_servers, dict):
                servers = list(raw_servers)
        return classify_activity_tool(
            name,
            args,
            command=command,
            enabled_mcp_servers=servers,
            extension_tools=self.extension_tools,
            is_background_job=is_background_job,
        )

    async def translate(self, event: Any) -> AsyncIterator[Event]:
        """Yield the pcode events for one upstream event, in display order."""
        if self.edit_preview is not None:
            for edit_update in self.edit_preview.update(event):
                yield edit_update
        if isinstance(event, FunctionToolResultEvent):
            # The only handler that awaits: it rereads the plan store.
            async for out in self.on_tool_result(event):
                yield out
        elif isinstance(event, BridgedToolFinished):
            async for out in self.on_tool_result(FunctionToolResultEvent(event.result)):
                yield out
        else:
            for out in self._dispatch(event):
                yield out
            for message in self.user_messages.update(event):
                yield message
        if self.plan_preview is not None:
            if (update := self.plan_preview.update(event, self.plan_items)) is not None:
                yield update

    def _dispatch(self, event: Any) -> Iterator[Event]:
        match event:
            case CacheBustEvent():
                return self.on_cache_bust(event)
            case ImagesRefusedEvent():
                return iter((RunWarning(event.text),))
            case ResponseEnded():
                return iter(
                    (
                        ResponseEnd(
                            event.finish_reason,
                            event.tool_calls,
                            event.state,
                            event.provider,
                            event.model,
                            event.requested,
                        ),
                    )
                )
            case FileChangeEvent():
                return self.on_file_change(event)
            case DelegationStartedEvent():
                return self.on_delegation_start(event)
            case DelegationFinishedEvent():
                return self.on_delegation_end(event)
            case DelegationDetached():
                return self.on_delegation_detached(event)
            case DelegationDelivered():
                return self.on_delegation_delivered(event)
            case DelegatesPending(count=0):
                return iter((self.activity(),))
            case DelegatesPending():
                agents = "a sub-agent" if event.count == 1 else f"{event.count} sub-agents"
                return iter((RunStatus(f"Waiting for {agents}…"),))
            case ChildOutput():
                return self.on_child_output(event)
            case ChildActivity():
                return self.on_child_activity(event)
            case WorkerUpdate():
                return iter((self.on_worker_update(event),))
            case CommandStartedEvent() | CommandOutputEvent() | CommandFinishedEvent():
                return self.on_shell(event)
            case PartStartEvent():
                return self.on_part_start(event)
            case PartDeltaEvent():
                return self.on_part_delta(event)
            case PartEndEvent():
                return self.on_part_end(event)
            case FunctionToolCallEvent():
                return self.on_tool_call(event)
            case BridgedToolStarted():
                return self.on_tool_call(FunctionToolCallEvent(event.call))
            case AgentRunResultEvent():
                return self.on_run_result(event)
            case _:
                return iter(())

    def activity(self) -> RunStatus:
        tools = self.tools
        if not tools:
            return RunStatus("Waiting for model…")
        if len(tools) == 1:
            name, args, _ = next(iter(tools.values()))
            phrase = status_phrase(name)
            # A job tool's own target is just the id; the command it runs says
            # more, shown as the `shell` call that started it did: trimmed,
            # purpose first. An unknown id leaves the id.
            job_id = args.get("job_id") if name in JOB_HANDLE_TOOLS else None
            job = self.runtime.jobs.get(job_id) if isinstance(job_id, str) else None
            if job is not None:
                name, args = "shell", {"command": job.command, "purpose": job.purpose}
            where = target(name, args, self.spill_source(name, args))
            return RunStatus(phrase + (f" · {where}" if where else "") + "…")
        phrases = {status_phrase(name) for name, _, _ in tools.values()}
        if len(phrases) == 1 and phrases <= WAIT_PHASES:
            # Several of one wait are still that wait, where silence is expected.
            return RunStatus(phrases.pop() + "…")
        return RunStatus(tools_status(len(tools)) + "…")

    def spill_source(self, name: str, args: dict) -> str:
        """The tool whose stored output a `SPILL_READERS` call reads, or "".

        This run's calls are not in the turn's history until it settles;
        earlier turns', including a resumed session's, are. Either answer is
        remembered, so a call's start, status, and result scan history once.
        """
        call_id = spilled_call_id(args) if name in SPILL_READERS else ""
        if not call_id:
            return ""
        if call_id not in self.called:
            self.called[call_id] = next(
                (
                    part.tool_name
                    for message in reversed(self.context.history)
                    if isinstance(message, ModelResponse)
                    for part in message.parts
                    if isinstance(part, ToolCallPart) and part.tool_call_id == call_id
                ),
                "",
            )
        return self.called[call_id]

    # Harness and pcode capability events

    def on_cache_bust(self, event: CacheBustEvent) -> Iterator[Event]:
        yield CacheBust(event.text)

    def on_file_change(self, event: FileChangeEvent) -> Iterator[Event]:
        yield event.change

    def on_delegation_start(self, event: DelegationStartedEvent) -> Iterator[Event]:
        if start := self.delegates.get(event.tool_call_id):
            start = replace(start, activity="Waiting for model")
            self.delegates[event.tool_call_id] = start
            yield start

    def _forget_delegate(self, call_id: str) -> None:
        """Drop `call_id` and any nested descendant delegates from `self.delegates`."""
        prefix = f"{call_id}:"
        for cid in [k for k in self.delegates if k == call_id or k.startswith(prefix)]:
            self.delegates.pop(cid, None)

    def on_delegation_end(self, event: DelegationFinishedEvent) -> Iterator[Event]:
        self.delegation_ends[event.tool_call_id] = event
        # Deliberately not added to session totals: a child's *tokens*
        # already reach `result.usage` even under its own budget, so
        # adding `event.usage` here counts them twice. Only its
        # request count stays isolated, which is the point of the
        # budget. Tokens from an interrupted turn are a separate gap.
        # Timeouts/budget stops can leave a child's tool without a
        # result. Settle it before the parent resumes its tool loop.
        prefix = f"{event.tool_call_id}:"
        for call_id, child in list(self.child_tools.items()):
            if child.parent_call_id == event.tool_call_id or call_id.startswith(prefix):
                yield ToolSummary(
                    child.name,
                    child.detail + " → Interrupted",
                    failed=True,
                    call_id=call_id,
                    run_id=self.run_id,
                    outcome="interrupted",
                    parent_call_id=child.parent_call_id,
                    command=child.command,
                    purpose=child.purpose,
                    tool_kind=child.tool_kind,
                    mcp_server=child.mcp_server,
                    mcp_tool=child.mcp_tool,
                )
                del self.child_tools[call_id]

    def on_delegation_detached(self, event: DelegationDetached) -> Iterator[Event]:
        if (entry := self.tools.get(event.tool_call_id)) is not None:
            self.detached[event.tool_call_id] = entry
        return iter(())

    def on_delegation_delivered(self, event: DelegationDelivered) -> Iterator[Event]:
        entry = self.detached.pop(event.tool_call_id, None)
        if entry is None:
            return
        name, args, started = entry
        if event.tool_call_id in self.tools:
            self.settled_detached.add(event.tool_call_id)
        self._forget_delegate(event.tool_call_id)
        end = self.delegation_ends.pop(event.tool_call_id, None)
        outcome = end.outcome if end is not None else "unknown"
        detail, failed = delegation_detail(args, outcome)
        yield ToolSummary(
            name,
            detail,
            failed=failed,
            call_id=event.tool_call_id,
            result=capture(event.content),
            run_id=self.run_id,
            outcome=outcome,
            elapsed_seconds=max(0, monotonic() - started),
            command=invocation(name, args),
            purpose=stated_purpose(args),
            # A delayed completion, like a job's exit: it lands whenever the
            # child finishes, often mid-word in the parent's reply.
            execution="background",
        )

    def on_child_output(self, event: ChildOutput) -> Iterator[Event]:
        target_id = event.delegate_call_id or event.tool_call_id
        if target_id in self.delegates:
            yield ChildText(
                target_id,
                event.text,
                thinking=event.thinking,
                start=event.start,
            )

    def on_child_activity(self, event: ChildActivity) -> Iterator[Event]:
        target_id = event.delegate_call_id or event.tool_call_id
        if start := self.delegates.get(target_id):
            if event.activity != start.activity:
                start = replace(start, activity=event.activity)
                self.delegates[target_id] = start
                yield start
            if event.plan is not None:
                yield ChildPlan(target_id, event.plan)
            if event.child is not None:
                if isinstance(event.child, ToolStarted):
                    if event.child.name == "delegate_task":
                        self.delegates[event.child.call_id] = event.child
                    else:
                        self.child_tools[event.child.call_id] = event.child
                else:
                    if event.child.name == "delegate_task":
                        self.delegates.pop(event.child.call_id, None)
                    else:
                        self.child_tools.pop(event.child.call_id, None)
                yield event.child

    def on_worker_update(self, event: WorkerUpdate) -> WorkerStatus:
        return WorkerStatus(
            call_id=event.call_id,
            worker_id=event.worker_id,
            question=event.question,
            fallback=event.fallback,
            answered=event.answered,
            tokens=event.tokens,
            review=event.review,
            status=event.status,
            workspace=event.workspace,
            model=event.model,
            reason=event.reason,
        )

    def on_shell(
        self, event: CommandStartedEvent | CommandOutputEvent | CommandFinishedEvent
    ) -> Iterator[Event]:
        if isinstance(event, CommandFinishedEvent):
            self.shell_ends[event.tool_call_id] = event
        if (output := self.shell_preview.update(event)) is not None:
            yield output

    # Model response parts

    def on_part_start(self, event: PartStartEvent) -> Iterator[Event]:
        if isinstance(event.part, TextPart):
            yield TextDelta(event.part.content)
        elif isinstance(event.part, ThinkingPart):
            self.thinking_started[event.index] = monotonic()
            if event.part.content:
                yield ThinkingDelta(event.part.content)
            # Announce even an empty part, but don't split subsequent deltas with repeats.
            yield RunStatus("Thinking…")
        elif isinstance(event.part, NativeToolCallPart):
            if event.part.tool_call_id:
                self.settled_native.discard(event.part.tool_call_id)
            if self._native_call_ready(event.part):
                yield from self.on_native_tool_call(event.part)
        elif isinstance(event.part, NativeToolReturnPart):
            yield from self.on_native_tool_return(event.part)

    @staticmethod
    def _native_call_ready(part: NativeToolCallPart) -> bool:
        """Whether a `PartStartEvent`'s native tool call already has usable arguments.

        Streaming API native tools (such as Anthropic's web search) open with
        `args=None` or partial JSON and complete at `PartEndEvent`; emitting
        early would show `query unavailable`. Non-delta native tools (such as
        Antigravity ACP) arrive as a dict on start and do not get `PartEndEvent`
        until the next part (often the return), so waiting hid running tools.
        """
        if isinstance(part.args, dict):
            return True
        if isinstance(part.args, str) and part.args.strip():
            try:
                part.args_as_dict(raise_if_invalid=True)
            except ValueError, TypeError, AssertionError:
                return False
            return True
        return False

    def on_native_tool_return(self, part: NativeToolReturnPart) -> Iterator[Event]:
        if part.provider_name in OWN_LOOP_PROVIDERS and part.tool_name == "mcp_pcode_delegate_task":
            # `ToolBridge` emits `BridgedToolStarted`/`BridgedToolFinished` for the
            # real `delegate_task` call so it joins the live panel and `/agents`.
            return
        # Provider-executed tools (native web search/fetch) return
        # inside the response stream; there is no function event.
        if part.tool_call_id:
            self.settled_native.add(part.tool_call_id)
            self.native_calls.pop(part.tool_call_id, None)
        name, args, started = self.tools.pop(part.tool_call_id, (part.tool_name, {}, monotonic()))
        provider = part.provider_name or ""
        detail, failed = native_result_detail(name, args, part.content, part.outcome, provider)
        projected = native_result_projection(part.content, provider)
        command = invocation(name, args)
        tool_kind, mcp_server, mcp_tool = self._classify_tool(name, args, command=command)
        yield ToolSummary(
            name,
            detail,
            failed=failed,
            call_id=part.tool_call_id,
            result=capture(projected),
            run_id=self.run_id,
            outcome=part.outcome if not failed else "error",
            elapsed_seconds=max(0, monotonic() - started),
            command=command,
            purpose=stated_purpose(args),
            error=command_error(projected) if failed and name in COMMAND_TOOLS else "",
            tool_kind=tool_kind,
            mcp_server=mcp_server,
            mcp_tool=mcp_tool,
        )
        yield self.activity()

    def on_part_delta(self, event: PartDeltaEvent) -> Iterator[Event]:
        if isinstance(event.delta, TextPartDelta):
            yield TextDelta(event.delta.content_delta)
        elif isinstance(event.delta, ThinkingPartDelta) and event.delta.content_delta:
            yield ThinkingDelta(event.delta.content_delta)

    def on_part_end(self, event: PartEndEvent) -> Iterator[Event]:
        if isinstance(event.part, TextPart) and event.part.content:
            self.emitted_text = True
            phase = (event.part.provider_details or {}).get("phase")
            yield Message(event.part.content, phase if isinstance(phase, str) else "")
        elif isinstance(event.part, ThinkingPart):
            started = self.thinking_started.pop(event.index, None)
            if event.part.content:
                elapsed = None if started is None else max(0.0, monotonic() - started)
                yield Thinking(event.part.content, elapsed_seconds=elapsed)
        elif isinstance(event.part, NativeToolCallPart):
            yield from self.on_native_tool_call(event.part, from_end=True)

    def on_native_tool_call(
        self, part: NativeToolCallPart, *, from_end: bool = False
    ) -> Iterator[Event]:
        if part.provider_name in OWN_LOOP_PROVIDERS and part.tool_name == "mcp_pcode_delegate_task":
            return
        call_id = part.tool_call_id
        if from_end and call_id and call_id in self.settled_native:
            return
        try:
            args = part.args_as_dict(raise_if_invalid=True)
        except ValueError, TypeError, AssertionError:
            args = {}
        raw = args if args else part.args
        previous = self.native_calls.get(call_id) if call_id else None
        if previous is not None and previous[:3] == (part.tool_name, args, raw):
            return
        existing = self.tools.get(call_id) if call_id else None
        started = existing[2] if existing is not None else monotonic()
        started_at = previous[3] if previous is not None else datetime.now(timezone.utc).isoformat()
        if call_id:
            self.tools[call_id] = (part.tool_name, args, started)
            self.native_calls[call_id] = (part.tool_name, args, raw, started_at)
        agent, task = assignment(part.tool_name, args)
        command = invocation(part.tool_name, args)
        execution = execution_mode(part.tool_name, args)
        tool_kind, mcp_server, mcp_tool = self._classify_tool(
            part.tool_name,
            args,
            command=command,
            is_background_job=execution == "background",
        )
        yield ToolStarted(
            part.tool_name,
            target(part.tool_name, args),
            call_id,
            arguments=capture(raw),
            run_id=self.run_id,
            started_at=started_at,
            command=command,
            purpose=stated_purpose(args),
            execution=execution,
            agent=agent,
            task=task,
            tool_kind=tool_kind,
            mcp_server=mcp_server,
            mcp_tool=mcp_tool,
        )
        yield self.activity()

    # Function tools and the run's end

    def on_tool_call(self, event: FunctionToolCallEvent) -> Iterator[Event]:
        if event.part.tool_name == MESSAGE_USER:
            return  # `user_messages` shows it as text.
        try:
            args = event.part.args_as_dict()
        except ValueError, TypeError:
            args = {}
        self.tools[event.part.tool_call_id] = (event.part.tool_name, args, monotonic())
        self.called[event.part.tool_call_id] = event.part.tool_name
        agent, task = assignment(event.part.tool_name, args)
        command, purpose = subject(event.part.tool_name, args, self.runtime.jobs)
        execution = execution_mode(event.part.tool_name, args)
        tool_kind, mcp_server, mcp_tool = self._classify_tool(
            event.part.tool_name,
            args,
            command=command,
            is_background_job=execution == "background",
        )
        start = ToolStarted(
            event.part.tool_name,
            target(event.part.tool_name, args, self.spill_source(event.part.tool_name, args)),
            event.part.tool_call_id,
            arguments=capture(args if args else event.part.args),
            run_id=self.run_id,
            started_at=datetime.now(timezone.utc).isoformat(),
            process_id=capture(args.get("command_id", "")),
            command=command,
            purpose=purpose,
            execution=execution,
            agent=agent,
            task=task,
            tool_kind=tool_kind,
            mcp_server=mcp_server,
            mcp_tool=mcp_tool,
        )
        if event.part.tool_name == "delegate_task":
            self.delegates[event.part.tool_call_id] = start
        yield start
        yield self.activity()

    async def on_tool_result(self, event: FunctionToolResultEvent) -> AsyncIterator[Event]:
        if event.part.tool_name == MESSAGE_USER:
            return
        name, args, started = self.tools.pop(
            event.tool_call_id,
            (event.part.tool_name or "tool", {}, monotonic()),
        )
        outcome = tool_outcome(event.part)
        detail, failed = result_detail(
            name, args, event.part.content, outcome, self.spill_source(name, args)
        )
        if event.tool_call_id in self.detached or event.tool_call_id in self.settled_detached:
            # `on_delegation_delivered` settles it, once its child reports.
            self.settled_detached.discard(event.tool_call_id)
            yield self.activity()
            return
        shell_end = self.shell_ends.pop(event.tool_call_id, None)
        if name == "shell" and shell_end is not None and outcome == "success":
            # The result's own job marker is authoritative: it is
            # written after the wait ends, while the event is a
            # snapshot the command can finish just after.
            status, failed = job_status(event.part.content)
            detail = target(name, args) + (f" → {status}" if status else "")
        self._forget_delegate(event.tool_call_id)
        end = self.delegation_ends.pop(event.tool_call_id, None)
        if end is not None:
            outcome = end.outcome
            detail, failed = delegation_detail(args, outcome)
        elif name == "delegate_task" and outcome == "success":
            # Harness returns max_calls refusals as normal strings,
            # with no lifecycle events because no child was launched.
            outcome = "not_started"
            detail = target(name, args) + " → Not started"
            failed = True
        exit_code = command_exit_code(name, event.part.content) if outcome == "success" else None
        # Read the store after every settled tool: covers granular,
        # batched, and future plan mutations without parsing results.
        items = [item.model_dump(mode="json") for item in await self.context.plan_store.get_items()]
        if items != self.plan_items:
            self.plan_items = items
            yield PlanUpdated(items)
        summary_command = invocation(name, args)
        tool_kind, mcp_server, mcp_tool = self._classify_tool(name, args, command=summary_command)
        yield ToolSummary(
            name,
            detail,
            failed=failed,
            call_id=event.tool_call_id,
            result=capture(
                shown_result(event.part.content)
                if name in COMMAND_TOOLS or name in ("wait_for_job", "job_output")
                else displayed_result(event.part)
            ),
            run_id=self.run_id,
            outcome=outcome,
            process_id=(
                str(shell_end.pid)
                if shell_end is not None
                else match[1]
                if name == "start_command"
                and isinstance(event.part.content, str)
                and (match := re.search(r"^ID: (\w+)$", event.part.content, re.MULTILINE))
                else capture(args.get("command_id", ""))
            ),
            elapsed_seconds=max(0, monotonic() - started),
            command=summary_command,
            purpose=stated_purpose(args),
            error=(
                command_error(event.part.content)
                if (failed or exit_code) and name in COMMAND_TOOLS
                else ""
            ),
            exit_code=exit_code,
            picture=await asyncio.to_thread(tool_pictures.keep, event),
            tool_kind=tool_kind,
            mcp_server=mcp_server,
            mcp_tool=mcp_tool,
        )
        yield self.activity()

    def on_run_result(self, event: AgentRunResultEvent) -> Iterator[Event]:
        result = event.result
        if result.output and not self.emitted_text:
            yield Message(str(result.output))
        if (notice := filtered_notice(result.new_messages())) is not None:
            yield notice
        # Full successful history. The outer persistence wrapper also
        # recovers settled tool-boundary snapshots after failures.
        self.context.history = result.all_messages()
        if not self.provider_continuation:
            self.context.pending_shell = []
            self.runtime.turns += 1
