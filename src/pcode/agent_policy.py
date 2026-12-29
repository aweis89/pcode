"""Sub-agent runtime policy: global and session JSON, model enforcement, budgets, and lead guidance.

Defaults for new sessions live in `<config_dir>/agents.json` (honoring
`PCODE_CONFIG_DIR` and `XDG_CONFIG_HOME`); a session's own choices live in
`<session_dir>/agents.json`. A new session copies the default worker model and
effort into its own file (`snapshot`), so changing a default never moves the
workers of a session that is already open.

Schema (optional `"version": 1`; all policy keys are optional and inherit from
the layer below when omitted or null)::

    {
        "version": 1,
        "usage": "off" | "auto" | "prefer",
        "model": "same" | "<model spec>",
        "worker_effort": "default" | "low" | "medium" | "high" | "xhigh",
        "max_concurrent": 10,
        "token_budget": 0,
        "allowed_models": ["provider:model", ...]
    }

Defaults when unset:
- `usage`: `"auto"`
- `model`: `"same"`, the session's own model (`"auto"` in older files means this too)
- `worker_effort`: `"default"`, the worker model's own /effort. A level applies
  only while a worker runs on the configured model, never on a chain, whose
  members each have their own.

A default worker (no explicit `model` on `delegate_task`) resolves in this order,
the same for `/agents status` (`effective_worker_model`) and at runtime
(`TeamCapability`):

1. `model`, when it is a spec (the session's, else the global default);
2. for `same`: quota spill from `implementation-routing.json` (`mode: auto`), else
   the worker of the model team in use, else the session's model.

Older files paired workers with lead models (`workers`, `worker_efforts`).
`_migrate_pairings` turns the default lead's pairing into the default worker; the
old keys stay in the file, unread.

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

from pcode.preferences import config_dir, load_preferences, load_user_preferences

logger = logging.getLogger(__name__)

AGENTS_FILENAME = "agents.json"
SUPPORTED_VERSION = 1

USAGE_VALUES = ("off", "auto", "prefer")
# `auto` was "no choice here" in older files; it reads as `same`.
MODEL_MODES = ("same", "auto")
POLICY_KEYS = (
    "usage",
    "model",
    "worker_effort",
    "max_concurrent",
    "token_budget",
    "allowed_models",
)
# What a new session copies from the defaults, and `--save` writes back to them.
WORKER_KEYS = ("model", "worker_effort")
WORKER_EFFORTS = ("default", "low", "medium", "high", "xhigh")

DEFAULT_USAGE = "auto"
DEFAULT_MODEL = "same"
DEFAULT_WORKER_EFFORT = "default"
DEFAULT_MAX_CONCURRENT = 10
DEFAULT_TOKEN_BUDGET = 0

REMINDER_TAG = "<sub-agents>"

# Last warned `st_mtime_ns` per (policy path, problem) so each problem warns once per rewrite.
_warned_mtimes: dict[tuple[Path, str], int] = {}


def clear_caches() -> None:
    """Reset warning-dedupe state (primarily for tests)."""
    _warned_mtimes.clear()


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
    worker_effort: str = DEFAULT_WORKER_EFFORT
    max_concurrent: int = DEFAULT_MAX_CONCURRENT
    token_budget: int = DEFAULT_TOKEN_BUDGET
    allowed_models: tuple[str, ...] = ()
    sources: Mapping[str, str] = field(
        default_factory=lambda: {
            "usage": "default",
            "model": "default",
            "max_concurrent": "default",
            "token_budget": "default",
            "allowed_models": "default",
            "worker_effort": "default",
        }
    )
    # Preserved when a hand-edited JSON file holds a malformed model or restriction
    # so delegation fails closed instead of silently widening permissions.
    invalid_model: str | None = None
    invalid_allowed_models: bool = False

    @property
    def has_explicit_settings(self) -> bool:
        """Whether anything here departs from the defaults enough to tell the lead.

        Every session records its worker model, so workers on the session's own
        model say nothing by themselves.
        """
        return (
            self.model != DEFAULT_MODEL
            or self.invalid_model is not None
            or any(
                source in ("global", "session")
                for key, source in self.sources.items()
                if key not in WORKER_KEYS
            )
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
            raise ValueError("model must be 'same' or a model spec (PROVIDER:MODEL).")
        cleaned = value.strip()
        lowered = cleaned.lower()
        if lowered in MODEL_MODES:
            return DEFAULT_MODEL
        return _validate_model_spec(cleaned)
    if key == "worker_effort":
        cleaned = value.strip().lower() if isinstance(value, str) else value
        if cleaned not in WORKER_EFFORTS:
            raise ValueError(f"worker effort must be one of: {', '.join(WORKER_EFFORTS)}.")
        return cleaned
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

    if (raw_effort := data.get("worker_effort")) is not None:
        try:
            parsed["worker_effort"] = validate_policy_value("worker_effort", raw_effort)
        except ValueError:
            _warn_once(path, mtime_ns, "Ignoring invalid worker_effort %r in %s", raw_effort, path)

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

    return parsed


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
    """Load merged sub-agent policy: session choices > global > legacy > defaults."""
    global_path = global_policy_path()
    _migrate_pairings(global_path)
    global_layer = _parse_layer(global_path)
    session_layer = _parse_layer(session_policy_path(directory)) if directory is not None else {}
    # An older session's `auto` was no choice of its own; globally it meant the default.
    if session_layer.get("model") == "auto":
        del session_layer["model"]
    if global_layer.get("model") == "auto":
        global_layer["model"] = DEFAULT_MODEL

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
    model = pick("model", DEFAULT_MODEL)
    model_layer = {"session": session_layer, "global": global_layer}.get(sources["model"])
    # A model chosen here without an effort runs at its own, not at the level
    # that was set for the default worker.
    if sources["model"] == "session" and "worker_effort" not in session_layer:
        worker_effort, sources["worker_effort"] = DEFAULT_WORKER_EFFORT, "default"
    else:
        worker_effort = pick("worker_effort", DEFAULT_WORKER_EFFORT)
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
        worker_effort=worker_effort,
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
    """Write `values` back, keeping unknown keys verbatim; a pcode key that is None is
    dropped, and a file left with no keys is removed."""
    payload: dict[str, Any] = {"version": SUPPORTED_VERSION}
    for key, value in values.items():
        if key == "version":
            continue
        if key in POLICY_KEYS and value is None:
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


def _update_layer(path: Path, changes: Mapping[str, Any | None]) -> None:
    normalized: dict[str, Any | None] = {}
    for key, value in changes.items():
        if key not in POLICY_KEYS:
            allowed = ", ".join(POLICY_KEYS)
            raise ValueError(f"Unknown sub-agent policy key {key!r}. Expected one of: {allowed}.")
        normalized[key] = None if value is None else validate_policy_value(key, value)
    if not path.exists() and all(value is None for value in normalized.values()):
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(path) + ".lock", timeout=5):
        _write_policy_json(path, {**_read_for_update(path), **normalized})


def update_session(directory: Path, changes: Mapping[str, Any | None]) -> AgentPolicy:
    """Set (or clear, with None) this session's own choices, all in one write."""
    _update_layer(session_policy_path(directory), changes)
    return load_policy(directory)


def update_global(changes: Mapping[str, Any | None]) -> AgentPolicy:
    """Set (or clear, with None) the defaults, all in one write."""
    _update_layer(global_policy_path(), changes)
    return load_policy(None)


def set_session(directory: Path, key: str, value: Any | None) -> AgentPolicy:
    """Set or clear (`value=None`) one session choice in `<directory>/agents.json`."""
    return update_session(directory, {key: value})


def set_global(key: str, value: Any | None) -> AgentPolicy:
    """Set or clear (`value=None`) one default in `<config_dir>/agents.json`."""
    return update_global({key: value})


def pin(directory: Path) -> None:
    """Write the workers a session has now into its own file, unless they are there already.

    A new session starts on a copy of the defaults, and one from before sessions kept
    their own gets it when opened, so a default changed later reaches neither.
    """
    policy = load_policy(directory)
    if policy.sources["model"] != "session" and policy.invalid_model is None:
        update_session(directory, {key: getattr(policy, key) for key in WORKER_KEYS})


def _migrate_pairings(path: Path) -> None:
    """Turn the default lead's worker pairing into the default worker, once.

    Pairings gave each lead model its own worker. New sessions start on the
    default lead, so its pairing is what they used; one for another lead, or
    any beside a default worker that is already set, is left unread in the file.
    Never raises: an unreadable or unwritable config is tried again next time.
    """
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict) or "workers" not in data or data.get("pairings_migrated"):
            return
        lead = str(load_user_preferences().get("model") or "")
        with FileLock(str(path) + ".lock", timeout=5):
            current = _read_for_update(path)
            if current.get("pairings_migrated"):
                return
            if str(current.get("model") or "same").strip().lower() in MODEL_MODES:
                worker = _paired(current.get("workers"), lead)
                effort = _paired(current.get("worker_efforts"), lead)
                if worker is not None and worker != lead:
                    current["model"] = _validate_model_spec(worker)
                if effort in WORKER_EFFORTS:
                    current["worker_effort"] = effort
            current["pairings_migrated"] = True
            _write_policy_json(path, current)
    except (OSError, ValueError, Timeout) as error:
        logger.debug("Skipped migrating worker pairings: %s", error)


def _paired(entries: Any, lead: str) -> str | None:
    """The old per-lead entry for `lead`: its exact spec, else the same model elsewhere."""
    if not isinstance(entries, dict) or not lead:
        return None
    name = lead.partition(":")[2]
    same_model = sorted(
        key for key in entries if not key.startswith("chain:") and key.partition(":")[2] == name
    )
    key = lead if lead in entries else next(iter(same_model), None)
    value = entries.get(key)
    return value if isinstance(value, str) else None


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


def refusal(policy: AgentPolicy, error: str, *, default: bool) -> str:
    """`check_model_allowed`'s `error` for the lead; `default` when the call named no model.

    The lead is told to leave `model` to the user, so a refused default has to say
    that naming an allowed one is the way out.
    """
    if not default or policy.invalid_allowed_models:
        return error
    return (
        f"{error} The call named no `model`, so it got the default worker model, and would "
        "again: retry with `model` set to an allowed one. The allowlist is the user's choice, "
        "so any model on it is fine to name."
    )


# --- Default worker resolution (shared by status and runtime) ---


@dataclass(frozen=True)
class WorkerChoice:
    """The model a default worker runs on (`model` may be the session's model object)."""

    model: Any
    source: str
    reason: str


def configured_worker(policy: AgentPolicy) -> WorkerChoice | None:
    """The worker model someone picked, or None for `same`. Assumes `invalid_model` was checked."""
    if policy.model in MODEL_MODES:
        return None
    where = "this session" if policy.sources.get("model") == "session" else "new sessions"
    return WorkerChoice(policy.model, "policy", f"Worker model set for {where}")


def fallback_worker(session_model: Any, *, route: Any = None, team: Any = None) -> WorkerChoice:
    """Where `same` leads: quota spill `route` (a usable `RouteDecision`), team, session."""
    if route is not None:
        return WorkerChoice(route.worker, "routing_auto", "Quota spill")
    if team is not None:
        return WorkerChoice(team.worker, "team", f"Model team: {team.name}")
    return WorkerChoice(session_model, "session", "Same as lead")


def worker_effort(lead: Any, worker: str | None, *, policy: AgentPolicy) -> str | None:
    """The effort set for default workers when it applies to one on `worker`, or None.

    `worker` is the spec it runs on, None for the lead itself. A worker sent to
    another model (quota spill, a second opinion) keeps that model's own effort.
    """
    from pcode.fallback_chains import is_chain_spec

    lead_spec = resolve_model_spec(lead)
    configured = lead_spec if policy.model in MODEL_MODES else policy.model
    runs_on = worker or lead_spec
    if policy.worker_effort == "default" or runs_on != configured or is_chain_spec(runs_on or ""):
        return None
    return policy.worker_effort


# --- Effective model status helper for CLI ---


def effective_worker_model(
    session_model: Any = None,
    *,
    directory: Path | None = None,
    policy: AgentPolicy | None = None,
    team: Any = None,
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

    choice = configured_worker(resolved_policy)
    if choice is None:
        allowed = resolved_policy.allowed_models or None
        decision = routing.select_route_for_model(session_model, allowed_models=allowed)
        if decision is not None and routing.known_unusable(decision.worker, session_model):
            decision = None
        choice = fallback_worker(
            session_model,
            route=decision,
            team=team,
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
    spent_tokens: int | None = None,
    active_workers: int | None = None,
) -> str:
    """Human-readable status summary for `/agents status`."""
    eff = effective_worker_model(
        session_model,
        directory=directory,
        policy=policy,
        team=team,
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
    if pol.worker_effort != "default":
        lines.append(f"Worker effort: {pol.worker_effort} ({pol.sources.get('worker_effort')})")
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


# The picker's worker model is the user's decision, so the lead departs from it only on request.
ASK_FIRST = "Pass `model` only when the user asks for a specific one."


def blocked_default_note(worker: str | None) -> str:
    """The lead's note when `allowed_models` refuses the model workers get by default."""
    return (
        f"- Default worker model: {worker or 'the session model'}, which is not an allowed "
        "worker model, so a new worker without `model` is refused. Name an allowed one in "
        "`model` for every new worker."
    )


def _policy_notes(
    policy: AgentPolicy,
    *,
    effective_worker: str | None = None,
    model_source: str = "",
    spent_tokens: int = 0,
    default_blocked: bool = False,
) -> list[str]:
    notes: list[str] = []
    if policy.invalid_model is not None:
        notes.append(
            f"- Configured worker model {policy.invalid_model!r} is invalid; "
            "default worker delegations will be refused until fixed."
        )
    elif default_blocked and not policy.invalid_allowed_models:
        notes.append(blocked_default_note(effective_worker))
    elif model_source == "policy" and effective_worker:
        notes.append(f"- Default worker model: {effective_worker}, the user's choice. {ASK_FIRST}")
    elif model_source == "session":
        notes.append(f"- Default worker model: the session's own model. {ASK_FIRST}")
    elif model_source == "routing_auto" and effective_worker:
        notes.append(f"- Quota spill sends default workers to {effective_worker}. {ASK_FIRST}")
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
    default_blocked: bool = False,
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
            default_blocked=default_blocked,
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
