"""Quota spill: the optional worker-routing overlay written by Pcode.app.

When the user turns on "send workers elsewhere when a plan runs hot", Pcode.app
samples quota and persists per-profile routes to
`<config_dir>/implementation-routing.json` (where `config_dir` is
`pcode.preferences.config_dir()`). Spill is only consulted while workers use the
session's own model (see `pcode.agent_policy`). Schema::

    {
        "version": 2,
        "mode": "off" | "auto",
        "models": ["provider:model", ...],
        "reserve": 20,
        "profiles": {
            "<lowercase profile uuid>": {
                "routes": {
                    "claude" | "openai-codex" | "antigravity:gemini"
                    | "antigravity:claude" | ...: "provider:model"
                },
                "updated_at": 1700000000.0
            }
        }
    }

Files without a `"version"` field or with `"version"` 1 or 2 are accepted; any
other version disables routing. A worker such as `claude:claude-opus-latest`
means the newest of its family, resolved here on each read.
The retired `"manual"` mode reads as `"off"`, and a
leftover `expires_at` is ignored. This module never writes the file and never breaks a
turn when it is missing, stale, malformed, or names an unusable model.

Sync invariant: `SNAPSHOT_FRESHNESS_SECONDS` (900 s) and the Antigravity
`claude`/`gpt`-vs-`gemini` family rule are mirrored in
`app/macos/Sources/UsageStore.swift` (`ImplementationRouting`) and must
stay in sync.
"""

from __future__ import annotations

import asyncio
import json
import logging
import math
import time
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path

from pcode.fallback_chains import validate_model_member
from pcode.models import resolve_latest, session_provider, with_latest
from pcode.preferences import config_dir
from pcode.profiles import active_profile_id

logger = logging.getLogger(__name__)

ROUTING_FILENAME = "implementation-routing.json"
# Version 2 only marks that the app moved its old pinned Opus default to an alias.
SUPPORTED_VERSIONS = (1, 2)
# Mirrored in app/macos/Sources/UsageStore.swift (ImplementationRouting); keep in sync.
SNAPSHOT_FRESHNESS_SECONDS = 900
USABILITY_CACHE_TTL_SECONDS = 60.0

REMINDER_TAG = "<implementation-routing>"
REMINDER = """\
<implementation-routing>
Quota spill sends `delegate_task` workers to {worker} by default \
(checked at each delegation). Pass `model` only when the user asks for a specific model.
</implementation-routing>"""


@dataclass(frozen=True)
class RouteDecision:
    """Worker model selected by the implementation routing policy."""

    worker: str
    mode: str
    provider_key: str | None = None


# Last warned `st_mtime_ns` per (policy path, problem) so each problem warns once per rewrite.
_warned_mtimes: dict[tuple[Path, str], int] = {}
# Cached `(expires_at_monotonic, usable)` outcome per `(worker_spec, session_provider)`.
_usability_cache: dict[tuple[str, str], tuple[float, bool]] = {}


def clear_caches() -> None:
    """Reset warning-dedupe and worker-usability caches (primarily for tests)."""
    _warned_mtimes.clear()
    _usability_cache.clear()


def routing_path() -> Path:
    """Path to Pcode.app's live implementation routing file."""
    return config_dir() / ROUTING_FILENAME


def reminder(worker: str) -> str:
    """The `<implementation-routing>` block sent once per user turn without a team."""
    return REMINDER.format(worker=worker)


def _warn_once(path: Path, mtime_ns: int, message: str, *args) -> None:
    key = (path, message)
    if _warned_mtimes.get(key) == mtime_ns:
        return
    _warned_mtimes[key] = mtime_ns
    logger.warning(message, *args)


def _parse_finite_float(value) -> float | None:
    if isinstance(value, bool):
        return None
    try:
        number = float(value)
    except TypeError, ValueError, OverflowError:
        return None
    return number if math.isfinite(number) else None


def _antigravity_family(model) -> str:
    # Mirrored in app/macos/Sources/UsageStore.swift (ImplementationRouting); keep in sync.
    name = str(getattr(model, "model_name", None) or model).lower()
    return "claude" if "claude" in name or "gpt" in name else "gemini"


def _provider_route_key(model, routes: dict) -> str | None:
    provider = session_provider(model)
    if not provider:
        return None
    if provider == "antigravity" and provider not in routes:
        return f"antigravity:{_antigravity_family(model)}"
    return provider


def _read_policy(path: Path) -> tuple[dict, int] | None:
    try:
        mtime_ns = path.stat().st_mtime_ns
    except FileNotFoundError:
        return None
    except OSError as error:
        _warn_once(path, -1, "Could not stat implementation routing %s: %s", path, error)
        return None
    try:
        policy = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        _warn_once(path, mtime_ns, "Malformed implementation routing %s: %s", path, error)
        return None
    if not isinstance(policy, dict):
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: expected a JSON object",
            path,
        )
        return None
    if "version" in policy:
        version = policy["version"]
        if type(version) is not int or version not in SUPPORTED_VERSIONS:
            _warn_once(
                path,
                mtime_ns,
                "Ignoring implementation routing %s: unsupported version %r",
                path,
                version,
            )
            return None
    if not isinstance(policy.get("models"), list):
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: 'models' must be a list",
            path,
        )
        return None
    return policy, mtime_ns


def _validate_worker(
    worker,
    models: list,
    mode: str,
    provider_key: str | None,
    path: Path,
    mtime_ns: int,
) -> RouteDecision | None:
    if not isinstance(worker, str):
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: routed worker must be a string, got %r",
            path,
            worker,
        )
        return None
    if worker not in models:
        _warn_once(
            path,
            mtime_ns,
            "Ignoring implementation routing worker %r in %s: not in configured models",
            worker,
            path,
        )
        return None
    try:
        validated = validate_model_member(worker)
    except ValueError as error:
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: invalid worker %r (%s)",
            path,
            worker,
            error,
        )
        return None
    return RouteDecision(worker=resolve_latest(validated), mode=mode, provider_key=provider_key)


def _switches_account(model, worker) -> bool:
    """Whether a ChatGPT lead's `worker` is on another account, or one not known to be its own.

    OpenAI forbids moving work to another ChatGPT account when one nears its limit.
    """
    from pcode.accounts import DEFAULT_PROFILE, parse_model_spec
    from pcode.fallback_chains import expand_failover_plan, is_chain_spec
    from pcode.live import model_spec

    if not isinstance(worker, str):
        return False
    if is_chain_spec(worker):
        try:
            members = expand_failover_plan(worker)
        except ValueError:
            return False  # Unusable, which the worker check says.
        return any(_switches_account(model, member.spec) for member in members)
    lead, worker = parse_model_spec(model_spec(model)), parse_model_spec(worker)
    if worker.provider != "openai-codex":
        return False
    return lead.provider != "openai-codex" or (
        (lead.profile or DEFAULT_PROFILE) != (worker.profile or DEFAULT_PROFILE)
    )


def _select_auto(
    model, policy: dict, models: list, now: float, path: Path, mtime_ns: int
) -> RouteDecision | None:
    profiles = policy.get("profiles")
    if not isinstance(profiles, dict):
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: 'profiles' must be an object",
            path,
        )
        return None
    profile_id = active_profile_id().lower()
    snapshot = profiles.get(profile_id)
    if snapshot is None:
        logger.debug("Implementation routing has no snapshot for profile %s", profile_id)
        return None
    if not isinstance(snapshot, dict):
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: snapshot for profile %s must be an object",
            path,
            profile_id,
        )
        return None
    updated_at = _parse_finite_float(snapshot.get("updated_at"))
    routes = snapshot.get("routes")
    if updated_at is None or not isinstance(routes, dict):
        _warn_once(
            path,
            mtime_ns,
            "Malformed implementation routing %s: profile %s snapshot missing updated_at/routes",
            path,
            profile_id,
        )
        return None
    age = now - updated_at
    if not 0 <= age < SNAPSHOT_FRESHNESS_SECONDS:
        logger.debug(
            "Implementation routing snapshot for profile %s is stale (age=%.1fs, limit=%ds)",
            profile_id,
            age,
            SNAPSHOT_FRESHNESS_SECONDS,
        )
        return None
    provider_key = _provider_route_key(model, routes)
    if provider_key == "openai-codex" and _switches_account(model, routes.get(provider_key)):
        logger.warning("Ignoring an implementation route to another ChatGPT account")
        return None
    if not provider_key:
        logger.debug(
            "Implementation routing skipped: session model %r has no known provider", model
        )
        return None
    if provider_key not in routes:
        logger.debug("Implementation routing has no auto route for %s", provider_key)
        return None
    return _validate_worker(routes[provider_key], models, "auto", provider_key, path, mtime_ns)


def select_route_for_model(
    model, *, allowed_models: Sequence[str] | None = None
) -> RouteDecision | None:
    """Read the app's live overlay for `model` without checking credentials.

    The app owns quota sampling. Never reuse a different profile's decision or
    keep routing on a stale snapshot after the app stops refreshing it. When
    `allowed_models` is non-empty, routes outside the allowlist are skipped so
    automatic routing never picks a disallowed worker.
    """
    try:
        path = routing_path()
        loaded = _read_policy(path)
        if loaded is None:
            return None
        policy, mtime_ns = loaded
        models = policy["models"]
        mode = policy.get("mode")
        now = time.time()
        if mode in ("off", "manual"):
            # `manual` (a pinned worker) is retired; the worker model setting replaces it.
            logger.debug("Implementation routing is off (mode=%s)", mode)
            return None
        if mode != "auto":
            _warn_once(
                path,
                mtime_ns,
                "Malformed implementation routing %s: unknown mode %r",
                path,
                mode,
            )
            return None
        decision = _select_auto(model, policy, models, now, path, mtime_ns)
        if (
            decision is not None
            and allowed_models
            and decision.worker not in with_latest(allowed_models)
        ):
            _warn_once(
                path,
                mtime_ns,
                "Implementation routing %s: skipping %s, which is not in allowed_models",
                path,
                decision.worker,
            )
            return None
        return decision
    except Exception as error:  # noqa: BLE001 - an optional setting must never break a turn.
        logger.warning("Implementation routing failed unexpectedly: %s", error)
        return None


def select_route(ctx, *, allowed_models: Sequence[str] | None = None) -> RouteDecision | None:
    """Read the app's live overlay for `ctx.model` without checking credentials."""
    return select_route_for_model(getattr(ctx, "model", None), allowed_models=allowed_models)


def known_unusable(worker: str, session) -> bool:
    """Whether a recent check already found `worker` unusable; never resolves anything.

    Lets the once-per-turn reminder avoid naming a worker delegations will refuse.
    """
    cached = _usability_cache.get((worker, session_provider(session)))
    return cached is not None and time.monotonic() < cached[0] and not cached[1]


async def _is_worker_usable(worker: str, session) -> bool:
    """Verify `worker_model(worker, session)` in a thread, caching per (spec, provider)."""
    provider = session_provider(session)
    cache_key = (worker, provider)
    now = time.monotonic()
    cached = _usability_cache.get(cache_key)
    if cached is not None:
        expires_at, usable = cached
        if now < expires_at:
            if not usable:
                logger.debug(
                    "Implementation routing skipping cached unusable worker %s (provider=%s)",
                    worker,
                    provider or "none",
                )
            return usable

    from pcode.agent import worker_model

    try:
        await asyncio.to_thread(worker_model, worker, session)
    except Exception as error:  # noqa: BLE001 - unusable routed model must fall back, not fail.
        reason = str(error) if isinstance(error, ValueError) else f"{type(error).__name__}: {error}"
        logger.warning("Implementation routing cannot use %s (%s); falling back", worker, reason)
        _usability_cache[cache_key] = (now + USABILITY_CACHE_TTL_SECONDS, False)
        return False

    _usability_cache[cache_key] = (now + USABILITY_CACHE_TTL_SECONDS, True)
    return True


async def resolve_worker(
    ctx, *, allowed_models: Sequence[str] | None = None
) -> RouteDecision | None:
    """Select and verify the routed worker for a delegation, or None on fallback.

    Returns the whole decision so callers can record why a worker was chosen.
    """
    decision = select_route(ctx, allowed_models=allowed_models)
    if decision is None:
        return None
    if not await _is_worker_usable(decision.worker, getattr(ctx, "model", None)):
        return None
    if decision.provider_key:
        logger.info(
            "Implementation routing selected %s (mode=%s, key=%s)",
            decision.worker,
            decision.mode,
            decision.provider_key,
        )
    else:
        logger.info("Implementation routing selected %s (mode=%s)", decision.worker, decision.mode)
    return decision
