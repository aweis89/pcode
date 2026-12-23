"""Model teams (`team:NAME`): a lead model that plans and checks, and a worker model.

Teams live in `<config_dir>/teams.json` (honoring `PCODE_CONFIG_DIR` and
`XDG_CONFIG_HOME`) as `{"version": 1, "teams": {NAME: {"lead": SPEC, "worker": SPEC}}}`.
Each side is a spec a fallback chain accepts as a member (`provider:model`,
`provider@profile:model`, `provider@*:model`, or `chain:NAME`), never another team.

A team is not a model: picking `team:NAME` with /model (or `-m`, or a saved
default) runs the conversation on the lead, and the controller keeps the team
beside it. While a team is active, `TeamCapability` (a per-run capability of
the main conversation, see `AgentRuntime._run_capabilities`) sends workers to
the team's worker model by default and reminds the lead of its role once per
user turn. Anywhere one model is required, a `team:` spec is refused
(`refuse_team`).
"""

from __future__ import annotations

import json
import os
import tempfile
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

from filelock import FileLock
from pydantic_ai import ModelRetry
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import ModelRequest, ToolReturnPart, UserPromptPart

from pcode import agent_policy
from pcode import implementation_routing as routing
from pcode.fallback_chains import _CHAIN_NAME_RE, validate_model_member
from pcode.preferences import config_dir

TEAM_PREFIX = "team:"
DELEGATE = "delegate_task"
WORKFLOW = "run_workflow"
REMINDER_TAG = "<model-team>"
_REMINDER_TAGS = (REMINDER_TAG, routing.REMINDER_TAG, agent_policy.REMINDER_TAG)
REMINDER = """\
<model-team>
{role}
- Hand implementation and broad exploration to workers (`delegate_task`) with \
self-contained briefs, and keep your own context for planning and judgement. Small \
edits you may make yourself.
- Verify each worker's result (read the diff, run the focused checks) before reporting \
it done.
</model-team>"""


@dataclass(frozen=True)
class Team:
    """A named lead model and the worker model its delegations default to."""

    name: str
    lead: str
    worker: str

    @property
    def spec(self) -> str:
        return f"{TEAM_PREFIX}{self.name}"

    def as_dict(self) -> dict[str, str]:
        """What a session manifest records (`SessionInfo.team`)."""
        return {"name": self.name, "lead": self.lead, "worker": self.worker}

    @classmethod
    def from_dict(cls, data) -> Team | None:
        """A team recorded by `as_dict`, or None when `data` is not one."""
        if not isinstance(data, dict):
            return None
        values = [data.get(key) for key in ("name", "lead", "worker")]
        if not all(isinstance(value, str) and value for value in values):
            return None
        return cls(*values)


def teams_path() -> Path:
    """Path to the user's model teams file."""
    return config_dir() / "teams.json"


def is_team_spec(spec: str) -> bool:
    """Whether `spec` is a `team:NAME` reference."""
    return spec.startswith(TEAM_PREFIX) and len(spec) > len(TEAM_PREFIX)


def parse_team_name(spec: str) -> str | None:
    """Extract `NAME` from `team:NAME`, or `None` if `spec` is not a team reference."""
    if not is_team_spec(spec):
        return None
    return spec.removeprefix(TEAM_PREFIX)


def refuse_team(spec: str) -> None:
    """Fail early where a single model is required and a team arrived."""
    if is_team_spec(spec.strip()):
        raise ValueError(
            f"{spec.strip()} is a lead-plus-worker team; pick it with /model {spec.strip()}."
        )


def single_models(models) -> list[str]:
    """`models` without `team:` entries, for pickers that need one model."""
    return [model for model in models if not is_team_spec(model)]


def validate_team_name(name: str) -> str:
    """Validate a team name; raises ValueError if invalid."""
    cleaned = name.strip()
    if not cleaned:
        raise ValueError("Team name cannot be empty.")
    if not _CHAIN_NAME_RE.fullmatch(cleaned):
        raise ValueError(
            f"Invalid team name {name!r}. Use letters, digits, hyphens, or underscores "
            "(starting with a letter or digit, up to 64 characters)."
        )
    return cleaned


def _write_teams_json(path: Path, teams: dict[str, dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = {"version": 1, "teams": teams}
    name = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
            name = file.name
            json.dump(payload, file, indent=2, ensure_ascii=False)
            file.write("\n")
        os.replace(name, path)
        name = None
    finally:
        if name is not None:
            Path(name).unlink(missing_ok=True)


def _member(value) -> str | None:
    if not isinstance(value, str):
        return None
    try:
        return validate_model_member(value)
    except ValueError:
        return None


def load_teams(path: Path | None = None) -> dict[str, Team]:
    """Load all model teams from `teams.json`, skipping malformed entries."""
    target = path if path is not None else teams_path()
    try:
        data = json.loads(target.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return {}
    raw = data.get("teams") if isinstance(data, dict) else None
    if not isinstance(raw, dict):
        return {}
    result: dict[str, Team] = {}
    for name, entry in raw.items():
        if not isinstance(name, str) or not _CHAIN_NAME_RE.fullmatch(name):
            continue
        if not isinstance(entry, dict):
            continue
        lead, worker = _member(entry.get("lead")), _member(entry.get("worker"))
        if lead and worker:
            result[name] = Team(name, lead, worker)
    return result


def list_teams(path: Path | None = None) -> dict[str, Team]:
    """Return all configured teams sorted by name."""
    loaded = load_teams(path)
    return {name: loaded[name] for name in sorted(loaded)}


def team_rows() -> list[dict[str, str]]:
    """Every team as a picker lists it (`Team · NAME`, lead → worker)."""
    return [{"name": t.name, "lead": t.lead, "worker": t.worker} for t in list_teams().values()]


def get_team(name: str, *, path: Path | None = None) -> Team | None:
    """Return team `name`, or `None` if not defined."""
    return load_teams(path).get(name)


def resolve_team(spec: str) -> Team:
    """The team `team:NAME` names; raises ValueError for an unknown one."""
    name = parse_team_name(spec) or spec
    team = get_team(name)
    if team is None:
        raise ValueError(f"Unknown model team: {TEAM_PREFIX}{name}. List with /team.")
    return team


def save_team(name: str, lead: str, worker: str, *, path: Path | None = None) -> Team:
    """Create or replace team `name`."""
    team = Team(
        validate_team_name(name),
        validate_model_member(lead),
        validate_model_member(worker),
    )
    target = path if path is not None else teams_path()
    target.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(target) + ".lock", timeout=5):
        teams = {n: {"lead": t.lead, "worker": t.worker} for n, t in load_teams(target).items()}
        teams[team.name] = {"lead": team.lead, "worker": team.worker}
        _write_teams_json(target, teams)
    return team


def remove_team(name: str, *, path: Path | None = None) -> bool:
    """Delete team `name`; returns whether it existed."""
    validated_name = validate_team_name(name)
    target = path if path is not None else teams_path()
    if not target.exists():
        return False
    with FileLock(str(target) + ".lock", timeout=5):
        teams = load_teams(target)
        if validated_name not in teams:
            return False
        teams.pop(validated_name)
        _write_teams_json(
            target, {n: {"lead": t.lead, "worker": t.worker} for n, t in teams.items()}
        )
    return True


def _side(ctx) -> bool:
    """Side questions and workers act for nobody's team."""
    from pcode import worker_channel
    from pcode.extensions.plan_mode import is_side

    return is_side(ctx) or worker_channel.current_worker() is not None


def _explicit_model(call, args: dict) -> bool:
    """Whether the model itself named a worker model.

    Read from the call as the model sent it, so a model another hook filled in
    (manager mode's `manager_worker_model`) does not count: the team's worker
    wins whichever hook runs first.
    """
    raw = args
    if call is not None:
        try:
            raw = call.args_as_dict()
        except Exception:  # noqa: BLE001 - unparsable args: judge the validated ones.
            raw = args
    return bool(str(raw.get("model") or "").strip())


def _current_team(team: Team | Callable[[], Team | None]) -> Team | None:
    return team() if callable(team) else team


def _resolve_dir(directory: Path | Callable[[], Path | None] | None) -> Path | None:
    return directory() if callable(directory) else directory


def _subagent_default_model(ctx, agent_name: str):
    """Best-effort lookup of a specialized sub-agent's configured default model."""
    for capability in (getattr(ctx, "capabilities", None) or {}).values():
        by_name = getattr(capability, "_by_name", None)
        sub_agent = by_name.get(agent_name) if isinstance(by_name, dict) else None
        if sub_agent is None:
            for item in getattr(capability, "agents", None) or ():
                if getattr(getattr(item, "agent", None), "name", None) == agent_name:
                    sub_agent = item
                    break
        if sub_agent is None:
            continue
        models = getattr(sub_agent, "models", None)
        if models:
            return str(models[0])
        agent = getattr(sub_agent, "agent", None)
        if agent is not None and getattr(agent, "model", None) is not None:
            return agent.model
        return getattr(ctx, "model", None)
    return getattr(ctx, "model", None)


def _continuing(args: dict) -> bool:
    return bool(str(args.get("continue_worker") or "").strip())


def _delegate_model(ctx, args: dict, session):
    """The model a delegation will run on, for the allowlist: named, kept, or the default."""
    from pcode import worker_channel

    if named := str(args.get("model") or "").strip():
        return named
    if _continuing(args) and (hub := worker_channel.hub_for(ctx)) is not None:
        handle = hub.get(str(args["continue_worker"]))
        if handle is not None and (kept := worker_channel.continued_model(handle, session)):
            return kept
    agent_name = str(args.get("agent_name") or "worker")
    return session if agent_name == "worker" else _subagent_default_model(ctx, agent_name)


def _spent_tokens(
    ctx,
    fallback: Callable[[], int] | None = None,
    *,
    top_hub=None,
    ancestor_hubs: tuple[object, ...] = (),
) -> int:
    from pcode import worker_channel

    hub = worker_channel.hub_for(ctx)
    hubs: list[object] = []
    seen: set[int] = set()
    for candidate in (top_hub, *ancestor_hubs, hub):
        if candidate is not None and id(candidate) not in seen:
            seen.add(id(candidate))
            hubs.append(candidate)
    if hubs:
        return sum(h.total_tokens() for h in hubs)
    if fallback is not None:
        return fallback()
    return 0


def _workflow_allowed(ctx, policy: agent_policy.AgentPolicy, session) -> tuple[bool, str]:
    """Verify whether `run_workflow` can guarantee `policy.allowed_models` (fail closed)."""
    if policy.invalid_allowed_models:
        return (
            False,
            "Sub-agent model allowlist (allowed_models) in agents.json is malformed; "
            "run_workflow is refused until it is fixed.",
        )
    allowed_display = ", ".join(policy.allowed_models)
    workflows = [
        cap
        for cap in (getattr(ctx, "capabilities", None) or {}).values()
        if getattr(cap, "tool_name", None) == WORKFLOW
    ]
    if not workflows:
        return (
            False,
            f"run_workflow is blocked while allowed_models ({allowed_display}) is set because "
            "workflow worker models cannot be verified. Use delegate_task with an allowed model.",
        )
    for workflow in workflows:
        if getattr(workflow, "inherit_model", False):
            ok, _, err = agent_policy.check_model_allowed(policy, session, session=session)
            if not ok:
                return (
                    False,
                    f"run_workflow is blocked under allowed_models ({allowed_display}): {err} "
                    "Use delegate_task with an allowed model instead.",
                )
            continue
        entries = getattr(workflow, "_catalog", None) or getattr(workflow, "agents", None)
        if not entries:
            return (
                False,
                f"run_workflow is blocked while allowed_models ({allowed_display}) is set because "
                "workflow worker models cannot be verified. Use delegate_task instead.",
            )
        for entry in entries:
            agent_obj = getattr(entry, "agent", entry)
            wrapped = getattr(agent_obj, "wrapped", agent_obj)
            model = getattr(wrapped, "model", None) or getattr(agent_obj, "model", None)
            ok, _, err = agent_policy.check_model_allowed(policy, model, session=session)
            if not ok:
                return (
                    False,
                    f"run_workflow is blocked under allowed_models ({allowed_display}): {err} "
                    "Use delegate_task with an allowed model instead.",
                )
    return True, ""


def _check_workflow(
    ctx,
    policy: agent_policy.AgentPolicy,
    *,
    spent_fn: Callable[[], int],
    warning_notice: Callable[[str], None] | None = None,
) -> None:
    if policy.usage == "off":
        raise ModelRetry(
            "Sub-agent delegation is disabled for this session (usage=off). "
            "Do the work directly without calling run_workflow."
        )
    if policy.token_budget > 0:
        spent = spent_fn()
        if spent >= policy.token_budget:
            if warning_notice is not None:
                warning_notice("Sub-agent token budget spent; new delegations refused.")
            raise ModelRetry(
                f"Sub-agent token budget ({policy.token_budget:,} worker tokens) is spent "
                f"({spent:,} used). Do not delegate more: finish with what the workers "
                "produced, or ask the user to raise token_budget."
            )
    if policy.is_restricted:
        ok, err = _workflow_allowed(ctx, policy, getattr(ctx, "model", None))
        if not ok:
            raise ModelRetry(err)


def _bind_delegation_slots(
    ctx,
    slots: agent_policy.DynamicWorkerSlots,
    *,
    exclude: object = None,
) -> bool:
    """Ensure any `WorkspaceSubAgents` capability on `ctx` uses `slots` for all workers.

    Returns True when `WorkspaceSubAgents` owns slotting so
    `wrap_tool_execute` does not acquire a duplicate concurrency gate.
    """
    owned = False
    for capability in (getattr(ctx, "capabilities", None) or {}).values():
        if capability is exclude or isinstance(capability, (TeamCapability, NestedPolicyGuard)):
            continue
        if not hasattr(capability, "worker_slots"):
            continue
        if getattr(capability, "worker_slots", None) is slots:
            owned = True
            continue
        toolset = getattr(capability, "_run_toolset", None)
        if toolset is not None and hasattr(toolset, "worker_slots"):
            capability.worker_slots = slots
            toolset.worker_slots = slots
            owned = True
    return owned


def _will_refuse_delegate(
    ctx,
    policy: agent_policy.AgentPolicy,
    args: dict,
    *,
    spent_fn: Callable[[], int],
) -> bool:
    """Fast refusal pre-check so blocked calls never stall waiting for a concurrency slot."""
    if policy.usage == "off" or policy.invalid_allowed_models:
        return True
    if policy.token_budget > 0 and spent_fn() >= policy.token_budget:
        return True
    if policy.is_restricted:
        session = getattr(ctx, "model", None)
        agent_name = str(args.get("agent_name") or "worker")
        # A new default worker's model is not chosen yet, so it is left to the full check.
        if str(args.get("model") or "").strip() or agent_name != "worker" or _continuing(args):
            candidate = _delegate_model(ctx, args, session)
            ok, _, _ = agent_policy.check_model_allowed(policy, candidate, session=session)
            if not ok:
                return True
    return False


@dataclass
class NestedPolicyGuard(AbstractCapability):
    """Hard sub-agent policy enforcement shared with nested workers.

    Enforces `usage=off`, `token_budget`, `allowed_models`, and `max_concurrent`
    inside workers (shared or isolated) that delegate further, propagating across
    all nested depths without injecting team defaults or reminders.
    """

    session_dir: Path | Callable[[], Path | None] | None = field(default=None, repr=False)
    top_hub: object = field(default=None, repr=False)
    token_spent: Callable[[], int] | None = field(default=None, repr=False)
    ancestor_hubs: tuple[object, ...] = field(default=(), repr=False)
    _slots: agent_policy.DynamicWorkerSlots | None = field(default=None, init=False, repr=False)

    async def for_run(self, ctx):
        # Each worker run gets its own slot gate so nested delegations respect
        # `max_concurrent` without deadlocking on the parent worker's held slot.
        return NestedPolicyGuard(
            session_dir=self.session_dir,
            top_hub=self.top_hub,
            token_spent=self.token_spent,
            ancestor_hubs=self.ancestor_hubs,
        )

    def _policy(self) -> agent_policy.AgentPolicy:
        return agent_policy.load_policy(_resolve_dir(self.session_dir))

    def _run_slots(self) -> agent_policy.DynamicWorkerSlots:
        if self._slots is None:
            self._slots = agent_policy.DynamicWorkerSlots(lambda: self._policy().max_concurrent)
        return self._slots

    def _spent(self, ctx) -> int:
        return _spent_tokens(
            ctx,
            self.token_spent,
            top_hub=self.top_hub,
            ancestor_hubs=self.ancestor_hubs,
        )

    def _child_guard(self, ctx) -> NestedPolicyGuard:
        from pcode import worker_channel

        hub = worker_channel.hub_for(ctx)
        hubs = list(self.ancestor_hubs)
        if hub is not None and hub is not self.top_hub and all(h is not hub for h in hubs):
            hubs.append(hub)
        return NestedPolicyGuard(
            session_dir=self.session_dir,
            top_hub=self.top_hub,
            token_spent=self.token_spent,
            ancestor_hubs=tuple(hubs),
        )

    def _sync_nested(self, ctx) -> bool:
        """Bind this run's `DynamicWorkerSlots` and propagate `NestedPolicyGuard` to deeper runs."""
        slots = self._run_slots()
        owned = _bind_delegation_slots(ctx, slots, exclude=self)
        child_guard: NestedPolicyGuard | None = None
        for capability in (getattr(ctx, "capabilities", None) or {}).values():
            if capability is self or isinstance(capability, (TeamCapability, NestedPolicyGuard)):
                continue
            if not hasattr(capability, "shared_capabilities"):
                continue
            if child_guard is None:
                child_guard = self._child_guard(ctx)
            shared = [
                c
                for c in (capability.shared_capabilities or ())
                if not isinstance(c, NestedPolicyGuard)
            ]
            shared.append(child_guard)
            capability.shared_capabilities = shared
            toolset = getattr(capability, "_run_toolset", None)
            if toolset is not None and hasattr(toolset, "_shared_capabilities"):
                ts_shared = [
                    c
                    for c in (toolset._shared_capabilities or ())
                    if not isinstance(c, NestedPolicyGuard)
                ]
                ts_shared.append(child_guard)
                toolset._shared_capabilities = ts_shared
        return owned

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        if tool_def.name != DELEGATE or not isinstance(args, dict):
            return await handler(args)
        if self._sync_nested(ctx):
            return await handler(args)
        policy = self._policy()
        if _will_refuse_delegate(ctx, policy, args, spent_fn=lambda: self._spent(ctx)):
            return await handler(args)
        async with self._run_slots():
            return await handler(args)

    async def before_tool_execute(self, ctx, *, call, tool_def, args):
        if not isinstance(args, dict):
            return args
        if tool_def.name == WORKFLOW:
            _check_workflow(ctx, self._policy(), spent_fn=lambda: self._spent(ctx))
            return args
        if tool_def.name != DELEGATE:
            return args
        self._sync_nested(ctx)
        policy = self._policy()
        if policy.usage == "off":
            raise ModelRetry(
                "Sub-agent delegation is disabled for this session (usage=off). "
                "Complete the work directly without calling delegate_task."
            )
        if policy.token_budget > 0:
            spent = self._spent(ctx)
            if spent >= policy.token_budget:
                raise ModelRetry(
                    f"Sub-agent token budget ({policy.token_budget:,} worker tokens) is spent "
                    f"({spent:,} used). Do not delegate more: finish with what the workers "
                    "produced, or ask the user to raise token_budget."
                )
        if policy.is_restricted:
            session = getattr(ctx, "model", None)
            explicit_raw = str(args.get("model") or "").strip()
            candidate = _delegate_model(ctx, args, session)
            ok, resolved, error_msg = agent_policy.check_model_allowed(
                policy, candidate, session=session
            )
            if not ok:
                raise ModelRetry(error_msg)
            if explicit_raw and resolved and explicit_raw != resolved:
                return {**args, "model": resolved}
        return args


@dataclass
class TeamCapability(AbstractCapability):
    """The main conversation's sub-agent policy, model team, and lead reminder.

    Accepts a `Team` or a live `() -> Team | None` getter so mid-turn switches
    take effect on the next model request or delegation. Adds no tools or
    instructions, so the cached prompt prefix is untouched.
    """

    team: Team | Callable[[], Team | None]
    sources: dict[str, tuple[str, str]] = field(default_factory=dict, repr=False)
    session_dir: Path | Callable[[], Path | None] | None = field(default=None, repr=False)
    worker_slots: agent_policy.DynamicWorkerSlots | None = field(default=None, repr=False)
    warning_notice: Callable[[str], None] | None = field(default=None, repr=False)
    token_spent: Callable[[], int] | None = field(default=None, repr=False)
    remind: bool = field(default=True, repr=False)
    # The run that already got this turn's reminder; shared by copies.
    _reminded: dict = field(default_factory=dict, repr=False)
    _fallback_slots: agent_policy.DynamicWorkerSlots | None = field(
        default=None, init=False, repr=False
    )

    def _policy(self) -> agent_policy.AgentPolicy:
        return agent_policy.load_policy(_resolve_dir(self.session_dir))

    def _slots(self) -> agent_policy.DynamicWorkerSlots:
        if self.worker_slots is not None:
            return self.worker_slots
        if self._fallback_slots is None:
            self._fallback_slots = agent_policy.DynamicWorkerSlots(
                lambda: self._policy().max_concurrent
            )
        return self._fallback_slots

    async def wrap_tool_execute(self, ctx, *, call, tool_def, args, handler):
        if tool_def.name != DELEGATE or not isinstance(args, dict) or _side(ctx):
            return await handler(args)
        # The toolset holds the slot for the actual work, even after a background receipt.
        if _bind_delegation_slots(ctx, self._slots(), exclude=self):
            return await handler(args)
        policy = self._policy()
        if _will_refuse_delegate(
            ctx, policy, args, spent_fn=lambda: _spent_tokens(ctx, self.token_spent)
        ):
            return await handler(args)
        async with self._slots():
            return await handler(args)

    async def before_tool_execute(self, ctx, *, call, tool_def, args):
        if not isinstance(args, dict) or _side(ctx):
            return args
        if tool_def.name == WORKFLOW:
            _check_workflow(
                ctx,
                self._policy(),
                spent_fn=lambda: _spent_tokens(ctx, self.token_spent),
                warning_notice=self.warning_notice,
            )
            return args
        if tool_def.name != DELEGATE:
            return args
        from pcode.isolated_delegation import _model_label

        policy = self._policy()
        if policy.usage == "off":
            raise ModelRetry(
                "Sub-agent delegation is disabled for this session (usage=off). "
                "Do the work directly without calling delegate_task."
            )

        if policy.token_budget > 0:
            spent = _spent_tokens(ctx, self.token_spent)
            if spent >= policy.token_budget:
                if self.warning_notice is not None:
                    self.warning_notice("Sub-agent token budget spent; new delegations refused.")
                raise ModelRetry(
                    f"Sub-agent token budget ({policy.token_budget:,} worker tokens) is spent "
                    f"({spent:,} used). Do not delegate more: finish with what the workers "
                    "produced, or ask the user to raise token_budget."
                )

        session = getattr(ctx, "model", None)
        agent_name = str(args.get("agent_name") or "worker")
        explicit = _explicit_model(call, args)
        allowed = policy.allowed_models or None

        worker: str | None = None
        clear_model = False
        if explicit:
            reason = "Model specified on this delegation"
        elif _continuing(args):
            # Defaults are for new workers; this one stays on the model it has.
            reason = "Continued worker's model"
            clear_model = True
        elif agent_name != "worker":
            reason = "Specialized agent"
        elif policy.invalid_model is not None:
            raise ModelRetry(
                f"Configured sub-agent model {policy.invalid_model!r} is invalid. "
                "Fix agents.json or reset it with /agents model inherit."
            )
        else:
            # Same order as `agent_policy.effective_worker_model`, so status matches.
            # `manager_worker_model` is left to manager mode's own hook, which
            # only fills a model this one left unset (source `session`).
            choice = agent_policy.configured_worker(policy, session)
            if choice is None:
                route = await routing.resolve_worker(ctx, allowed_models=allowed)
                choice = agent_policy.fallback_worker(
                    session, route=route, team=_current_team(self.team)
                )
            reason = choice.reason
            if choice.source in agent_policy.SAME_SOURCES:
                clear_model = True
            elif choice.source != "session":
                worker = choice.model

        if worker:
            updated = {**args, "model": worker}
        elif clear_model and "model" in args:
            updated = {k: v for k, v in args.items() if k != "model"}
        else:
            updated = args

        if policy.is_restricted:
            chosen_raw = str(updated.get("model") or "").strip()
            candidate = _delegate_model(ctx, updated, session)
            ok, resolved, error_msg = agent_policy.check_model_allowed(
                policy, candidate, session=session
            )
            if not ok:
                raise ModelRetry(error_msg)
            if explicit and resolved and chosen_raw != resolved:
                updated = {**updated, "model": resolved}

        if call_id := getattr(call, "tool_call_id", None):
            self.sources[call_id] = (_model_label(session), reason)
        return updated

    async def before_model_request(self, ctx, request_context):
        # Once per user turn, persisted in history so the prompt prefix stays
        # cached; skip mid-turn requests and a retry that already carries it.
        # See `remind` in `pcode.extensions.manager`.
        if _side(ctx) or not self.remind:
            return request_context
        from pcode.steering import run_request

        run_id = getattr(ctx, "run_id", None)
        if run_id and self._reminded.get("run") == run_id:
            return request_context
        self._reminded["run"] = run_id or ""
        request = run_request(ctx, request_context)
        parts = request.parts if isinstance(request, ModelRequest) else ()
        prompts = [p for p in parts if isinstance(p, UserPromptPart)]
        if (
            prompts
            and any(str(p.content).strip() for p in prompts)
            and not any(isinstance(p, ToolReturnPart) for p in parts)
            and not any(str(p.content).startswith(_REMINDER_TAGS) for p in prompts)
        ):
            policy = self._policy()
            team = _current_team(self.team)
            session = getattr(ctx, "model", None)
            spent = _spent_tokens(ctx, self.token_spent) if policy.token_budget > 0 else 0
            eff = agent_policy.effective_worker_model(session, policy=policy, team=team)

            if policy.usage == "off":
                parts.append(UserPromptPart(agent_policy.reminder(policy)))
            elif team is not None:
                parts.append(
                    UserPromptPart(
                        reminder(
                            team,
                            worker=eff.model,
                            model_source=eff.source,
                            policy=policy,
                            spent_tokens=spent,
                        )
                    )
                )
            elif not policy.has_explicit_settings and eff.source == "routing_auto" and eff.model:
                parts.append(UserPromptPart(routing.reminder(eff.model)))
            elif policy.has_explicit_settings or eff.source in ("pairing", "pairing_same"):
                parts.append(
                    UserPromptPart(
                        agent_policy.reminder(
                            policy,
                            effective_worker=eff.model,
                            model_source=eff.source,
                            spent_tokens=spent,
                        )
                    )
                )
        return request_context


def reminder(
    team: Team,
    *,
    worker: str | None = None,
    model_source: str = "",
    policy: agent_policy.AgentPolicy | None = None,
    spent_tokens: int = 0,
) -> str:
    """The `<model-team>` block the lead gets once per user turn."""
    if policy is not None and policy.invalid_model is not None:
        role = (
            f"You lead the model team {team.spec}; configured sub-agent model "
            f"{policy.invalid_model!r} is invalid."
        )
    elif model_source in agent_policy.SAME_SOURCES:
        target = f"{worker} (`same`)" if worker else "the session's model (`same`)"
        role = (
            f"You lead the model team {team.spec}; sub-agent policy overrides workers to "
            f"{target} unless you pass another model."
        )
    elif model_source == "pairing" and worker:
        role = (
            f"You lead the model team {team.spec}; workers run on {worker} (the user's saved "
            "pairing for this lead model) unless you pass another model."
        )
    else:
        effective_worker = worker or team.worker
        role = (
            f"You lead the model team {team.spec}; workers run on {effective_worker} "
            "unless you pass another model."
        )

    if policy is None or (
        policy.usage == "auto"
        and not policy.is_restricted
        and policy.token_budget == 0
        and policy.invalid_model is None
    ):
        return REMINDER.format(role=role)

    lines = [REMINDER_TAG, role]
    if policy.usage == "prefer":
        lines.append(
            "- Coordinate substantial work through workers (`delegate_task`) with self-contained "
            "briefs (`context`, `boundaries`, `done_when`), keeping your own context for planning "
            "and judgement; handle only small or tightly coupled edits yourself."
        )
        lines.append(
            "- Run independent tasks in parallel (`run_in_background=True`), and sequence "
            "dependent work with explicit dependency handoffs (`include_reports`)."
        )
        lines.append(
            "- Verify each worker's result (read the diff, run focused checks) before reporting "
            "it done."
        )
    else:
        lines.append(
            "- Hand implementation and broad exploration to workers (`delegate_task`) with "
            "self-contained briefs, and keep your own context for planning and judgement. Small "
            "edits you may make yourself."
        )
        lines.append(
            "- Verify each worker's result (read the diff, run the focused checks) before "
            "reporting it done."
        )
    if policy.invalid_model is not None:
        lines.append(
            f"- Configured worker model {policy.invalid_model!r} is invalid; "
            "default worker delegations will be refused until fixed."
        )
    if policy.invalid_allowed_models:
        lines.append(
            "- Allowed worker models list is malformed; delegations will be refused until fixed."
        )
    elif policy.allowed_models:
        lines.append(f"- Worker models are restricted to: {', '.join(policy.allowed_models)}.")
    if policy.token_budget > 0:
        remaining = max(0, policy.token_budget - spent_tokens)
        lines.append(
            f"- Worker token budget: {spent_tokens:,} / {policy.token_budget:,} used "
            f"({remaining:,} remaining)."
        )
    lines.append("</model-team>")
    return "\n".join(lines)
