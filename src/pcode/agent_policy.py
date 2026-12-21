"""Sub-agent runtime policy: global and session JSON, model enforcement, budgets, and lead guidance.

Global defaults live in `<config_dir>/agents.json` (honoring `PCODE_CONFIG_DIR`
and `XDG_CONFIG_HOME`); per-session overrides live in `<session_dir>/agents.json`.

Schema (optional `"version": 1`; all policy keys are optional and inherit from
the layer below when omitted or null)::

    {
        "version": 1,
        "usage": "off" | "auto" | "prefer",
        "model": "same" | "auto" | "<model spec>",
        "max_concurrent": 10,
        "token_budget": 0,
        "allowed_models": ["provider:model", ...],
        "workers": {"<lead spec>": "<worker spec>", ...},   # global file only
        "worker_efforts": {"<lead spec>": "low", ...},       # global file only
        "teams_migrated": true                             # global file only
    }

Defaults when unset:
- `usage`: `"auto"`
- `model`: `"same"` (`"auto"` is accepted for backward compatibility and means
  "no explicit choice at this layer")
- `workers`: `{}` (per-lead worker pairings; malformed entries are dropped)
- `worker_efforts`: `{}` (per-lead effort for its default workers, one of
  `WORKER_EFFORTS`; unset or `"default"` means the worker model's own /effort,
  and an explicit `"default"` stops another provider's entry for the same model
  from matching, as a `lead -> lead` pairing does). It belongs to the lead and
  follows whatever its workers are paired with, applying only while a worker runs
  on that model (or on the lead, for "same as lead"), never on a chain.

A default worker (no explicit `model` on `delegate_task`) resolves in this order
(`configured_worker` for steps 1-3, `fallback_worker` for step 4), the same for
`/agents status` (`effective_worker_model`) and at runtime (`TeamCapability`):

1. session `model`: a spec, or `same` for the session's model;
2. the pairing `workers[<lead spec>]` (exact spec, else same model name under
   another provider); a pairing back to the lead itself acts like `same`;
3. global `model` when it is a spec, or an explicit `same` (the session's model);
4. quota spill from `implementation-routing.json` (`mode: auto`), else the
   legacy team worker, `manager_worker_model`, then the session's model. Only
   an unset (or `auto`) global `model` reaches this step.

Other defaults:
- `max_concurrent`: `10` (`0` is unlimited; preserves legacy `worker_concurrency`
  preference if explicitly saved and `max_concurrent` is unset in `agents.json`)
- `token_budget`: `0` (`0` is unlimited)
- `allowed_models`: `()` (optional hard restriction on exact worker model specs;
  when set, applies to defaults and explicit overrides alike and fails closed on
  unresolved models)

Kept free of top-level `pydantic_ai` imports so CLI startup paths can load and
format policy status without importing the agent stack.
"""

from __future__ import annotations

import asyncio
import json
import logging
import math
import os
import tempfile
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from filelock import FileLock, Timeout

from pcode.preferences import config_dir, load_preferences

logger = logging.getLogger(__name__)

AGENTS_FILENAME = "agents.json"
SUPPORTED_VERSION = 1

USAGE_VALUES = ("off", "auto", "prefer")
MODEL_MODES = ("same", "auto")
POLICY_KEYS = ("usage", "model", "max_concurrent", "token_budget", "allowed_models")
# Global-only keys kept verbatim whenever pcode rewrites `agents.json`.
EXTRA_KEYS = ("workers", "worker_efforts", "teams_migrated")
# `worker_efforts` values: `/effort` levels a worker can be pinned to (unset is "default").
WORKER_EFFORTS = ("low", "medium", "high", "xhigh")

DEFAULT_USAGE = "auto"
DEFAULT_MODEL = "same"
DEFAULT_MAX_CONCURRENT = 10
DEFAULT_TOKEN_BUDGET = 0

REMINDER_TAG = "<sub-agents>"

# Last warned `st_mtime_ns` per (policy path, problem) so each problem warns once per rewrite.
_warned_mtimes: dict[tuple[Path, str], int] = {}
# `(teams.json, its st_mtime_ns, agents.json)` already checked for team migration.
_migration_checked: set[tuple[Path, int, Path]] = set()


def clear_caches() -> None:
    """Reset warning-dedupe and migration state (primarily for tests)."""
    _warned_mtimes.clear()
    _migration_checked.clear()


def _warn_once(path: Path, mtime_ns: int, message: str, *args) -> None:
    key = (path, message)
    if _warned_mtimes.get(key) == mtime_ns:
        return
    _warned_mtimes[key] = mtime_ns
    logger.warning(message, *args)


def global_policy_path() -> Path:
    """Path to the user's global sub-agent policy file."""
    return config_dir() / AGENTS_FILENAME


def session_policy_path(directory: Path) -> Path:
    """Path to a saved session's sub-agent policy override file."""
    return Path(directory) / AGENTS_FILENAME


@dataclass(frozen=True)
class AgentPolicy:
    """Effective sub-agent policy merged across session, global, legacy, and defaults."""

    usage: str = DEFAULT_USAGE
    model: str = DEFAULT_MODEL
    max_concurrent: int = DEFAULT_MAX_CONCURRENT
    token_budget: int = DEFAULT_TOKEN_BUDGET
    allowed_models: tuple[str, ...] = ()
    # Per-lead worker pairings (`lead spec -> worker spec`), from the global file only.
    workers: Mapping[str, str] = field(default_factory=dict)
    # Per-lead effort for its default workers (`lead spec -> effort`), global file only.
    worker_efforts: Mapping[str, str] = field(default_factory=dict)
    sources: Mapping[str, str] = field(
        default_factory=lambda: {
            "usage": "default",
            "model": "default",
            "max_concurrent": "default",
            "token_budget": "default",
            "allowed_models": "default",
            "workers": "default",
        }
    )
    # Preserved when a hand-edited JSON file holds a malformed model or restriction
    # so delegation fails closed instead of silently widening permissions.
    invalid_model: str | None = None
    invalid_allowed_models: bool = False

    @property
    def has_explicit_settings(self) -> bool:
        """Whether any policy key came from global or session `agents.json`.

        Pairings don't count: one only matters for its own lead (see `pairing_for`).
        """
        return any(
            source in ("global", "session")
            for key, source in self.sources.items()
            if key != "workers"
        )

    @property
    def is_restricted(self) -> bool:
        """Whether a hard worker-model allowlist (or malformed one) is in force."""
        return bool(self.allowed_models) or self.invalid_allowed_models


@dataclass(frozen=True)
class EffectiveWorkerModel:
    """What model a default built-in worker delegation will use right now, and why."""

    model: str | None
    source: str
    reason: str
    allowed: bool = True
    blocked_reason: str = ""
    policy: AgentPolicy = field(default_factory=AgentPolicy)


def _validate_model_spec(value: str) -> str:
    """Validate one exact worker model spec via `fallback_chains.validate_model_member`."""
    from pcode.fallback_chains import validate_model_member

    return validate_model_member(value)


def _parse_non_negative_int(value: Any, key: str, *, allow_suffix: bool = False) -> int:
    if isinstance(value, bool):
        raise ValueError(f"{key} must be a non-negative integer, not {value!r}.")
    if isinstance(value, int):
        if value < 0:
            raise ValueError(f"{key} must be 0 or greater, got {value}.")
        return value
    if isinstance(value, str):
        cleaned = value.strip().lower().replace("_", "").replace(",", "")
        if not cleaned:
            raise ValueError(f"{key} cannot be empty.")
        scale = 1
        if allow_suffix and cleaned[-1:] in ("k", "m"):
            scale = 1_000 if cleaned[-1] == "k" else 1_000_000
            cleaned = cleaned[:-1]
            if not cleaned:
                raise ValueError(f"{key} must be a non-negative number, not {value!r}.")
        if scale == 1:
            if not (cleaned.isascii() and cleaned.isdecimal()):
                raise ValueError(f"{key} must be a non-negative integer, not {value!r}.")
            return int(cleaned)
        try:
            number = float(cleaned)
        except ValueError, OverflowError:
            raise ValueError(f"{key} must be a non-negative number, not {value!r}.") from None
        if not math.isfinite(number) or number < 0:
            raise ValueError(f"{key} must be 0 or greater, got {value!r}.")
        return int(number * scale)
    raise ValueError(f"{key} must be a non-negative integer, not {value!r}.")


def validate_policy_value(key: str, value: Any) -> Any:
    """Validate and normalize one policy key/value for saving to `agents.json`."""
    if key not in POLICY_KEYS:
        allowed = ", ".join(POLICY_KEYS)
        raise ValueError(f"Unknown sub-agent policy key {key!r}. Expected one of: {allowed}.")
    if key == "usage":
        if not isinstance(value, str):
            raise ValueError(f"usage must be one of {', '.join(USAGE_VALUES)}.")
        cleaned = value.strip().lower()
        if cleaned not in USAGE_VALUES:
            raise ValueError(
                f"Invalid usage {value!r}. Expected one of: {', '.join(USAGE_VALUES)}."
            )
        return cleaned
    if key == "model":
        if not isinstance(value, str):
            raise ValueError("model must be 'same', 'auto', or a model spec (PROVIDER:MODEL).")
        cleaned = value.strip()
        lowered = cleaned.lower()
        if lowered in MODEL_MODES:
            return lowered
        return _validate_model_spec(cleaned)
    if key == "max_concurrent":
        return _parse_non_negative_int(value, key, allow_suffix=False)
    if key == "token_budget":
        return _parse_non_negative_int(value, key, allow_suffix=True)
    # allowed_models
    if isinstance(value, str):
        raw_items = [item for part in value.split(",") for item in part.split() if item.strip()]
    elif isinstance(value, Sequence) and not isinstance(value, (bytes, bytearray)):
        raw_items = list(value)
    else:
        raise ValueError("allowed_models must be a list of exact model specs.")
    validated: list[str] = []
    seen: set[str] = set()
    for item in raw_items:
        if not isinstance(item, str):
            raise ValueError(f"allowed_models entries must be strings, got {item!r}.")
        spec = _validate_model_spec(item)
        if spec not in seen:
            seen.add(spec)
            validated.append(spec)
    return validated


def _read_raw_layer(path: Path) -> tuple[dict[str, Any], int] | None:
    try:
        mtime_ns = path.stat().st_mtime_ns
    except FileNotFoundError:
        return None
    except OSError as error:
        _warn_once(path, -1, "Could not stat sub-agent policy %s: %s", path, error)
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        _warn_once(path, mtime_ns, "Malformed sub-agent policy %s: %s", path, error)
        return None
    if not isinstance(data, dict):
        _warn_once(path, mtime_ns, "Malformed sub-agent policy %s: expected a JSON object", path)
        return None
    if "version" in data:
        version = data["version"]
        if type(version) is not int or version != SUPPORTED_VERSION:
            _warn_once(
                path,
                mtime_ns,
                "Ignoring sub-agent policy %s: unsupported version %r",
                path,
                version,
            )
            return None
    return data, mtime_ns


def _parse_layer(path: Path) -> dict[str, Any]:
    """Parse one `agents.json` file into validated present keys plus fail-closed markers."""
    loaded = _read_raw_layer(path)
    if loaded is None:
        return {}
    data, mtime_ns = loaded
    parsed: dict[str, Any] = {}

    if (raw_usage := data.get("usage")) is not None:
        if isinstance(raw_usage, str) and raw_usage.strip().lower() in USAGE_VALUES:
            parsed["usage"] = raw_usage.strip().lower()
        else:
            _warn_once(path, mtime_ns, "Ignoring invalid usage %r in %s", raw_usage, path)

    if (raw_model := data.get("model")) is not None:
        if isinstance(raw_model, str):
            cleaned = raw_model.strip()
            lowered = cleaned.lower()
            if lowered in MODEL_MODES:
                parsed["model"] = lowered
                parsed["_invalid_model"] = None
            else:
                try:
                    parsed["model"] = _validate_model_spec(cleaned)
                    parsed["_invalid_model"] = None
                except ValueError as error:
                    _warn_once(
                        path,
                        mtime_ns,
                        "Malformed model %r in %s (%s); failing closed",
                        raw_model,
                        path,
                        error,
                    )
                    parsed["model"] = cleaned
                    parsed["_invalid_model"] = cleaned or repr(raw_model)
        else:
            _warn_once(
                path,
                mtime_ns,
                "Malformed model %r in %s; failing closed",
                raw_model,
                path,
            )
            parsed["model"] = str(raw_model)
            parsed["_invalid_model"] = repr(raw_model)

    if (raw_conc := data.get("max_concurrent")) is not None:
        try:
            parsed["max_concurrent"] = _parse_non_negative_int(raw_conc, "max_concurrent")
        except ValueError as error:
            _warn_once(path, mtime_ns, "Ignoring invalid max_concurrent in %s: %s", path, error)

    if (raw_budget := data.get("token_budget")) is not None:
        try:
            parsed["token_budget"] = _parse_non_negative_int(
                raw_budget, "token_budget", allow_suffix=True
            )
        except ValueError as error:
            _warn_once(path, mtime_ns, "Ignoring invalid token_budget in %s: %s", path, error)

    if "allowed_models" in data and data["allowed_models"] is not None:
        raw_allowed = data["allowed_models"]
        if isinstance(raw_allowed, list):
            specs: list[str] = []
            seen: set[str] = set()
            invalid = False
            for item in raw_allowed:
                if not isinstance(item, str) or not item.strip():
                    _warn_once(
                        path,
                        mtime_ns,
                        "Malformed allowed_models entry %r in %s; failing closed",
                        item,
                        path,
                    )
                    invalid = True
                    continue
                cleaned_item = item.strip()
                try:
                    spec = _validate_model_spec(cleaned_item)
                except ValueError as error:
                    _warn_once(
                        path,
                        mtime_ns,
                        "Malformed allowed_models entry %r in %s (%s); failing closed",
                        item,
                        path,
                        error,
                    )
                    invalid = True
                    spec = cleaned_item
                if spec not in seen:
                    seen.add(spec)
                    specs.append(spec)
            parsed["allowed_models"] = tuple(specs)
            parsed["_invalid_allowed_models"] = invalid
        else:
            _warn_once(
                path,
                mtime_ns,
                "Malformed allowed_models %r in %s (expected list); failing closed",
                raw_allowed,
                path,
            )
            parsed["allowed_models"] = ()
            parsed["_invalid_allowed_models"] = True

    if (raw_workers := data.get("workers")) is not None:
        parsed["workers"] = _parse_workers(raw_workers, path, mtime_ns)
    if (raw_efforts := data.get("worker_efforts")) is not None:
        parsed["worker_efforts"] = _parse_worker_efforts(raw_efforts, path, mtime_ns)
    parsed["_teams_migrated"] = data.get("teams_migrated") is True

    return parsed


def _parse_workers(raw: Any, path: Path, mtime_ns: int) -> dict[str, str]:
    """Valid `lead -> worker` pairings; malformed entries are dropped, never fail closed."""
    if not isinstance(raw, dict):
        _warn_once(path, mtime_ns, "Ignoring malformed workers %r in %s", raw, path)
        return {}
    pairs: dict[str, str] = {}
    for lead, worker in raw.items():
        try:
            if not isinstance(lead, str) or not isinstance(worker, str):
                raise ValueError("lead and worker must be strings")
            pairs[_validate_model_spec(lead)] = _validate_model_spec(worker)
        except ValueError as error:
            _warn_once(
                path,
                mtime_ns,
                "Ignoring malformed worker pairing %r -> %r in %s (%s)",
                lead,
                worker,
                path,
                error,
            )
    return pairs


def _parse_worker_efforts(raw: Any, path: Path, mtime_ns: int) -> dict[str, str]:
    """Valid `lead -> effort` entries; malformed ones are dropped, never fail closed."""
    if not isinstance(raw, dict):
        _warn_once(path, mtime_ns, "Ignoring malformed worker_efforts %r in %s", raw, path)
        return {}
    efforts: dict[str, str] = {}
    for lead, effort in raw.items():
        try:
            if not isinstance(lead, str) or effort not in (*WORKER_EFFORTS, "default"):
                raise ValueError(f"effort must be one of {', '.join(WORKER_EFFORTS)}")
            efforts[_validate_model_spec(lead)] = effort
        except ValueError as error:
            _warn_once(
                path,
                mtime_ns,
                "Ignoring malformed worker effort %r -> %r in %s (%s)",
                lead,
                effort,
                path,
                error,
            )
    return efforts


def _legacy_max_concurrent() -> int | None:
    """Return explicitly saved legacy `worker_concurrency`, or None when unset."""
    prefs = load_preferences()
    if "worker_concurrency" not in prefs:
        return None
    try:
        return _parse_non_negative_int(prefs["worker_concurrency"], "worker_concurrency")
    except ValueError:
        return None


def load_policy(directory: Path | None = None) -> AgentPolicy:
    """Load merged sub-agent policy: session overrides > global > legacy > defaults.

    Pairings (`workers`) come from the global file only. A session `model` of
    `auto` is no choice at that layer, so the global `model` shows through.
    """
    global_path = global_policy_path()
    global_layer = _parse_layer(global_path)
    if not global_layer.get("_teams_migrated") and _migrate_teams():
        global_layer = _parse_layer(global_path)
    session_layer = _parse_layer(session_policy_path(directory)) if directory is not None else {}

    sources: dict[str, str] = {}

    def pick(key: str, default: Any) -> Any:
        if key in session_layer:
            sources[key] = "session"
            return session_layer[key]
        if key in global_layer:
            sources[key] = "global"
            return global_layer[key]
        sources[key] = "default"
        return default

    usage = pick("usage", DEFAULT_USAGE)
    model_layer = (
        session_layer
        if "model" in session_layer
        and (session_layer["model"] != "auto" or "model" not in global_layer)
        else global_layer
        if "model" in global_layer
        else None
    )
    if model_layer is None:
        model = DEFAULT_MODEL
        sources["model"] = "default"
    else:
        model = model_layer["model"]
        sources["model"] = "session" if model_layer is session_layer else "global"
    workers = dict(global_layer.get("workers") or {})
    sources["workers"] = "global" if "workers" in global_layer else "default"
    worker_efforts = dict(global_layer.get("worker_efforts") or {})
    if "max_concurrent" in session_layer:
        max_concurrent = session_layer["max_concurrent"]
        sources["max_concurrent"] = "session"
    elif "max_concurrent" in global_layer:
        max_concurrent = global_layer["max_concurrent"]
        sources["max_concurrent"] = "global"
    elif (legacy_conc := _legacy_max_concurrent()) is not None:
        max_concurrent = legacy_conc
        sources["max_concurrent"] = "legacy"
    else:
        max_concurrent = DEFAULT_MAX_CONCURRENT
        sources["max_concurrent"] = "default"

    token_budget = pick("token_budget", DEFAULT_TOKEN_BUDGET)
    allowed_models = pick("allowed_models", ())

    invalid_model = model_layer.get("_invalid_model") if model_layer is not None else None
    invalid_allowed = bool(
        session_layer.get("_invalid_allowed_models")
        if "allowed_models" in session_layer
        else global_layer.get("_invalid_allowed_models")
        if "allowed_models" in global_layer
        else False
    )

    return AgentPolicy(
        usage=usage,
        model=model,
        max_concurrent=max_concurrent,
        token_budget=token_budget,
        allowed_models=allowed_models,
        workers=workers,
        worker_efforts=worker_efforts,
        sources=sources,
        invalid_model=invalid_model,
        invalid_allowed_models=invalid_allowed,
    )


def _read_for_update(path: Path) -> dict[str, Any]:
    """The whole raw object in `path` (unknown keys included), refusing to clobber a
    file we can't read. Callers edit only the keys they own and write it all back."""
    loaded = _read_raw_layer(path)
    if loaded is None and path.exists():
        raise ValueError(f"{path} is malformed or unsupported; fix or remove it first.")
    return dict(loaded[0]) if loaded is not None else {}


def _write_policy_json(path: Path, values: dict[str, Any]) -> None:
    """Write `values` back, keeping unknown keys verbatim; a pcode key that is None or
    an empty `workers` map is dropped, and a file left with no keys is removed."""
    payload: dict[str, Any] = {"version": SUPPORTED_VERSION}
    for key, value in values.items():
        if key == "version":
            continue
        if key in (*POLICY_KEYS, *EXTRA_KEYS) and (value is None or value == {}):
            continue
        payload[key] = value
    if len(payload) == 1:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_name: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=path.parent, delete=False
        ) as file:
            tmp_name = file.name
            json.dump(payload, file, indent=2, ensure_ascii=False)
            file.write("\n")
        os.replace(tmp_name, path)
        tmp_name = None
    finally:
        if tmp_name is not None:
            Path(tmp_name).unlink(missing_ok=True)


def _update_layer(path: Path, key: str, value: Any | None) -> None:
    if key not in POLICY_KEYS:
        allowed = ", ".join(POLICY_KEYS)
        raise ValueError(f"Unknown sub-agent policy key {key!r}. Expected one of: {allowed}.")
    normalized = None if value is None else validate_policy_value(key, value)
    if normalized is None and not path.exists():
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(path) + ".lock", timeout=5):
        current = _read_for_update(path)
        if normalized is None:
            current.pop(key, None)
        else:
            current[key] = normalized
        _write_policy_json(path, current)


def set_session(directory: Path, key: str, value: Any | None) -> AgentPolicy:
    """Set or clear (`value=None`) one session override in `<directory>/agents.json`."""
    target = session_policy_path(directory)
    _update_layer(target, key, value)
    return load_policy(directory)


def set_global(key: str, value: Any | None) -> AgentPolicy:
    """Set or clear (`value=None`) one global default in `<config_dir>/agents.json`."""
    target = global_policy_path()
    _update_layer(target, key, value)
    return load_policy(None)


# --- Lead -> worker pairings ---


def _model_name(spec: str) -> str | None:
    """`spec` without its provider, or None for a chain (matched exactly only)."""
    from pcode.fallback_chains import is_chain_spec

    if is_chain_spec(spec):
        return None
    name = spec.partition(":")[2]
    return name or None


def _match_pairing(workers: Mapping[str, Any], lead_spec: str | None) -> str | None:
    """The `workers` key that applies to `lead_spec`: exact, else same model name."""
    if not lead_spec:
        return None
    if lead_spec in workers:
        return lead_spec
    name = _model_name(lead_spec)
    if name is None:
        return None
    for key in sorted(k for k in workers if isinstance(k, str)):
        if _model_name(key) == name:
            return key
    return None


def pairing_key(lead: Any, *, policy: AgentPolicy | None = None) -> str | None:
    """The pairing key that applies to `lead` (a spec or model object), or None."""
    workers = (policy if policy is not None else load_policy(None)).workers
    return _match_pairing(workers, resolve_model_spec(lead))


def pairing_for(lead: Any, *, policy: AgentPolicy | None = None) -> str | None:
    """The saved worker for `lead` (a spec or model object), or None without a pairing."""
    resolved = policy if policy is not None else load_policy(None)
    key = pairing_key(lead, policy=resolved)
    return resolved.workers[key] if key is not None else None


def worker_effort(
    lead: Any, worker: str | None, *, policy: AgentPolicy | None = None
) -> str | None:
    """The saved effort for a default worker of `lead` running on `worker`, or None.

    `worker` is the spec the worker runs on, None for the lead itself. The lead's
    `worker_efforts` entry (matched like a pairing) applies only while that is the
    paired worker, or the lead when it has no pairing or is paired with itself.
    """
    resolved = policy if policy is not None else load_policy(None)
    lead_spec = resolve_model_spec(lead)
    if (key := _match_pairing(resolved.worker_efforts, lead_spec)) is None:
        return None
    effort = resolved.worker_efforts[key]
    paired = pairing_for(lead_spec, policy=resolved) or lead_spec
    runs_on = worker or lead_spec
    if runs_on != paired or effort == "default":
        return None
    from pcode.fallback_chains import is_chain_spec

    # A chain's members each have their own effort; /effort can't set one on the chain.
    return None if is_chain_spec(runs_on) else effort


def set_pairing(lead: str, worker: str | None) -> AgentPolicy:
    """Pair `lead` with `worker` in global `agents.json`, or remove its pairing (`None`).

    Removing (or pairing a lead with itself) drops only the exact `lead` key; when
    another provider's entry for the same model would still match, it writes an
    explicit `lead -> lead` instead, so "same as lead" wins for this lead without
    touching the other provider's pairing (the app's `setPairing` does the same).
    """
    lead_spec = _validate_model_spec(lead)
    worker_spec = None if worker is None else _validate_model_spec(worker)
    if worker_spec == lead_spec:
        worker_spec = None
    path = global_policy_path()
    if worker_spec is None and not path.exists():
        return load_policy(None)
    path.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(path) + ".lock", timeout=5):
        current = _read_for_update(path)
        raw_workers = current.get("workers")
        workers = dict(raw_workers) if isinstance(raw_workers, dict) else {}
        workers.pop(lead_spec, None)
        if worker_spec is not None:
            workers[lead_spec] = worker_spec
        else:
            valid = _parse_workers(workers, path, -1)
            if (key := _match_pairing(valid, lead_spec)) is not None and valid[key] != lead_spec:
                workers[lead_spec] = lead_spec
        current["workers"] = workers
        _write_policy_json(path, current)
    return load_policy(None)


def _migrate_teams() -> bool:
    """Pair each saved team's lead with its worker once; whether `agents.json` changed.

    Leads that already have a pairing keep it, and a global `model` spec means the
    user already picked one worker for every lead, so no pairings are added then.
    Records `teams_migrated` (even with no teams) so it runs once. Never raises: an
    unreadable or unwritable config is skipped.
    """
    try:
        from pcode.teams import load_teams, teams_path

        tpath, path = teams_path(), global_policy_path()
        try:
            mtime_ns = tpath.stat().st_mtime_ns
        except FileNotFoundError:
            return False
        key = (tpath, mtime_ns, path)
        if key in _migration_checked:
            return False
        _migration_checked.add(key)
        teams = load_teams(tpath)
        path.parent.mkdir(parents=True, exist_ok=True)
        with FileLock(str(path) + ".lock", timeout=5):
            current = _read_for_update(path)
            if current.get("teams_migrated") is True:
                return False
            raw_workers = current.get("workers")
            workers = dict(raw_workers) if isinstance(raw_workers, dict) else {}
            model = current.get("model")
            has_global_spec = (
                isinstance(model, str)
                and bool(model.strip())
                and model.strip().lower() not in MODEL_MODES
            )
            if not has_global_spec:
                # `load_teams` keeps teams.json order, so when several teams share a
                # lead the first one defined there wins (later ones already match).
                for team in teams.values():
                    if _match_pairing(workers, team.lead) is None:
                        workers[team.lead] = team.worker
            current["workers"] = workers
            current["teams_migrated"] = True
            _write_policy_json(path, current)
        logger.info("Migrated model teams to worker pairings in %s", path)
        return True
    except (OSError, ValueError, Timeout) as error:
        # Unwritable config dir, malformed agents.json, or a busy lock: try next time.
        logger.debug("Skipped migrating model teams to worker pairings: %s", error)
        return False
    except Exception as error:  # noqa: BLE001 - a one-shot migration must never break a turn.
        logger.warning("Could not migrate model teams to worker pairings: %s", error)
        return False


# --- Model spec resolution and hard restriction enforcement ---


def _unwrap_model(model: Any) -> Any:
    """Unwrap `.wrapped` layers (e.g. regional tracking) without flattening FailoverModel."""
    seen: set[int] = set()
    cur = model
    for _ in range(16):
        if cur is None or id(cur) in seen:
            break
        seen.add(id(cur))
        wrapped = getattr(cur, "wrapped", None)
        if wrapped is not None and wrapped is not cur and not isinstance(wrapped, str):
            cur = wrapped
            continue
        break
    return cur


def _is_concrete_spec(spec: str) -> bool:
    from pcode.models import has_provider
    from pcode.teams import is_team_spec

    cleaned = spec.strip()
    if not cleaned or any(ch.isspace() for ch in cleaned) or is_team_spec(cleaned):
        return False
    if not has_provider(cleaned):
        return False
    _, sep, rest = cleaned.partition(":")
    return bool(sep and rest)


def resolve_model_spec(model: Any, *, session: Any = None) -> str | None:
    """Resolve `model` (string or model object) to an exact model spec, or None if unresolved.

    Bare string names are qualified against `session` via `pcode.models.qualify_model`.
    A model object without a known provider prefix (such as `FunctionModel` or `None`)
    returns `None` so restrictions fail closed.
    """
    if model is None:
        return None
    if isinstance(model, str):
        cleaned = model.strip()
        if not cleaned:
            return None
        if _is_concrete_spec(cleaned):
            return cleaned
        if session is not None:
            from pcode.models import qualify_model

            qualified = qualify_model(cleaned, session)
            if _is_concrete_spec(qualified):
                return qualified
        return None

    unwrapped = _unwrap_model(model)
    # FailoverModel carries its own spec (e.g. `chain:work` or `openai@*:gpt-5`).
    if getattr(unwrapped, "candidates", None):
        spec = getattr(unwrapped, "spec", None)
        if isinstance(spec, str) and _is_concrete_spec(spec):
            return spec
        active_idx = getattr(unwrapped, "active_index", None)
        candidates = unwrapped.candidates
        if (
            isinstance(candidates, (list, tuple))
            and isinstance(active_idx, int)
            and 0 <= active_idx < len(candidates)
        ):
            cand_spec = getattr(candidates[active_idx], "spec", None)
            if isinstance(cand_spec, str) and _is_concrete_spec(cand_spec):
                return cand_spec
        return None

    model_id = getattr(unwrapped, "model_id", None)
    if isinstance(model_id, str) and _is_concrete_spec(model_id):
        return model_id

    from pcode.models import PROVIDERS

    system = getattr(unwrapped, "system", None)
    model_name = getattr(unwrapped, "model_name", None)
    if (
        isinstance(system, str)
        and system in PROVIDERS
        and isinstance(model_name, str)
        and model_name.strip()
    ):
        candidate = f"{system}:{model_name.strip()}"
        if _is_concrete_spec(candidate):
            return candidate
    return None


def check_model_allowed(
    policy: AgentPolicy,
    model: Any,
    *,
    session: Any = None,
) -> tuple[bool, str | None, str]:
    """Verify `model` against `policy.allowed_models`, failing closed on unresolved models.

    Returns `(allowed, resolved_spec, error_message)`.
    """
    if not policy.is_restricted:
        return True, resolve_model_spec(model, session=session), ""

    if policy.invalid_allowed_models:
        return (
            False,
            None,
            "Sub-agent model allowlist (allowed_models) in agents.json is malformed; "
            "delegation is refused until it is fixed.",
        )

    from pcode.models import with_latest

    allowed_set = with_latest(policy.allowed_models)
    allowed_display = ", ".join(policy.allowed_models)

    # Check FailoverModel candidates so failover cannot escape `allowed_models`.
    if model is not None and not isinstance(model, str):
        unwrapped = _unwrap_model(model)
        candidates = getattr(unwrapped, "candidates", None)
        if isinstance(candidates, (list, tuple)) and candidates:
            top_spec = getattr(unwrapped, "spec", None)
            if isinstance(top_spec, str) and top_spec in allowed_set:
                return True, top_spec, ""
            cand_specs = [getattr(c, "spec", None) for c in candidates]
            if all(isinstance(s, str) and s in allowed_set for s in cand_specs):
                return True, resolve_model_spec(unwrapped, session=session), ""
            label = top_spec if isinstance(top_spec, str) and top_spec else "failover model"
            return (
                False,
                None,
                f"Sub-agent model {label!r} is not permitted by allowed_models "
                f"({allowed_display}). Pass an allowed model or update allowed_models.",
            )

    resolved = resolve_model_spec(model, session=session)
    if resolved is None:
        raw_hint = f" ({model!r})" if isinstance(model, str) and model.strip() else ""
        return (
            False,
            None,
            f"Could not resolve sub-agent model{raw_hint} to verify against allowed_models "
            f"({allowed_display}). Pass an explicit allowed provider:model spec.",
        )
    if resolved not in allowed_set:
        return (
            False,
            resolved,
            f"Sub-agent model {resolved!r} is not in allowed_models ({allowed_display}). "
            "Pass an allowed model or update allowed_models.",
        )
    return True, resolved, ""


# --- Default worker resolution (shared by status and runtime) ---


# `WorkerChoice.source` values whose model is the live session model object, so the
# runtime clears the delegation's `model` argument rather than passing a spec.
SAME_SOURCES = frozenset({"policy_same", "pairing_same"})


@dataclass(frozen=True)
class WorkerChoice:
    """The model a default worker runs on (`model` may be the session's model object)."""

    model: Any
    source: str
    reason: str


def configured_worker(policy: AgentPolicy, session_model: Any) -> WorkerChoice | None:
    """Steps 1-3 of the resolution order: session `model`, pairing, global spec.

    None means nothing is configured for this lead, so quota spill and the
    legacy defaults decide (`fallback_worker`). Assumes `invalid_model` was checked.
    """
    layer = policy.sources.get("model", "default")
    if layer == "session" and policy.model == "same":
        return WorkerChoice(session_model, "policy_same", "Session model (policy: same)")
    if layer == "session" and policy.model not in MODEL_MODES:
        return WorkerChoice(policy.model, "policy", "Sub-agent policy (session)")
    lead_spec = resolve_model_spec(session_model)
    if (key := _match_pairing(policy.workers, lead_spec)) is not None:
        worker = policy.workers[key]
        if worker == lead_spec:
            # Paired with itself: run on the live session model, exactly like `same`.
            return WorkerChoice(session_model, "pairing_same", f"Pairing for {key} (same as lead)")
        return WorkerChoice(worker, "pairing", f"Pairing for {key}")
    if layer == "global" and policy.model == "same":
        return WorkerChoice(session_model, "policy_same", "Session model (global policy: same)")
    if layer == "global" and policy.model not in MODEL_MODES:
        return WorkerChoice(policy.model, "policy", "Sub-agent policy (global)")
    return None


def fallback_worker(
    session_model: Any,
    *,
    route: Any = None,
    team: Any = None,
    manager_worker_model: str | None = None,
) -> WorkerChoice:
    """Step 4: quota spill `route` (a usable `RouteDecision`), team, manager, session."""
    if route is not None:
        return WorkerChoice(route.worker, "routing_auto", "Quota spill")
    if team is not None:
        return WorkerChoice(team.worker, "team", f"Model team: {team.name}")
    if manager_worker_model and str(manager_worker_model).strip():
        return WorkerChoice(str(manager_worker_model).strip(), "manager", "Manager worker model")
    return WorkerChoice(session_model, "session", "Default worker model")


# --- Effective model status helper for CLI ---


def effective_worker_model(
    session_model: Any = None,
    *,
    directory: Path | None = None,
    policy: AgentPolicy | None = None,
    team: Any = None,
    manager_worker_model: str | None = None,
) -> EffectiveWorkerModel:
    """Resolve what model a default built-in worker delegation will use right now, and why.

    Never resolves credentials or makes network calls; respects `known_unusable`
    from `implementation_routing` so status matches runtime behavior.
    """
    from pcode import implementation_routing as routing

    resolved_policy = policy if policy is not None else load_policy(directory)
    session_spec = resolve_model_spec(session_model)

    if resolved_policy.usage == "off":
        return EffectiveWorkerModel(
            model=None,
            source="off",
            reason="Sub-agent delegation is off",
            allowed=False,
            blocked_reason="Sub-agent delegation is disabled (usage=off).",
            policy=resolved_policy,
        )

    if resolved_policy.invalid_model is not None:
        return EffectiveWorkerModel(
            model=None,
            source="invalid",
            reason=f"Invalid configured model: {resolved_policy.invalid_model}",
            allowed=False,
            blocked_reason=(
                f"Configured sub-agent model {resolved_policy.invalid_model!r} is invalid."
            ),
            policy=resolved_policy,
        )

    choice = configured_worker(resolved_policy, session_model)
    if choice is None:
        allowed = resolved_policy.allowed_models or None
        decision = routing.select_route_for_model(session_model, allowed_models=allowed)
        if decision is not None and routing.known_unusable(decision.worker, session_model):
            decision = None
        choice = fallback_worker(
            session_model,
            route=decision,
            team=team,
            manager_worker_model=manager_worker_model,
        )
    candidate, source, reason = choice.model, choice.source, choice.reason

    allowed_ok, resolved_spec, blocked_reason = check_model_allowed(
        resolved_policy, candidate, session=session_model
    )
    display_model = (
        resolved_spec
        if resolved_spec is not None
        else candidate
        if isinstance(candidate, str)
        else session_spec
    )
    return EffectiveWorkerModel(
        model=display_model,
        source=source,
        reason=reason,
        allowed=allowed_ok,
        blocked_reason=blocked_reason,
        policy=resolved_policy,
    )


def format_policy_status(
    session_model: Any = None,
    *,
    directory: Path | None = None,
    policy: AgentPolicy | None = None,
    team: Any = None,
    manager_worker_model: str | None = None,
    spent_tokens: int | None = None,
    active_workers: int | None = None,
) -> str:
    """Human-readable status summary for `/agents status`."""
    eff = effective_worker_model(
        session_model,
        directory=directory,
        policy=policy,
        team=team,
        manager_worker_model=manager_worker_model,
    )
    pol = eff.policy
    usage_src = pol.sources.get("usage", "default")
    model_src = pol.sources.get("model", "default")
    conc_src = pol.sources.get("max_concurrent", "default")
    budget_src = pol.sources.get("token_budget", "default")

    lines = [
        f"Sub-agents usage: {pol.usage} ({usage_src})",
        f"Configured model: {pol.model} ({model_src})",
    ]
    lead_spec = resolve_model_spec(session_model)
    # The worker that runs now (a session override wins over the pairing), as at runtime.
    runs_on = None if eff.source in SAME_SOURCES else eff.model
    effort = (
        worker_effort(lead_spec, runs_on, policy=pol)
        if lead_spec and eff.source not in ("off", "invalid")
        else None
    )
    if (key := _match_pairing(pol.workers, lead_spec)) is not None:
        lines.append(f"Pairing: {key} → {pol.workers[key]} (global)")
    else:
        lines.append("Pairing: none for this lead")
    if effort:
        lines.append(f"Worker effort: {effort} (global, for this lead)")
    if eff.source == "off":
        lines.append("Effective worker model: none (delegation off)")
    else:
        shown = eff.model or "session model"
        status_note = f" — blocked: {eff.blocked_reason}" if not eff.allowed else ""
        lines.append(f"Effective worker model: {shown} ({eff.reason}){status_note}")

    conc_text = "unlimited" if pol.max_concurrent == 0 else str(pol.max_concurrent)
    active_note = f", {active_workers} active" if active_workers is not None else ""
    lines.append(f"Max concurrent: {conc_text} ({conc_src}){active_note}")

    if pol.token_budget > 0:
        spent_note = f", {spent_tokens:,} used" if spent_tokens is not None else ""
        lines.append(f"Token budget: {pol.token_budget:,} ({budget_src}){spent_note}")
    else:
        spent_note = f", {spent_tokens:,} used" if spent_tokens is not None else ""
        lines.append(f"Token budget: unlimited ({budget_src}){spent_note}")

    if pol.invalid_allowed_models:
        lines.append("Allowed models: malformed (delegation blocked until fixed)")
    elif pol.allowed_models:
        allow_src = pol.sources.get("allowed_models", "default")
        lines.append(f"Allowed models ({allow_src}): {', '.join(pol.allowed_models)}")

    return "\n".join(lines)


# --- Adaptive lead instructions ---


def _policy_notes(
    policy: AgentPolicy,
    *,
    effective_worker: str | None = None,
    model_source: str = "",
    spent_tokens: int = 0,
) -> list[str]:
    notes: list[str] = []
    if policy.invalid_model is not None:
        notes.append(
            f"- Configured worker model {policy.invalid_model!r} is invalid; "
            "default worker delegations will be refused until fixed."
        )
    elif model_source == "pairing" and effective_worker:
        notes.append(
            f"- Default worker model: {effective_worker} (the user's saved pairing for this "
            "lead model); pass `model` only when the task needs a specific one."
        )
    elif model_source == "policy" and effective_worker:
        notes.append(f"- Default worker model: {effective_worker}.")
    elif model_source == "policy_same":
        notes.append("- Default worker model: the session's own model (`same`).")
    elif model_source == "pairing_same":
        notes.append(
            "- Default worker model: the session's own model (the user's saved pairing for "
            "this lead model)."
        )
    elif model_source == "routing_auto" and effective_worker:
        notes.append(
            f"- Quota spill sends default workers to {effective_worker}; "
            "pass `model` only when the task needs a specific one."
        )
    if policy.invalid_allowed_models:
        notes.append(
            "- Allowed worker models list is malformed; delegations will be refused until fixed."
        )
    elif policy.allowed_models:
        notes.append(f"- Worker models are restricted to: {', '.join(policy.allowed_models)}.")
    if policy.token_budget > 0:
        remaining = max(0, policy.token_budget - spent_tokens)
        notes.append(
            f"- Worker token budget: {spent_tokens:,} / {policy.token_budget:,} used "
            f"({remaining:,} remaining)."
        )
    return notes


def reminder(
    policy: AgentPolicy,
    *,
    effective_worker: str | None = None,
    model_source: str = "",
    spent_tokens: int = 0,
) -> str:
    """Adaptive `<sub-agents>` lead reminder for one user turn."""
    if policy.usage == "off":
        return (
            f"{REMINDER_TAG}\n"
            "Sub-agent delegation is off for this session. Do the work directly and do not "
            "call `delegate_task` or `run_workflow`.\n"
            "</sub-agents>"
        )

    lines = [REMINDER_TAG]
    if policy.usage == "prefer":
        lines.append("Sub-agent policy: prefer.")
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
        lines.append("Sub-agent policy: auto.")
        lines.append(
            "- Default to working directly: handle focused, moderate, or tightly coupled work "
            "yourself since each worker starts a fresh context and multiplies token usage. "
            "Delegate proportionally with `delegate_task` only for genuinely large separable "
            "workstreams, broad read-only exploration that would crowd this context, or when "
            "asked for a sub-agent (e.g. a review)."
        )
        lines.append(
            "- When delegating multiple truly independent workstreams, use "
            "`run_in_background=True` sparingly and pass dependency handoffs via "
            "`include_reports`."
        )
        lines.append(
            "- Verify each worker's result (read the diff, run focused checks) before reporting "
            "it done."
        )

    lines.extend(
        _policy_notes(
            policy,
            effective_worker=effective_worker,
            model_source=model_source,
            spent_tokens=spent_tokens,
        )
    )
    lines.append("</sub-agents>")
    return "\n".join(lines)


# --- Dynamic concurrency gate ---


class DynamicWorkerSlots:
    """Async concurrency gate compatible with `WorkspaceSubAgents.worker_slots`.

    Reads `limit()` dynamically so live changes to `max_concurrent` (including
    `0` for unlimited) take effect without replacing semaphore instances.
    """

    def __init__(self, limit: Callable[[], int]) -> None:
        self._limit = limit
        self._active = 0
        self._loop: asyncio.AbstractEventLoop | None = None
        self._condition: asyncio.Condition | None = None

    def _cond(self) -> asyncio.Condition:
        loop = asyncio.get_running_loop()
        if self._condition is None or self._loop is not loop:
            self._loop = loop
            self._condition = asyncio.Condition()
        return self._condition

    @property
    def active(self) -> int:
        return self._active

    def locked(self) -> bool:
        limit = self._limit()
        return limit > 0 and self._active >= limit

    async def __aenter__(self) -> None:
        cond = self._cond()
        async with cond:
            while (limit := self._limit()) > 0 and self._active >= limit:
                await cond.wait()
            self._active += 1

    async def __aexit__(self, exc_type, exc, tb) -> None:
        cond = self._cond()
        async with cond:
            self._active = max(0, self._active - 1)
            cond.notify_all()
