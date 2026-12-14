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
    "Verify delegated work proportionally before calling "
    "`review_worker(worker_id, verdict, note)`. "
    "For code or file changes, inspect the diff or changed files and run focused checks rather "
    "than trusting the worker's report alone (for isolated worktrees, review the branch before "
    "integrating and verify the combined changes). "
    "For lightweight research or read-only exploration, keep verification proportional: "
    "sanity-check key claims or paths without heavy ceremony. "
    "A plan step linked to one or more workers (`plan_step`) cannot be completed until every "
    "linked worker is accepted (or a rejected attempt is superseded by a later accepted retry)."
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


def _read_agents_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def _explicit_policy_keys(session_directory: Path | None) -> dict[str, Any]:
    """Explicit keys from global and session `agents.json` (session wins; None inherits)."""
    from pcode.preferences import config_dir

    merged: dict[str, Any] = {}
    paths = [config_dir() / "agents.json"]
    if session_directory is not None:
        paths.append(session_directory / "agents.json")
    for path in paths:
        for key, value in _read_agents_json(path).items():
            if value is not None:
                merged[key] = value
    return merged


def _load_agent_policy(session_directory: Path | None) -> Any:
    """Call `pcode.agent_policy.load_policy` when available; None if absent or broken."""
    try:
        from pcode import agent_policy
    except ImportError:
        return None
    loader = getattr(agent_policy, "load_policy", None)
    if not callable(loader):
        return None
    try:
        return loader(session_directory)
    except Exception:  # noqa: BLE001 - optional policy must never break a turn.
        return None


def _policy_snapshot(session_directory: Path | None) -> _PolicySnapshot:
    """Determine explicit worker policy settings that take precedence over manager fallbacks."""
    explicit = _explicit_policy_keys(session_directory)
    loaded = _load_agent_policy(session_directory)

    raw_usage = getattr(loaded, "usage", None) if loaded is not None else None
    if not isinstance(raw_usage, str) or not raw_usage.strip():
        raw_usage = explicit.get("usage")
    usage = raw_usage.strip() if isinstance(raw_usage, str) and raw_usage.strip() else None

    explicit_model: str | None = None
    raw_explicit_model = explicit.get("model")
    if isinstance(raw_explicit_model, str) and raw_explicit_model.strip():
        explicit_model = raw_explicit_model.strip()
    elif loaded is not None:
        raw_loaded_model = getattr(loaded, "model", None)
        if (
            isinstance(raw_loaded_model, str)
            and raw_loaded_model.strip()
            and raw_loaded_model.strip() not in ("same", "auto")
        ):
            explicit_model = raw_loaded_model.strip()

    explicit_budget: int | None = None
    raw_explicit_budget = explicit.get("token_budget")
    if type(raw_explicit_budget) is int and raw_explicit_budget >= 0:
        explicit_budget = raw_explicit_budget
    elif loaded is not None:
        raw_loaded_budget = getattr(loaded, "token_budget", None)
        if type(raw_loaded_budget) is int and raw_loaded_budget > 0:
            explicit_budget = raw_loaded_budget

    raw_allowed = getattr(loaded, "allowed_models", None) if loaded is not None else None
    if not raw_allowed:
        raw_allowed = explicit.get("allowed_models")
    allowed_models = (
        tuple(m.strip() for m in raw_allowed if isinstance(m, str) and m.strip())
        if isinstance(raw_allowed, list | tuple | set | frozenset)
        else ()
    )

    return _PolicySnapshot(
        usage=usage,
        explicit_model=explicit_model,
        explicit_budget=explicit_budget,
        allowed_models=allowed_models,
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
    linked: list[_LinkedWorker] = []
    in_memory: set[str] = set()
    for handle in hub.handles():
        in_memory.add(handle.id)
        if handle.plan_step != step:
            continue
        linked.append(
            _LinkedWorker(
                id=handle.id,
                call_id=handle.call_id,
                status=handle.status,
                review=handle.review,
                running=handle.running,
                claimed=handle.claimed,
            )
        )
    if hasattr(hub, "_saved_ids") and hasattr(hub, "saved_summary"):
        for worker_id in hub._saved_ids():
            if worker_id in in_memory:
                continue
            summary = hub.saved_summary(worker_id)
            if not summary or summary.get("plan_step") != step:
                continue
            linked.append(
                _LinkedWorker(
                    id=worker_id,
                    call_id="",
                    status=str(summary.get("status") or "done"),
                    review=str(summary.get("review") or ""),
                    running=False,
                    claimed=0,
                )
            )
    linked.sort(key=_order_key)
    return linked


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
    # Highest `claimed` on a step when a worker was rejected, keyed by
    # `(id(hub), call_id)`, so an already-running parallel sibling cannot
    # clear that rejection.
    rejected_at: dict[tuple[int, str], int] = {}
    # Prior rejected/failed attempts on the same step observed when a new
    # delegation started, keyed by `(id(hub), call_id)`.
    supersedes: dict[tuple[int, str], frozenset[tuple[str, str]]] = {}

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

    def is_superseded(
        hub: worker_channel.WorkerHub, target: _LinkedWorker, accepted: list[_LinkedWorker]
    ) -> bool:
        if target.review == "rejected":
            watermark = rejected_at.get((id(hub), target.call_id)) if target.call_id else None
            for later in accepted:
                if later.id == target.id:
                    continue
                later_key = (id(hub), later.call_id)
                if later.call_id and later_key in supersedes:
                    prior = supersedes[later_key]
                    if (target.id, target.call_id) in prior or (target.id, "") in prior:
                        return True
                    continue
                if watermark is not None:
                    if later.claimed > watermark:
                        return True
                    continue
                if _order_key(later) > _order_key(target):
                    return True
            return False
        if not target.review and target.status in ("failed", "stopped"):
            for later in accepted:
                if later.id == target.id or not later.call_id:
                    continue
                prior = supersedes.get((id(hub), later.call_id))
                if prior and ((target.id, target.call_id) in prior or (target.id, "") in prior):
                    return True
            return False
        return False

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
            elif is_superseded(hub, worker, accepted):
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
        if verdict == "rejected":
            step_max = max(
                (h.claimed for h in hub.handles() if h.plan_step == handle.plan_step),
                default=handle.claimed,
            )
            if handle.call_id:
                rejected_at[(id(hub), handle.call_id)] = step_max
        elif handle.call_id:
            rejected_at.pop((id(hub), handle.call_id), None)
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

    def record_supersedes(hub: worker_channel.WorkerHub | None, call, args: dict) -> None:
        if hub is None:
            return
        step = str(args.get("plan_step") or "").strip()
        call_id = getattr(call, "tool_call_id", None)
        if not step or not call_id:
            return
        prior = frozenset(
            (w.id, w.call_id)
            for w in _linked_workers(hub, step)
            if w.call_id != call_id
            and not w.running
            and (w.review == "rejected" or w.status in ("failed", "stopped"))
        )
        supersedes[(id(hub), call_id)] = prior

    def check_delegation(hub, args: dict) -> dict:
        policy = _policy_snapshot(_session_directory(hub))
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
        if model and agent == "worker" and not str(args.get("model") or "").strip():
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
        if name == DELEGATE:
            record_supersedes(hub, call, args)
            if active():
                return check_delegation(hub, args)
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
