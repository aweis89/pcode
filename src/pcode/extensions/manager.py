"""Automatic worker review lifecycle, plus legacy `/manager` coordination controls.

In every session (without opting into `/manager`):

- `review_worker(worker_id, verdict, note)` is available to the main agent so
  delegated results can be verified proportionally (diff and focused checks for
  code changes; brief sanity checks for lightweight research) and recorded.
- Completed worker reports carry a `review` expectation in their frontmatter
  (or footer when unformatted) pointing back to proportional verification and
  `review_worker`.
- Any plan step linked to one or more workers (`plan_step`) cannot be completed
  until every linked worker has finished and been accepted (or a rejected or
  failed attempt has been superseded by a later accepted retry).

Legacy `/manager [on [request]|off|status]` remains compatible as an explicit
opt-in for manager memory (`.pcode/manager/decisions.md` and project-scoped
`lessons.md`), forced worktree isolation when `worktree` is on, and legacy
`manager_worker_model` / `manager_token_budget` fallbacks when no explicit
worker policy (`agents.json` / `pcode.agent_policy`) overrides them.

On by default (`/extensions off manager` removes it). Tool definitions and
instructions are fixed for the session so the cached prompt prefix never shifts.
Side questions and workers are never affected. See dev/manager-mode.md.
"""

from __future__ import annotations

import json
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.messages import ModelRequest, ToolReturnPart, UserPromptPart
from pydantic_ai.tools import ToolDefinition

import pcode.isolated_delegation as iso
from pcode import worker_channel
from pcode.extensions.plan_mode import is_side
from pcode.steering import run_request

MANAGER = ".pcode/manager"
ACTIVE = ".active"
DECISIONS = "decisions.md"
LESSONS = "lessons.md"
# Each file is cut here in the opt-in /manager reminder; the model can read the rest.
FILE_LIMIT = 4000
PLAN_TOOLS = {"update_task_status", "update_task_statuses", "write_plan"}
DELEGATE = "delegate_task"
MANAGER_TOOLS = frozenset({"review_worker"})

INSTRUCTIONS = (
    "Handle focused, moderate, or tightly coupled tasks directly in this session; each worker "
    "starts a fresh context and multiplies token use. Reserve `delegate_task` for genuinely "
    "large separable workstreams, broad exploration that would crowd this context, or explicit "
    "user requests for sub-agents (such as a review) — leaving aggressive parallelism for "
    "manager mode or `prefer` policy. When you do delegate, give a self-contained brief, link "
    "`plan_step` when applicable, pass dependencies via `include_reports`, and verify the result "
    "proportionally before calling `review_worker(worker_id, verdict, note)` (inspect the diff "
    "and run focused checks for code changes; sanity-check key paths for lightweight research). "
    "A `plan_step` linked to workers cannot be completed until every linked worker is accepted "
    "(or a failed/rejected attempt is superseded by an accepted retry)."
)

RULES = """\
- Coordinate: hand substantial work to workers (`delegate_task`) and keep your context \
for planning and checking. Small edits you can make yourself; use your judgement.
- Verify each worker's result proportionally (diff and focused checks for code changes; \
brief sanity check for lightweight research), then call `review_worker`; a plan step \
linked to workers (`plan_step`) completes only once every linked worker is accepted.
- Note choices workers must share in `{decisions}` and pass them into briefs.{extra}"""

REMINDER = "<manager-mode>\nManager mode is on.\n{rules}{files}\n</manager-mode>"

ISOLATION = (
    "\n- Workers get isolated worktrees: commit before delegating, then "
    "`task_worktree(action='integrate')`."
)


@dataclass(frozen=True)
class _LinkedWorker:
    id: str
    call_id: str
    status: str
    review: str
    running: bool
    claimed: int
    supersedes: frozenset[tuple[str, str]] = frozenset()


@dataclass(frozen=True)
class _PolicySnapshot:
    usage: str | None = None
    explicit_model: str | None = None
    explicit_budget: int | None = None
    allowed_models: tuple[str, ...] = ()


def _excerpt(path: Path) -> str:
    try:
        text = path.read_text().strip()
    except OSError, UnicodeDecodeError:
        return ""
    if len(text) > FILE_LIMIT:
        text = text[:FILE_LIMIT] + f"\n[truncated; read {path.name} for the rest]"
    return text


def _field(item, name: str):
    """A plan item's field, whether the validated args hold models or dicts."""
    return item.get(name) if isinstance(item, dict) else getattr(item, name, None)


def _status(value) -> str:
    return str(getattr(value, "value", value) or "")


def _in_worker(ctx: RunContext) -> bool:
    return (
        worker_channel.current_worker() is not None
        or getattr(getattr(ctx, "agent", None), "name", None) == "worker"
    )


def _session_directory(hub: worker_channel.WorkerHub | None) -> Path | None:
    workers_dir = getattr(hub, "_directory", None)
    return workers_dir.parent if isinstance(workers_dir, Path) else None


def _policy_snapshot(session_directory: Path | None, session_model=None) -> _PolicySnapshot:
    """`explicit_model` is set when /agents (session, pairing, global) picks the worker."""
    from pcode.agent_policy import SAME_SOURCES, configured_worker, load_policy, resolve_model_spec

    policy = load_policy(session_directory)
    choice = configured_worker(policy, session_model) if policy.invalid_model is None else None
    explicit = (
        None
        if choice is None
        else resolve_model_spec(choice.model) or "the session model"
        if choice.source in SAME_SOURCES
        else str(choice.model)
    )
    return _PolicySnapshot(
        usage=policy.usage,
        explicit_model=explicit,
        explicit_budget=policy.token_budget
        if policy.sources["token_budget"] != "default"
        else None,
        allowed_models=policy.allowed_models,
    )


def _insert_frontmatter_field(text: str, key: str, value: str) -> str:
    raw_lines = text.splitlines(keepends=True)
    newline = "\r\n" if raw_lines and raw_lines[0].endswith("\r\n") else "\n"
    for idx in range(1, len(raw_lines)):
        if raw_lines[idx].rstrip("\r\n") == "---":
            raw_lines.insert(idx, f"{key}: {json.dumps(value, ensure_ascii=False)}{newline}")
            return "".join(raw_lines)
    return text


def _review_expectation(
    handle: worker_channel.WorkerHandle, *, has_code_changes: bool | None = None
) -> str | None:
    if handle.running or handle.review:
        return None
    step_note = (
        f" Required before completing plan step {handle.plan_step}." if handle.plan_step else ""
    )
    if handle.status != "done":
        if not handle.plan_step:
            return None
        return (
            f"pending ({handle.status}); retry or call "
            f"review_worker('{handle.id}', 'rejected', note) before completing "
            f"plan step {handle.plan_step}."
        )
    if handle.workspace_mode == "isolated":
        if has_code_changes is False:
            return (
                "pending; no branch changes detected — do a brief proportional sanity check for "
                f"lightweight research, then call review_worker('{handle.id}', 'accepted', note)."
                f"{step_note}"
            )
        return (
            "pending; verify code changes on the branch (inspect diff and run focused checks) "
            "before integrating — or keep verification proportional for lightweight research — "
            f"then call review_worker('{handle.id}', 'accepted'|'rejected', note)."
            f"{step_note}"
        )
    return (
        "pending; verify code changes (inspect diff/files and run focused checks) or "
        "sanity-check lightweight research proportionally, then call "
        f"review_worker('{handle.id}', 'accepted'|'rejected', note)."
        f"{step_note}"
    )


def _attach_review_expectation(handle: worker_channel.WorkerHandle, result: Any) -> Any:
    if not isinstance(result, str):
        return result
    parsed = worker_channel.parse_frontmatter(result)
    if parsed is not None and "worker_id" in parsed[0]:
        fields, _body = parsed
        if "review" in fields:
            return result
        has_code_changes: bool | None = None
        if fields.get("workspace_mode") == "isolated":
            base = fields.get("base_commit")
            head = fields.get("head_commit")
            dirty = fields.get("dirty")
            if base and head == base and dirty is False:
                has_code_changes = False
            elif (base and head and head != base) or dirty is True:
                has_code_changes = True
        note = _review_expectation(handle, has_code_changes=has_code_changes)
        if not note:
            return result
        return _insert_frontmatter_field(result, "review", note)
    note = _review_expectation(handle)
    if not note or "\n[review] " in result or result.startswith("[review] "):
        return result
    return f"{result}\n\n[review] {note}"


def _order_key(worker: _LinkedWorker) -> tuple[int, tuple[int, ...]]:
    return (worker.claimed, worker_channel._number(worker.id))


def _describe_blocker(worker: _LinkedWorker) -> str:
    if worker.running:
        return f"{worker.id} (running)"
    return f"{worker.id} ({worker.status}, review {worker.review or 'pending'})"


def _linked_workers(hub: worker_channel.WorkerHub, step: str) -> list[_LinkedWorker]:
    linked = [
        _LinkedWorker(
            id=handle.id,
            call_id=handle.call_id,
            status=handle.status,
            review=handle.review,
            running=handle.running,
            claimed=handle.claimed,
            supersedes=frozenset(handle.supersedes),
        )
        for handle in hub.linked_handles(step)
    ]
    linked.sort(key=_order_key)
    return linked


def _is_superseded(target: _LinkedWorker, accepted: list[_LinkedWorker]) -> bool:
    if target.review != "rejected" and not (
        not target.review and target.status in ("failed", "stopped")
    ):
        return False
    target_key = (target.id, target.call_id)
    return any(later.id != target.id and target_key in later.supersedes for later in accepted)


class _ManagerCapability(Capability):
    """Shared-mode workers inherit the parent's extensions; review tools aren't theirs."""

    def __init__(self, *, after_tool: Callable[..., Any] | None = None, **kwargs) -> None:
        super().__init__(**kwargs)
        self._after_tool = after_tool

    async def prepare_tools(
        self, ctx: RunContext, tool_defs: list[ToolDefinition]
    ) -> list[ToolDefinition]:
        # Receives every function tool of the run, not only this capability's.
        if not _in_worker(ctx):
            return tool_defs
        return [tool for tool in tool_defs if tool.name not in MANAGER_TOOLS]

    async def after_tool_execute(self, ctx, *, call, tool_def, args, result):
        if self._after_tool is None:
            return result
        return await self._after_tool(ctx, call=call, tool_def=tool_def, args=args, result=result)


def _instructions(ctx: RunContext) -> str:
    return "" if _in_worker(ctx) else INSTRUCTIONS


def setup(pcode) -> None:
    if pcode.is_worker:
        return
    workspace = Path(pcode.workspace)
    directory = workspace / MANAGER
    marker = directory / ACTIVE
    # The hub as last seen by a hook, for `/manager status` (commands get no
    # run context). Workers are memory only, so a reload rightly forgets it.
    seen: dict[str, worker_channel.WorkerHub] = {}
    # The run that already got this turn's opt-in /manager reminder; later
    # requests in the same run (tool results, background results, questions,
    # steering) do not.
    reminded: dict[str, str] = {}

    def reason() -> str | None:
        try:
            return marker.read_text().strip() or "on"
        except FileNotFoundError:
            return None

    def active() -> bool:
        return reason() is not None

    def preference(key: str):
        from pcode.preferences import SETTINGS, load_preferences

        return load_preferences().get(key, SETTINGS[key].default)

    def worktree_on() -> bool:
        return preference("worktree") == "on"

    def budget() -> int:
        value = str(preference("manager_token_budget") or "0")
        return int(value) if value.isascii() and value.isdecimal() else 0

    def start(why: str) -> None:
        directory.mkdir(parents=True, exist_ok=True)
        ignore = directory / ".gitignore"
        if not ignore.exists():
            ignore.write_text("*\n")
        marker.write_text((" ".join(why.split()) or "on") + "\n")
        # Harmless with `worktree` off: isolation_enabled() still requires it.
        iso.force_isolation = True

    def stop() -> None:
        marker.unlink(missing_ok=True)
        iso.force_isolation = False

    # Lessons belong to the project, so they live in its main checkout: a
    # session worktree's `.pcode/` goes when the worktree is merged and removed.
    # Decisions are per task and may go with it; lessons may not.
    from pcode.worktree import repo_scope

    lessons_dir = repo_scope(workspace) / MANAGER
    shared_lessons = lessons_dir != directory.resolve()

    def lessons() -> Path:
        return lessons_dir / LESSONS

    def relative(name: str) -> str:
        if name == LESSONS and shared_lessons:
            return str(lessons())
        return f"{MANAGER}/{name}"

    def rules() -> str:
        extra = ISOLATION if worktree_on() else ""
        return RULES.format(decisions=relative(DECISIONS), extra=extra)

    def reminder() -> str:
        files = ""
        for name, path, heading in (
            (DECISIONS, directory / DECISIONS, "Decisions so far"),
            (LESSONS, lessons(), "Lessons"),
        ):
            if text := _excerpt(path):
                files += f"\n\n{heading} ({relative(name)}):\n{text}"
        return REMINDER.format(rules=rules(), files=files)

    def blocking_workers(hub: worker_channel.WorkerHub, step: str) -> list[_LinkedWorker]:
        linked = _linked_workers(hub, step)
        if not linked:
            return []
        accepted = [w for w in linked if not w.running and w.review == "accepted"]
        blockers: list[_LinkedWorker] = []
        for worker in linked:
            if worker.running:
                blockers.append(worker)
            elif worker.review == "accepted":
                continue
            elif _is_superseded(worker, accepted):
                continue
            else:
                blockers.append(worker)
        return blockers

    def status() -> str:
        why = reason()
        lines = [f"Manager mode on: {why}" if why else "Manager mode is off."]
        lines.append("Worker review & plan gates: active automatically.")
        hub = seen.get("hub")
        policy = _policy_snapshot(_session_directory(hub))
        handles = hub.handles() if hub is not None else []
        if handles:
            lines.append("Workers:")
            for handle in handles:
                review = f", {handle.review}" if handle.review else ""
                step = f", step {handle.plan_step}" if handle.plan_step else ""
                lines.append(
                    f"  {handle.id} {handle.status}{review}{step}, {handle.tokens:,} tokens"
                    f" ({handle.purpose or ' '.join(handle.task.split())[:60]})"
                )
        else:
            lines.append("Workers: none yet.")
        spent = total(hub)
        if policy.explicit_budget is not None:
            lines.append(
                f"Worker tokens: {spent:,} of {policy.explicit_budget:,} (from /agents policy)"
                if policy.explicit_budget
                else f"Worker tokens: {spent:,} (unlimited via /agents policy)"
            )
        else:
            limit = budget()
            lines.append(
                f"Worker tokens: {spent:,} of {limit:,}"
                if limit
                else f"Worker tokens: {spent:,} (no budget; set manager_token_budget)"
            )
        if policy.explicit_model is not None:
            lines.append(f"Worker model: {policy.explicit_model} (from /agents policy)")
        else:
            model = preference("manager_worker_model")
            lines.append(f"Worker model: {model or 'the session model'}")
        if not worktree_on():
            lines.append("Worker isolation: off (the worktree preference is off).")
        else:
            lines.append(
                "Worker isolation: " + ("on" if why and iso.force_isolation else "off") + "."
            )
        return "\n".join(lines)

    def manager_command(argument: str) -> str | None:
        argument = argument.strip()
        word, _, rest = argument.partition(" ")
        if word == "status" and not rest:
            pcode.ui.notify(status())
            return None
        if word == "off" and not rest:
            if not active():
                pcode.ui.notify("Manager mode is already off.")
                return None
            stop()
            pcode.ui.notify("Manager mode off.")
            return None
        request = rest.strip() if word == "on" else argument
        if not active():
            start("turned on by the user")
        pcode.ui.notify(
            "Manager mode on: opt-in manager memory (decisions/lessons), forced worktree "
            "isolation (when worktree is on), and legacy manager fallbacks enabled. "
            "/manager off to leave, /manager status to check on it."
        )
        return request or None

    pcode.register_command(
        "/manager",
        "Opt-in manager memory and legacy coordination preset",
        manager_command,
        arguments=("on", "off", "status"),
        free_arguments=True,  # anything else is the request to manage
        argument_descriptions={
            "on": (
                "Turn legacy manager mode on (memory + isolation preset); "
                "text after it is sent as the request"
            ),
            "off": "Leave legacy manager mode (automatic worker review stays active)",
            "status": "Show manager mode, automatic review status, workers, budget and isolation",
        },
    )

    def side(ctx) -> bool:
        return is_side(ctx) or worker_channel.current_worker() is not None

    async def review_worker(
        ctx: RunContext,
        worker_id: str,
        verdict: Literal["accepted", "rejected"],
        note: str = "",
    ) -> str:
        """Record your review verdict on a finished worker once you have verified it.

        For code changes, inspect the diff or changed files and run focused checks before
        accepting. For lightweight research or read-only exploration, a brief proportional
        sanity check suffices.

        Args:
            worker_id: The worker, such as w3.
            verdict: Whether the result holds up ('accepted' or 'rejected').
            note: What you verified, or what needs fixing.
        """
        if side(ctx):
            raise ModelRetry("Only the main agent can review workers.")
        hub = worker_channel.hub_for(ctx)
        if hub is None:
            raise ModelRetry("There are no workers to review here.")
        handle = hub.require(worker_id)
        if handle.running:
            raise ModelRetry(f"Worker {handle.id} is still running; review it once it finishes.")
        handle.review = verdict
        handle.review_note = note.strip()
        hub.save(handle)
        await worker_channel.notify(handle, ctx, review=verdict)
        if verdict == "accepted":
            if handle.plan_step:
                remaining = blocking_workers(hub, handle.plan_step)
                if remaining:
                    waiting = ", ".join(_describe_blocker(w) for w in remaining)
                    step = f" Plan step {handle.plan_step} is still waiting on {waiting}."
                else:
                    step = f" Plan step {handle.plan_step} can now be completed."
            else:
                step = ""
            return f"Worker {handle.id} accepted.{step}"
        if handle.workspace_mode == "isolated":
            return (
                f"Worker {handle.id} rejected. Delegate a new worker with the review note in "
                "its context (isolated worktrees cannot be resumed), then review the new worker."
            )
        return (
            f"Worker {handle.id} rejected. Send the fix as a follow-up (continue_worker for a "
            "shared worker, or a new delegation with the note in its context), then review again."
        )

    def remember(ctx) -> worker_channel.WorkerHub | None:
        hub = worker_channel.hub_for(ctx)
        if hub is not None:
            seen["hub"] = hub
        return hub

    def total(hub) -> int:
        return hub.total_tokens() if hub is not None else 0

    def check_delegation(hub, args: dict, session_model=None) -> dict:
        policy = _policy_snapshot(_session_directory(hub), session_model)
        if policy.explicit_budget is None:
            limit = budget()
            if limit and (spent := total(hub)) >= limit:
                pcode.ui.notify("Manager token budget spent; new delegations refused.", "warning")
                raise ModelRetry(
                    f"The manager token budget ({limit:,} worker tokens) is spent "
                    f"({spent:,} used). Do not delegate more: finish with what the "
                    "workers produced, and tell the user they can raise manager_token_budget."
                )
        if policy.usage == "off" or policy.explicit_model is not None:
            return args
        model = str(preference("manager_worker_model") or "").strip()
        agent = str(args.get("agent_name") or "worker")
        # A continued worker keeps the model it has.
        named = any(str(args.get(key) or "").strip() for key in ("model", "continue_worker"))
        if model and agent == "worker" and not named:
            if not policy.allowed_models or model in policy.allowed_models:
                args = {**args, "model": model}
        return args

    def check_plan(hub, name: str, args: dict) -> None:
        if hub is None:
            return
        if name == "update_task_status":
            changes = [(args.get("task_id"), args.get("status"))]
        elif name == "update_task_statuses":
            changes = [
                (_field(u, "task_id"), _field(u, "status")) for u in args.get("updates") or ()
            ]
        else:
            changes = [(_field(i, "id"), _field(i, "status")) for i in args.get("items") or ()]
        for step, state in changes:
            if not step or _status(state) != "completed":
                continue
            blockers = blocking_workers(hub, str(step))
            if not blockers:
                continue
            if len(blockers) == 1:
                worker = blockers[0]
                if worker.running:
                    raise ModelRetry(
                        f"Plan step {step} is linked to worker {worker.id}, which is still running "
                        f"(review {worker.review or 'pending'}). Wait for it to finish, verify its "
                        f"result, then call review_worker('{worker.id}', 'accepted', note) before "
                        "completing the step."
                    )
                raise ModelRetry(
                    f"Plan step {step} is linked to worker {worker.id}, which is not accepted "
                    f"yet ({worker.status}, review {worker.review or 'pending'}). Verify its "
                    "result (diff and focused checks for code changes, or a proportional sanity "
                    f"check for lightweight research), then call "
                    f"review_worker('{worker.id}', 'accepted', note) before completing the step."
                )
            details = ", ".join(_describe_blocker(w) for w in blockers)
            ids = ", ".join(w.id for w in blockers)
            raise ModelRetry(
                f"Plan step {step} has {len(blockers)} workers not accepted yet: {details}. "
                "Wait for any running workers to finish, verify each worker's result "
                "proportionally (diff and focused checks for code changes; brief sanity check "
                f"for lightweight research), and call review_worker(..., 'accepted', note) for "
                f"{ids} before completing the step."
            )

    async def after_tool(ctx, *, call, tool_def, args, result):
        if tool_def.name != DELEGATE or side(ctx):
            return result
        hub = remember(ctx)
        if hub is None:
            return result
        call_id = getattr(call, "tool_call_id", None)
        handle = hub.for_call(call_id) if call_id else None
        if handle is None and isinstance(result, str):
            parsed = worker_channel.parse_frontmatter(result)
            if parsed is not None and (wid := parsed[0].get("worker_id")):
                handle = hub.get(str(wid))
        if handle is None:
            return result
        return _attach_review_expectation(handle, result)

    pcode.add_capability(
        _ManagerCapability(
            id=pcode.id,
            tools=[Tool(review_worker, takes_ctx=True)],
            instructions=_instructions,
            after_tool=after_tool,
        )
    )

    @pcode.hooks.on.before_tool_execute
    async def guard(ctx, *, call, tool_def, args):
        name = tool_def.name
        if side(ctx):
            if name in MANAGER_TOOLS:
                raise ModelRetry("Only the main agent can review workers.")
            return args
        hub = remember(ctx)
        if not isinstance(args, dict):
            return args
        if name in PLAN_TOOLS:
            check_plan(hub, name, args)
            return args
        if name == DELEGATE and active():
            return check_delegation(hub, args, getattr(ctx, "model", None))
        return args

    @pcode.hooks.on.before_model_request
    async def remind(ctx, request_context):
        # Opt-in legacy /manager reminder and memory (decisions/lessons) only.
        # Once per user turn, persisted in history so the prompt prefix stays
        # cached; skip mid-turn requests and a retry that already carries it.
        if side(ctx):
            return request_context
        remember(ctx)
        if not active():
            return request_context
        run_id = getattr(ctx, "run_id", None)
        if run_id and reminded.get("run") == run_id:
            return request_context
        reminded["run"] = run_id or ""
        request = run_request(ctx, request_context)
        parts = request.parts if isinstance(request, ModelRequest) else ()
        prompts = [p for p in parts if isinstance(p, UserPromptPart)]
        if (
            prompts
            and not any(isinstance(p, ToolReturnPart) for p in parts)
            and not any(str(p.content).startswith("<manager-mode>") for p in prompts)
        ):
            parts.append(UserPromptPart(reminder()))
        return request_context

    # A reload re-imports this module but not isolated_delegation, so resync.
    iso.force_isolation = active()
