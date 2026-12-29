"""Worktree-aware delegation over the pinned Harness run/event/budget machinery.

Only the built-in worker is reconstructible in another workspace. Specialized
extension agents keep their own capabilities and shared-workspace semantics.
"""

from __future__ import annotations

import asyncio
import logging
import os
import signal
from collections import Counter
from collections.abc import Callable, Sequence
from contextlib import asynccontextmanager
from contextvars import ContextVar
from copy import copy
from dataclasses import asdict, dataclass, field, replace
from pathlib import Path
from typing import Any, Literal
from uuid import uuid4

import anyio
from pydantic_ai import ModelRetry, RunContext
from pydantic_ai.messages import UserPromptPart
from pydantic_ai.workspaces import AuthorityWorkspace, LocalWorkspaceBackend, Workspace
from pydantic_ai_harness.sub_agents import SubAgents, SubAgentToolset

# Private: `_crash_outcome` must return the record Harness's `_settle` reads,
# and `at_max_depth` enforces Harness's shared delegation-depth counter.
from pydantic_ai_harness.sub_agents._toolset import _Ended, at_max_depth

from pcode.delegation import ResumableAgent
from pcode.diagnostics import provider_context
from pcode.error_report import error_message
from pcode.preferences import SETTINGS, load_preferences
from pcode.steering import run_request
from pcode.task_worktrees import TaskWorktrees
from pcode.worker_channel import (
    NOTIFY_SECONDS,
    PARENT_INSTRUCTIONS,
    QUEUED,
    SETTING_UP,
    WorkerHub,
    _number,
    bind_worker,
    continued_model,
    current_worker,
    interrupted_note,
    labelled,
    notify,
    render_brief,
    report_text,
    resume_hint,
    session_spec,
    unbind_worker,
)
from pcode.worktree import WorktreeError, describe, setup_scripts

logger = logging.getLogger(__name__)
_outcome: ContextVar[str | None] = ContextVar("isolated_delegation_outcome", default=None)
# Per-session runtime capabilities (`StepPersistence`, `TokenAccounting`) attached
# to the top-level `WorkspaceSubAgents` and inherited by nested workers (shared
# and isolated) so L2/L3 runs persist steps and count tokens in the session too.
_inherited_shared: ContextVar[tuple[Any, ...]] = ContextVar(
    "delegation_inherited_shared", default=()
)
_inherited_error_recorder: ContextVar[Callable[..., Any] | None] = ContextVar(
    "delegation_inherited_error_recorder", default=None
)
_worker_model: ContextVar[Any] = ContextVar("delegation_worker_model", default=None)


def _model_label(model: Any) -> str:
    if isinstance(model, str):
        return model
    from pydantic_ai.models import Model

    seen: set[int] = set()
    for _ in range(16):
        if model is None or id(model) in seen:
            break
        seen.add(id(model))
        wrapped = getattr(model, "wrapped", None)
        if isinstance(wrapped, Model) and wrapped is not model:
            model = wrapped
            continue
        active = getattr(model, "active_model", None)
        if isinstance(active, Model) and active is not model:
            candidates = getattr(model, "candidates", None)
            idx = getattr(model, "active_index", None)
            if (
                isinstance(candidates, (list, tuple))
                and isinstance(idx, int)
                and 0 <= idx < len(candidates)
            ):
                spec = getattr(candidates[idx], "spec", "")
                if isinstance(spec, str) and spec:
                    return spec
            model = active
            continue
        break
    # Tagged when it runs on a named account, which the model's own id leaves out.
    if isinstance(tagged := getattr(model, "_pcode_model_spec", None), str) and tagged:
        return tagged
    label = getattr(model, "model_id", "") or getattr(model, "model_name", "") or ""
    return label if isinstance(label, str) else ""


def _resolved_model_label(name: str, option: Any) -> str:
    """Keep explicit provider:model specs intact; resolve bare names, chains, and `@*`."""
    if option is None:
        return name
    from pcode.fallback_chains import is_chain_spec
    from pcode.models import has_provider

    if not has_provider(name) or is_chain_spec(name) or "@*:" in name:
        candidate = _model_label(option.model)
        if candidate and has_provider(candidate):
            return candidate
    return name


# Setup hooks run with no model watching and their output discarded, so a hang
# is invisible until the user gives up. Room for a cold dependency install.
SETUP_TIMEOUT_SECONDS = 900

# Top-level run (1) plus up to three nested sub-agent layers (2, 3, 4).
# Lets a parent spin up a work sub-agent (2) that spins up a review sub-agent (3)
# and even one further helper (4, leaf) without unbounded recursion.
MAX_DELEGATION_DEPTH = 4


# Set for the session by a mode that wants every worker isolated (`/manager`)
# without rewriting the user's preferences. `worktree` must still be on.
force_isolation = False


def isolation_enabled() -> bool:
    """Require explicit worker opt-in as well as the active worktree preference.

    Never under a remote profile: a task worktree runs the project's
    `worktree-setup` outside the sandbox, from a branch the model can commit to.
    Nor in a read-only session, whose workers have nothing to put in one.
    """
    from pcode import remote_profile, sandbox

    if remote_profile.active() is not None or sandbox.READ_ONLY:
        return False
    preferences = load_preferences()
    if force_isolation and preferences.get("worktree", SETTINGS["worktree"].default) == "on":
        return True
    return all(
        preferences.get(key, SETTINGS[key].default) == "on"
        for key in ("worktree", "worker_isolation")
    )


async def _joined(task):
    """Do not abandon a mutation/cleanup thread when the caller is cancelled."""
    cancelled = False
    while not task.done():
        try:
            await asyncio.shield(task)
        except asyncio.CancelledError:
            cancelled = True
    try:
        result = task.result()
    except Exception:
        if cancelled:
            raise asyncio.CancelledError from None
        raise
    if cancelled:
        raise asyncio.CancelledError
    return result


async def _finish(store, task_id, status, summary):
    return await _joined(
        asyncio.create_task(asyncio.to_thread(store.finish, task_id, status, summary, wait=True))
    )


async def _stop_setup(process):
    # Setup owns a whole process group, including grandchildren holding pipes.
    # Always kill the group after the grace period, even if its leader exited.
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        await asyncio.wait_for(process.wait(), timeout=1)
    except asyncio.TimeoutError:
        pass
    finally:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        await process.wait()


async def _setup(tree):
    """Use the trusted setup policy, but own cancellable subprocesses per task."""
    env = {
        **os.environ,
        "PCODE_MAIN": str(tree.main),
        "PCODE_WORKTREE": str(tree.path),
        "PCODE_BRANCH": tree.branch,
    }
    for script in setup_scripts(tree):
        command = [str(script)] if os.access(script, os.X_OK) else ["sh", str(script)]
        launch = asyncio.create_task(
            asyncio.create_subprocess_exec(
                *command,
                cwd=tree.path,
                env=env,
                start_new_session=True,
                stdout=asyncio.subprocess.DEVNULL,
                stderr=asyncio.subprocess.DEVNULL,
            )
        )
        process = None
        try:
            # If cancelled during spawn, join it to obtain and reap its process.
            process = await asyncio.shield(launch)
            code = await process.wait()
            if code:
                raise WorktreeError(f"{script} exited {code}")
        except asyncio.CancelledError:
            if process is None:
                try:
                    await _joined(launch)
                except asyncio.CancelledError:
                    pass
                process = launch.result()
            await _joined(asyncio.create_task(_stop_setup(process)))
            raise


@asynccontextmanager
async def _worker_slot(slots: asyncio.Semaphore, parent: Path | None):
    # Join the semaphore queue before yielding to Git, or a later shared worker
    # can jump the queue and edit the parent before we capture its clean HEAD.
    snapshot = None
    if parent is not None and slots.locked():
        snapshot = asyncio.create_task(
            asyncio.to_thread(lambda: TaskWorktrees(parent).queued_base())
        )
    try:
        async with slots:
            try:
                base = await snapshot if snapshot is not None else None
            except WorktreeError as error:
                raise ModelRetry(str(error)) from error
            yield base
    finally:
        if snapshot is not None:
            # Observe errors even if stopped before acquiring a slot.
            await asyncio.gather(snapshot, return_exceptions=True)


def _worker_slots() -> asyncio.Semaphore | None:
    limit = int(
        load_preferences().get("worker_concurrency", SETTINGS["worker_concurrency"].default)
    )
    return asyncio.Semaphore(limit) if limit else None


@dataclass(kw_only=True)
class WorkspaceSubAgents(SubAgents):
    workspace: Path
    worker_factory: Any
    max_depth: int = MAX_DELEGATION_DEPTH
    # True on sub-agents that can themselves delegate: each run gets its own
    # WorkerHub (dotted ids like `w1.1`) and its own slot semaphore so nested
    # workers never collide with siblings or deadlock on the parent's slots.
    nested: bool = False
    worker_slots: asyncio.Semaphore | None = field(
        default_factory=_worker_slots, repr=False, compare=False
    )
    # The parent's workers; found by `worker_channel.hub_for(ctx)`.
    hub: WorkerHub = field(default_factory=WorkerHub, repr=False, compare=False)
    # Records contained worker crashes into `<session>/errors.log`.
    record_error: Callable[..., Any] | None = field(default=None, repr=False, compare=False)
    # Snapshot of `offered_models()` when `/subagents` is unconfigured, frozen
    # once per capability instance so the `delegate_task` schema stays
    # cache-stable across turns and after on-demand `_add_model` calls.
    suggested_models: Sequence[str] | None = field(default=None, repr=False, compare=False)

    def __post_init__(self) -> None:
        super().__post_init__()
        if self.suggested_models is None:
            if self._menu:
                self.suggested_models = ()
            else:
                from pcode.models import offered_models

                self.suggested_models = tuple(offered_models())
        else:
            self.suggested_models = tuple(self.suggested_models)

    async def for_run(self, ctx):
        if at_max_depth(self.max_depth):
            run = copy(self)
            run._delegation_off = True
            return run
        if not self.nested:
            return await super().for_run(ctx)
        parent = current_worker()
        prefix = f"{parent.id}." if parent is not None and parent.id else "w"
        run = copy(self)
        run.hub = WorkerHub(prefix=prefix)
        run.worker_slots = _worker_slots()
        if run.record_error is None:
            run.record_error = _inherited_error_recorder.get()
        if extra := _inherited_shared.get():
            extra_types = tuple(type(cap) for cap in extra)
            run.shared_capabilities = [
                *[c for c in run.shared_capabilities if not isinstance(c, extra_types)],
                *extra,
            ]
        run._per_run = True
        # Its own `max_calls` counts: `copy` would share the template's.
        run._calls = Counter()
        run._run_toolset = run._make_toolset()
        return run

    async def wrap_run(self, ctx, *, handler):
        try:
            return await super().wrap_run(ctx, handler=handler)
        finally:
            if self.nested:
                self.hub.retire_all()

    async def before_model_request(self, ctx, request_context):
        # A worker's question rides the parent's next request, like steering.
        request_context = await super().before_model_request(ctx, request_context)
        if self._delegation_off:
            return request_context
        for message in self.hub.take_questions():
            run_request(ctx, request_context).parts.append(UserPromptPart(message))
        return request_context

    def get_toolset(self):
        # Do not cache `self._toolset` on the top-level instance: `AgentRuntime`
        # updates `self.shared_capabilities` per turn/session (`/new`, `/resume`)
        # to attach the active `StepPersistence` and `TokenAccounting`.
        if self._delegation_off:
            return None
        # `_counted` wraps it so `max_calls` is charged per run, as upstream does.
        if self._per_run:
            return lambda _ctx: self._counted(self._run_toolset)
        return self._counted(self._make_toolset())

    def _make_toolset(self):
        if not self._has_delegates():
            return None
        return WorkspaceSubAgentToolset(
            workspace=self.workspace,
            worker_factory=self.worker_factory,
            worker_slots=self.worker_slots,
            hub=self.hub,
            record_error=self.record_error,
            allow_isolation=not self.nested and self.worker_factory is not None,
            agents=self._by_name,
            forward_usage=self.forward_usage,
            inherit_tools=self.inherit_tools,
            shared_capabilities=self.shared_capabilities,
            event_stream_handler=self.event_stream_handler,
            tool_name=self.tool_name,
            tool_retries=self.max_retries,
            contain_errors=self.contain_errors,
            _charged_by_capability=True,
            models=self._menu,
            suggested_models=self.suggested_models or (),
            max_depth=self.max_depth,
        )

    def _render_instructions(self):
        if self._delegation_off:
            return None
        base = super()._render_instructions()
        if base is None:
            return None
        if self.nested:
            extra = (
                "\nNested sub-agents run in shared mode in this workspace; coordinate writes. "
                "Specialized delegates retain their own tools and use shared mode."
            )
        else:
            extra = (
                "\nWorker workspace_mode defaults to auto: shared unless both worktree=on and "
                "worker_isolation=on in the active workspace's config. worker_isolation defaults "
                "to off; worktree alone never isolates workers. Isolation requires a clean tracked "
                "parent checkout; commit a checkpoint first, never stash or silently switch modes. "
                "Use shared explicitly for work that needs the live parent files; "
                "coordinate writes. "
                "Specialized delegates retain their own tools and use shared mode. "
                "Isolated results are branches, not changes to your checkout. Review them, then "
                "task_worktree(action='integrate') into this parent branch and verify the combined "
                "changes. task_worktree(action='list') recovers task IDs after a restart. "
                "Never push worker branches or merge them directly into mainline. "
                "Ask the user before a confirmed discard destroys unintegrated work."
            )
        return (
            base
            + extra
            + PARENT_INSTRUCTIONS
            + (
                # Harness's listing above reads as the only keys allowed.
                "\nBesides the keys listed, `model` takes any other provider:model name, "
                "or a bare model name for the session's provider."
                if self._menu
                else ""
            )
        )


class WorkspaceSubAgentToolset(SubAgentToolset):
    def __init__(
        self,
        *,
        workspace: Path,
        worker_factory,
        worker_slots,
        hub=None,
        record_error: Callable[..., Any] | None = None,
        allow_isolation: bool = True,
        suggested_models: Sequence[str] = (),
        **kwargs,
    ):
        self.workspace = workspace
        self.worker_factory = worker_factory
        self.worker_slots = worker_slots
        self.hub = hub if hub is not None else WorkerHub()
        self.record_error = record_error
        self.allow_isolation = allow_isolation
        self.suggested_models = tuple(suggested_models)
        super().__init__(**kwargs)
        if allow_isolation:
            self.add_function(self.task_worktree)
        # One tool, not four: the rarely used worker controls cost one schema.
        self.add_function(self.manage_worker)

    def _prepare_delegate(self, ctx, tool_def):
        """Offer `model` as any `provider:model` name, not only a /subagents key.

        The description is frozen at capability creation (using `suggested_models`
        when `/subagents` is unconfigured), so the schema stays cache-stable
        however many names get resolved on demand.
        """
        tool_def = super()._prepare_delegate(ctx, tool_def)
        if tool_def is None:
            return None
        suggested = ", ".join(self.suggested_models)
        schema = {**tool_def.parameters_json_schema}
        schema["properties"] = {
            **schema.get("properties", {}),
            "model": {
                "type": "string",
                "description": (
                    "Any /model name as provider:model"
                    + (f", such as: {suggested}." if suggested else ".")
                    + " Pass it only when the user asks for a specific model, or when the "
                    "default one is not allowed; which one workers use otherwise is the "
                    "user's setting."
                    + " A bare model name (no provider:) resolves against the session's "
                    "provider first. With continue_worker, omitting it keeps the "
                    "worker's model."
                ),
            },
        }
        return replace(tool_def, parameters_json_schema=schema)

    async def _add_model(self, ctx, agent_name: str, key: str | None) -> str | None:
        """Put a name off the /subagents menu on it, resolved the way /btw resolves one.

        Returns the key to delegate with: a bare name qualified with the
        provider of the session's model (`ctx.model`) when that provider has
        it, so it matches a /subagents key of the same name and a later
        /model switch never reuses another provider's entry. Harness's own key
        check then runs unchanged. A delegate restricted to some keys is left
        for that check to refuse, without resolving anything.
        """
        sub_agent = self._agents.get(agent_name)
        # A name as configured (on /subagents, or a restricted delegate's own
        # list) wins over qualifying it, which could turn it into another key.
        if key is None or key in self._models or key in (getattr(sub_agent, "models", None) or ()):
            return key
        from pcode.models import qualify_model

        session = getattr(ctx, "model", None)
        # Reads the catalog and preferences from disk.
        key = await asyncio.to_thread(qualify_model, key, session)
        if key in self._models or sub_agent is None or sub_agent.models:
            return key
        from pydantic_ai_harness.sub_agents import ModelOption

        from pcode.agent import worker_model

        try:
            # Reads logins and preferences from disk.
            chosen = await asyncio.to_thread(worker_model, key, session)
        except ValueError as error:
            raise ModelRetry(str(error)) from error
        except Exception as error:
            # A broken login file is the model's to work around, not a failed turn.
            raise ModelRetry(f"Cannot use {key}: {type(error).__name__}: {error}") from error
        # Kept for later delegations in this session; the schema never lists it.
        self._models[key] = ModelOption(chosen.model, settings=chosen.settings)
        return key

    async def delegate_task(
        self,
        ctx: RunContext,
        agent_name: str,
        task: str,
        workspace_mode: Literal["auto", "isolated", "shared"] = "auto",
        model: str | None = None,
        purpose: str = "",
        context: str = "",
        boundaries: str = "",
        done_when: str = "",
        include_reports: list[str] | None = None,
        plan_step: str = "",
        run_in_background: bool = False,
        continue_worker: str = "",
    ) -> Any:
        """Delegate a self-contained task; the child does not see this conversation.

        auto shares the parent's live files unless both worktree=on and
        worker_isolation=on in the active config. isolated requires both settings
        and clean tracked files, creates a branch at the parent's HEAD, and returns
        a persistent task record. shared is not read-only. Specialized agents only
        support shared mode. Review isolated results before integrating them.

        Args:
            purpose: What the sub-agent is doing, at most 8 words, present tense
                (e.g. "fixing the /btw cache prefix"). It labels the delegation
                in the user's task list; the sub-agent never sees it.
            context: Relevant files and earlier decisions.
            boundaries: What not to touch.
            done_when: How the worker knows it is finished.
            include_reports: Worker ids whose reports to add to the brief.
            plan_step: Your plan step id this worker carries out.
            run_in_background: Return at once so independent workers run in parallel.
            continue_worker: Resume this finished shared-mode worker; `task` is the follow-up.
                It stays on its model unless `model` names another.
        """
        # `purpose` is display-only: the event layer reads it from the call's arguments.
        # `run_in_background` is acted on by `BackgroundDelegation`, around this call.
        arguments = {
            "agent_name": agent_name,
            "task": task,
            "purpose": purpose,
            "plan_step": plan_step,
            "model": model,
            "continue_worker": continue_worker,
            "include_reports": include_reports,
            "workspace_mode": workspace_mode,
        }
        # Validates everything that can refuse the call before changing any state.
        call_id = ctx.tool_call_id or uuid4().hex
        handle = self.hub.claim(call_id, arguments)
        if handle.resume_from is not None:
            try:
                model = await self._continue_on(ctx, agent_name, handle, model)
            except BaseException:
                # Not started: an unusable model must not cost the worker its state.
                self.hub.release(handle, call_id)
                raise
        reports = [self.hub.require(worker_id) for worker_id in include_reports or ()]
        brief = interrupted_note(handle) + render_brief(
            task, context=context, boundaries=boundaries, done_when=done_when, reports=reports
        )
        token = bind_worker(handle)
        outcome = _outcome.set(None)
        # Dynamically built isolated workers also need the session's persistence,
        # accounting and policy when they delegate again.
        from pydantic_ai_harness.step_persistence import StepPersistence

        from pcode.teams import NestedPolicyGuard
        from pcode.token_accounting import TokenAccounting

        runtime_shared = tuple(
            cap
            for cap in self._shared_capabilities
            if isinstance(cap, (StepPersistence, TokenAccounting, NestedPolicyGuard))
        )
        shared_token = _inherited_shared.set(runtime_shared) if runtime_shared else None
        error_token = (
            _inherited_error_recorder.set(self.record_error)
            if self.record_error is not None
            else None
        )
        handle.status = "running"
        handle.started = True
        handle.previous = None
        slots = self.worker_slots
        queued = slots is not None and slots.locked()
        handle.mark_started(QUEUED if queued else "Starting")
        if queued:
            handle.admitted.set()  # The wait can be long, so the parent gets its receipt now.
        unread = 0
        try:
            await notify(handle, ctx, status="running", model=handle.model or None)
            isolated = handle.resume_from is None and self._isolated(agent_name, workspace_mode)
            handle.workspace_mode = "isolated" if isolated else "shared"
            if slots is not None:
                parent = self.workspace if isolated and isolation_enabled() else None
                async with _worker_slot(slots, parent) as queued_base:
                    handle.mark_started()  # Elapsed counts from when it got a slot.
                    result = await self._delegate(
                        ctx, agent_name, brief, isolated, model, queued_base
                    )
            else:
                result = await self._delegate(ctx, agent_name, brief, isolated, model)
        except ModelRetry as error:
            # A contained crash, timeout or refusal: Harness's retry never reaches
            # `labelled`, so name the worker and say whether it can be resumed.
            handle.status = "stopped" if handle.stop_requested else "failed"
            handle.report = str(error)
            if hint := resume_hint(handle):
                raise ModelRetry(f"{error}{hint}") from error
            raise
        except BaseException as error:
            cancelled = isinstance(error, asyncio.CancelledError)
            handle.status = "stopped" if (handle.stop_requested or cancelled) else "failed"
            handle.report = (
                "Stopped before it reported."
                if handle.stop_requested
                else "Interrupted before it reported."
                if cancelled
                else f"Failed before it reported ({type(error).__name__})."
            )
            raise
        else:
            failed = _outcome.get() not in (None, "ok") or (
                isinstance(result, dict) and result.get("status") == "failed"
            )
            handle.status = "failed" if failed else "done"
            handle.report = report_text(result)
            if failed and isinstance(result, str):
                result += resume_hint(handle)
        finally:
            if error_token is not None:
                _inherited_error_recorder.reset(error_token)
            if shared_token is not None:
                _inherited_shared.reset(shared_token)
            _outcome.reset(outcome)
            unbind_worker(token)
            handle.resume_from = None
            handle.question = None
            unread = len(handle.inbox)
            handle.inbox.clear()
            if handle.status != "running":
                if handle.status != "done" and handle.worker_model is not None:
                    # Its `agy` session ends here and ran tools pcode never saw,
                    # so a resume would start blind: refuse it (`resume_hint`).
                    handle.drop_history()
                if (
                    handle.status != "done" or handle.workspace_mode == "isolated"
                ) and handle.worker_model is not None:
                    handle.worker_model.retire()
                    handle.worker_model = None
                self.hub.save(handle)
                with anyio.move_on_after(NOTIFY_SECONDS, shield=True):
                    await notify(
                        handle,
                        ctx,
                        status=handle.status,
                        tokens=handle.tokens,
                        model=handle.model or None,
                    )
        result = labelled(handle, result)
        if unread:
            result += (
                f"\n\n[pcode] {unread} message(s) sent with manage_worker arrived after the "
                "worker's last step and were not read."
            )
        return result

    def _isolated(self, agent_name, workspace_mode):
        if not self.allow_isolation:
            if workspace_mode == "isolated":
                raise ModelRetry(
                    "Nested sub-agents run in shared mode; use workspace_mode='shared' or 'auto'."
                )
            return False
        return workspace_mode == "isolated" or (
            workspace_mode == "auto" and agent_name == "worker" and isolation_enabled()
        )

    async def _continue_on(self, ctx, agent_name, handle, model) -> str | None:
        """The checked `model` to continue `handle` on: the one named, else its own."""
        named = (model or "").strip() or None
        model = named or continued_model(handle, getattr(ctx, "model", None))
        sub_agent = self._agents.get(agent_name)
        try:
            model = await self._add_model(ctx, agent_name, model)
            if sub_agent is not None:
                self._resolve_model_key(agent_name, sub_agent, model)
        except ModelRetry as error:
            if named:
                raise
            raise ModelRetry(
                f"Worker {handle.id} runs on {model}, which cannot be used now: {error} "
                "Pass `model` to continue it on another one."
            ) from error
        return model

    async def _delegate(self, ctx, agent_name, task, isolated, model, queued_base=None):
        model = await self._add_model(ctx, agent_name, model)
        handle = current_worker()
        if handle is not None:
            if model:
                handle.model = _resolved_model_label(
                    model, self._models.get(model)
                )  # As run, not as typed.
                handle.model_key, handle.model_inherited = model, False
            else:
                handle.model_key, handle.model_inherited = "", False
                sub_agent = self._agents.get(agent_name)
                if sub_agent is not None and sub_agent.models:
                    first = handle.model_key = str(sub_agent.models[0])
                    handle.model = _resolved_model_label(first, self._models.get(first))
                else:
                    resolved = (
                        sub_agent.agent.model
                        if sub_agent is not None and sub_agent.agent.model is not None
                        else getattr(ctx, "model", None)
                    )
                    handle.model = _model_label(resolved)
                    if (
                        sub_agent is not None
                        and sub_agent.agent.model is None
                        and sub_agent.models is None
                    ):
                        handle.model_key = session_spec(resolved)
                        handle.model_inherited = bool(handle.model_key)
            await notify(handle, ctx, workspace=handle.workspace_mode, model=handle.model or None)
        if not isolated:
            return await super().delegate_task(ctx, agent_name, task, model)
        if not isolation_enabled():
            raise ModelRetry(
                "Isolated delegation requires both worktree=on and worker_isolation=on "
                "in the active config. Use shared mode without worker isolation."
            )
        if agent_name != "worker":
            raise ModelRetry("Only the built-in worker supports isolated workspaces; use shared.")
        key = self._resolve_model_key(agent_name, self._agents[agent_name], model)
        if handle is not None:
            handle.activity = SETTING_UP
            handle.mark_progress()
        try:
            store = TaskWorktrees(self.workspace)
            creation = asyncio.create_task(
                asyncio.to_thread(store.create, wait=True, queued_base=queued_base)
            )
            try:
                record = await _joined(creation)
            except asyncio.CancelledError:
                if not creation.cancelled() and creation.exception() is None:
                    created = creation.result()
                    if handle is not None:
                        handle.worktree_task_id = created.task_id
                    await _finish(
                        store,
                        created.task_id,
                        "cancelled",
                        "Delegation cancelled during creation; checkout preserved.",
                    )
                raise
            if handle is not None:
                handle.worktree_task_id = record.task_id
                handle.admitted.set()
        except WorktreeError as error:
            raise ModelRetry(str(error)) from error
        token = _outcome.set(None)
        try:
            # Timeout or failure preserves the artifact below.
            try:
                async with asyncio.timeout(SETUP_TIMEOUT_SECONDS):
                    await _setup(describe(Path(record.worktree)))
            except TimeoutError:
                raise WorktreeError(f"Worktree setup exceeded {SETUP_TIMEOUT_SECONDS}s") from None
            if handle is not None:
                handle.activity = "Starting"
                handle.mark_progress()
            async with self.worker_factory(Path(record.worktree)) as worker:
                prompt = (
                    f"{task}\n\nYou are working in an isolated task worktree.\n"
                    f"Task ID: {record.task_id}\nBase commit: {record.base_commit}\n"
                    f"Branch: {record.branch}\nWorkspace: {record.worktree}\n"
                    "Edit and test here. Commit completed changes on this branch. "
                    "Do not push, merge into another checkout, or remove this worktree. "
                    "The parent will review and integrate your result. Stop all jobs before "
                    "finishing; remaining jobs will be terminated when delegation ends."
                )
                # Harness hands a delegate the parent's workspace; this one
                # works in its own checkout instead. Preserve the parent's
                # authority (e.g. 'none' in an untrusted folder) so isolated
                # workers never escalate repo instructions or skills.
                workspace: Workspace = Workspace(LocalWorkspaceBackend(record.worktree))
                parent_authority = getattr(getattr(ctx, "workspace", None), "authority", "operator")
                if parent_authority != "operator":
                    workspace = AuthorityWorkspace(workspace, authority=parent_authority)
                ended = await self._run_delegation(
                    replace(ctx, workspace=workspace),
                    agent_name,
                    replace(self._agents[agent_name], agent=worker),
                    task=prompt,
                    key=key,
                    workspace=workspace,
                )
            summary = ended.output if isinstance(ended, _Ended) else str(ended)
            status = (
                "completed"
                if (ended.outcome == "ok" if isinstance(ended, _Ended) else _outcome.get() == "ok")
                else "failed"
            )
            record = await _finish(store, record.task_id, status, summary)
        except asyncio.CancelledError:
            await _finish(
                store, record.task_id, "cancelled", "Delegation cancelled; partial work preserved."
            )
            raise
        except Exception as error:
            # Preserve the artifact even when Harness reports a retry or setup fails.
            # A contained crash arrives as Harness's retry, already described.
            summary = str(error) if isinstance(error, ModelRetry) else None
            record = await _finish(
                store, record.task_id, "failed", summary or f"{type(error).__name__}: {error}"
            )
        finally:
            _outcome.reset(token)
        return {
            "workspace_mode": "isolated",
            "status": record.status,
            "task_id": record.task_id,
            "branch": record.branch,
            "worktree": record.worktree,
            "parent": record.parent,
            "parent_branch": record.parent_branch,
            "base_commit": record.base_commit,
            "head_commit": record.head_commit,
            "dirty": record.dirty,
            "verification": "Worker-reported; see report below.",
            "summary": record.summary,
        }

    def _run_model(self, ctx, sub_agent, *, key, is_self):
        """Harness's model and settings, with the session's worker effort when one applies.

        Only the built-in `worker` on the session's worker model gets it; see
        `agent_policy.worker_effort`.
        """
        model, settings = super()._run_model(ctx, sub_agent, key=key, is_self=is_self)
        name = sub_agent.name or getattr(sub_agent.agent, "name", None)
        if is_self or name != "worker" or model is None:
            return model, settings
        from pcode import agent_policy
        from pcode.agent import with_effort
        from pcode.teams import NestedPolicyGuard

        try:
            lead = getattr(ctx, "model", None)
            # A nested run's hub belongs to no session; the guard it was handed does.
            guard = next(
                (c for c in self._shared_capabilities if isinstance(c, NestedPolicyGuard)), None
            )
            policy = (
                guard.policy()
                if guard is not None
                else agent_policy.load_policy(self.hub.session_directory)
            )
            effort = agent_policy.worker_effort(lead, key, policy=policy)
        except Exception:
            # A worker never fails over an unreadable effort; it runs as it would have.
            logger.debug("Could not read the worker effort", exc_info=True)
            return model, settings
        if effort is None:
            return model, settings
        spec = key or agent_policy.resolve_model_spec(lead) or ""
        return model, with_effort(spec, model, settings, effort)

    async def _run_delegation(self, ctx, agent_name, sub_agent, **kwargs):
        from pcode.antigravity import AcpModel, unwrap

        key = kwargs.get("key")
        effective = (
            self._models[key].model
            if key is not None and key in self._models
            else sub_agent.agent.model
            if sub_agent.agent.model is not None
            else getattr(ctx, "model", None)
        )
        override_model = None
        handle = current_worker()
        if handle is not None:
            handle.admitted.set()
        if (native := unwrap(effective)) is not None:
            # Each Antigravity worker runs in its own isolated `agy` session,
            # never sharing the parent's (which holds `_lock` during its turn)
            # or a sibling worker's process.
            reusable = handle.worker_model if handle is not None else None
            if isinstance(reusable, AcpModel) and reusable.model_id == native.model_id:
                override_model = reusable
            else:
                if isinstance(reusable, AcpModel):
                    reusable.retire()
                override_model = native.fresh(worker=True)
                if handle is not None:
                    handle.worker_model = override_model
        elif handle is not None and handle.worker_model is not None:
            handle.worker_model.retire()
            handle.worker_model = None
        resumable_agent = ResumableAgent(sub_agent.agent, model=override_model)
        resumable = replace(sub_agent, agent=resumable_agent)
        model_token = _worker_model.set(override_model or effective)
        try:
            return await super()._run_delegation(ctx, agent_name, resumable, **kwargs)
        finally:
            _worker_model.reset(model_token)
            if override_model is not None and handle is None:
                override_model.retire()

    def _crash_outcome(self, agent_name, sub_agent, exc):
        """Harness's containment, minus the raw exception text and the traceback.

        Harness puts `str(exc)` in the parent's retry message, which the model,
        the transcript and the panel all see; SDK messages can carry provider
        bodies, so describe it the way a failed turn is described instead. Its
        warning prints a traceback over the terminal, which has no log handler.
        """
        contain = sub_agent.contain_errors
        if not (self._contain_errors if contain is None else contain):
            raise exc
        logger.debug("Contained crash from sub-agent %r", agent_name, exc_info=exc)
        handle = current_worker()
        recorder = getattr(self, "record_error", None) or _inherited_error_recorder.get()
        if callable(recorder):
            run_id = f"worker:{handle.id}" if handle is not None and handle.id else "worker"
            model = getattr(sub_agent.agent, "active_model", None) or _worker_model.get()
            if model is None:
                model = (handle.model if handle is not None and handle.model else None) or (
                    sub_agent.agent.model
                )
            context = provider_context(model) if model is not None else None
            try:
                recorder(exc, run_id=run_id, provider_context=context or None)
            except Exception:
                logger.debug("Could not record worker crash to session diagnostics", exc_info=True)
        # Some providers validate model IDs only on the first request. Keep
        # uncatalogued IDs usable and offer alternatives only after rejection.
        hint = ""
        if handle and handle.model_key and not handle.model_inherited:
            from pydantic_ai.exceptions import ModelHTTPError

            from pcode.agent import _offered_under, is_unknown_model

            if is_unknown_model(exc) or (
                isinstance(exc, ModelHTTPError)
                and exc.status_code in (400, 404, 422)
                and "model" in str(exc.body).lower()
            ):
                hint = _offered_under(handle.model_key)
        return _Ended(
            outcome="contained",
            output=(
                f"Sub-agent {agent_name!r} crashed: {error_message(exc)} "
                "Treat this as a recoverable failure; its changes so far stay in the workspace."
                + (f" {hint}" if hint else "")
            ),
            cause=exc,
        )

    async def _settle(self, *args, **kwargs):
        ended = await super()._settle(*args, **kwargs)
        _outcome.set(ended.outcome)
        return ended

    async def task_worktree(
        self,
        action: Literal["list", "integrate", "discard"],
        task_id: str = "",
        confirm: bool = False,
    ) -> Any:
        """List isolated worker tasks, merge one into its parent branch, or discard one.

        integrate needs clean parent and child checkouts and never touches mainline;
        conflicts stay in the parent to resolve, commit and retry. discard of
        unintegrated or dirty work needs confirm=True, only after the user approves.

        Args:
            action: list (survives restarts), integrate, or discard.
            task_id: The task, for integrate and discard.
            confirm: For discard: the user approved losing unintegrated work.
        """
        if action != "list" and not task_id.strip():
            raise ModelRetry(f"task_worktree action={action!r} needs a task_id.")
        try:
            # Opening the store runs git and fails outside a checkout: keep it
            # off the event loop for writes, and inside the retry handling.
            if action == "list":
                return [asdict(record) for record in TaskWorktrees(self.workspace).list()]
            if action == "integrate":
                work = asyncio.to_thread(lambda: TaskWorktrees(self.workspace).integrate(task_id))
            else:
                work = asyncio.to_thread(
                    lambda: TaskWorktrees(self.workspace).discard(task_id, confirm)
                )
            return asdict(await _joined(asyncio.create_task(work)))
        except WorktreeError as error:
            raise ModelRetry(str(error)) from error

    async def manage_worker(
        self,
        ctx: RunContext,
        action: Literal["answer", "message", "stop", "list"],
        worker_id: str = "",
        text: str = "",
    ) -> Any:
        """Answer a worker's question, message or stop a running one, or list workers.

        Args:
            action: answer (its ask_parent question), message (read before its next
                step), stop (background workers only), or list. list gives each running
                worker's elapsed_seconds, seconds_since_progress, activity, running_tools
                and a `liveness` verdict (tool_calls counts this run only); tokens is
                null until a model call ends.
            worker_id: The worker, such as w3; not needed for list.
            text: The answer or message.
        """
        if action == "list":
            by_id = {handle.id: handle.summary() for handle in self.hub.handles()}
            for worker_id in self.hub._saved_ids():
                if worker_id in by_id:
                    continue
                if (saved := self.hub.saved_summary(worker_id)) is not None:
                    by_id[worker_id] = saved
            return [by_id[worker_id] for worker_id in sorted(by_id, key=_number)]
        if not worker_id.strip():
            raise ModelRetry(f"manage_worker action={action!r} needs a worker_id.")
        if action == "stop":
            return self._stop_worker(worker_id)
        if not text.strip():
            raise ModelRetry(f"manage_worker action={action!r} needs text.")
        if action == "answer":
            return self._answer_worker(worker_id, text)
        return self._message_worker(worker_id, text)

    def _answer_worker(self, worker_id: str, answer: str) -> str:
        handle = self.hub.require(worker_id)
        question = handle.question
        if question is None:
            raise ModelRetry(
                f"Worker {handle.id} has no open question"
                + ("." if handle.running else f"; it is {handle.status}.")
                + (" Use action='message' to tell it something." if handle.running else "")
            )
        question.answer = answer
        question.delivered = True
        question.answered.set()
        return f"Answered worker {handle.id}."

    def _message_worker(self, worker_id: str, message: str) -> str:
        handle = self.hub.require(worker_id)
        if not handle.running:
            raise ModelRetry(
                f"Worker {handle.id} is {handle.status}. Use delegate_task with "
                f"continue_worker='{handle.id}' for a follow-up."
            )
        handle.inbox.append(message)
        return f"Queued for worker {handle.id}; it reads it before its next step."

    def _stop_worker(self, worker_id: str) -> str:
        handle = self.hub.require(worker_id)
        if not handle.running:
            return f"Worker {handle.id} is already {handle.status}."
        if handle.cancel is None:
            raise ModelRetry(
                f"Worker {handle.id} is not in the background, so its delegate_task call is "
                "still waiting on it; it cannot be stopped from here."
            )
        handle.stop_requested = True
        handle.cancel()
        return f"Stopping worker {handle.id}; a notice arrives when it has stopped."
