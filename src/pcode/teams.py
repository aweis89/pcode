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
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

from filelock import FileLock
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import ModelRequest, ToolReturnPart, UserPromptPart

from pcode.fallback_chains import _CHAIN_NAME_RE, validate_model_member
from pcode.preferences import config_dir

TEAM_PREFIX = "team:"
DELEGATE = "delegate_task"
REMINDER_TAG = "<model-team>"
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


def _implementation_worker(ctx) -> tuple[str, str] | None:
    """Read the app's live overlay, never baking it into a session or team.

    The app owns quota sampling. Never reuse a different profile's decision or
    keep routing on an old snapshot after the app stops refreshing it.
    """
    from pcode.models import session_provider
    from pcode.profiles import active_profile_id

    try:
        policy = json.loads((config_dir() / "implementation-routing.json").read_text())
        if not isinstance(policy, dict) or not isinstance(models := policy.get("models"), list):
            return None
        now = time.time()
        match policy.get("mode"):
            case "manual" if models:
                expiry = policy.get("expires_at")
                if expiry is not None and not now < float(expiry):
                    return None
                worker = models[0]
            case "auto":
                model = getattr(ctx, "model", None)
                provider = session_provider(model)
                snapshot = policy["profiles"][active_profile_id().lower()]
                if not provider or not 0 <= now - float(snapshot["updated_at"]) < 900:
                    return None
                routes = snapshot["routes"]
                if provider == "antigravity" and provider not in routes:
                    name = str(getattr(model, "model_name", model)).lower()
                    family = "claude" if "claude" in name or "gpt" in name else "gemini"
                    provider = f"antigravity:{family}"
                worker = routes[provider]
            case _:
                return None
        if isinstance(worker, str) and worker in models:
            return validate_model_member(worker), policy["mode"]
    except OSError, ValueError, TypeError, KeyError, OverflowError:
        # A missing or malformed optional setting must not break a turn.
        pass
    return None


def _current_team(team: Team | Callable[[], Team | None]) -> Team | None:
    return team() if callable(team) else team


@dataclass
class TeamCapability(AbstractCapability):
    """The main conversation's team: default worker model and the lead's reminder.

    Accepts a `Team` or a live `() -> Team | None` getter so mid-turn switches
    take effect on the next model request or delegation. Adds no tools or
    instructions, so the cached prompt prefix is untouched.
    """

    team: Team | Callable[[], Team | None]
    sources: dict[str, tuple[str, str]] = field(default_factory=dict, repr=False)
    # The run that already got this turn's reminder; shared by copies.
    _reminded: dict = field(default_factory=dict, repr=False)

    async def before_tool_execute(self, ctx, *, call, tool_def, args):
        if tool_def.name != DELEGATE or not isinstance(args, dict) or _side(ctx):
            return args
        from pcode.isolated_delegation import _model_label

        worker = None
        if _explicit_model(call, args):
            reason = "Model specified on this delegation"
        elif str(args.get("agent_name") or "worker") != "worker":
            reason = "Specialized agent"
        elif route := _implementation_worker(ctx):
            worker, mode = route
            reason = "Automatic routing" if mode == "auto" else "Manual routing"
        elif team := _current_team(self.team):
            worker = team.worker
            reason = f"Model team: {team.name}"
        else:
            reason = "Default worker model"
        if call_id := getattr(call, "tool_call_id", None):
            self.sources[call_id] = (_model_label(getattr(ctx, "model", None)), reason)
        return {**args, "model": worker} if worker else args

    async def before_model_request(self, ctx, request_context):
        # Once per user turn, persisted in history so the prompt prefix stays
        # cached; skip mid-turn requests and a retry that already carries it.
        # See `remind` in `pcode.extensions.manager`.
        if _side(ctx):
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
            and not any(isinstance(p, ToolReturnPart) for p in parts)
            and not any(str(p.content).startswith(REMINDER_TAG) for p in prompts)
        ):
            if route := _implementation_worker(ctx):
                worker, _ = route
                role = (
                    f"Global implementation routing currently defaults to {worker}. "
                    "The policy is checked at each delegation; omit `model` unless the user "
                    "requests a specific model."
                )
                parts.append(UserPromptPart(REMINDER.format(role=role)))
            elif team := _current_team(self.team):
                parts.append(UserPromptPart(reminder(team)))
        return request_context


def reminder(team: Team) -> str:
    """The `<model-team>` block the lead gets once per user turn."""
    return REMINDER.format(
        role=f"You lead the model team {team.spec}; workers run on {team.worker} "
        "unless you pass another model."
    )
