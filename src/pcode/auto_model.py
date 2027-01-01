"""`auto`: choose a session's model from the user's subscriptions, by what each has left.

`auto` is not a model. Picking it with /model (or `-m`, or a saved default)
resolves it once to a real `provider:model`, which the session then runs on:
switching later would throw its prompt cache away, so only a new conversation
picks again. `SessionModel` keeps the `AutoPick` beside the model it chose, so
every surface can say that the model was picked, and why.

The order is the `auto_model_order` setting, else the saved default model followed by
one model for each other subscription. The first with `RESERVE_PERCENT` left in
every limit of its plan wins; with none, whichever has the most left.

Usage comes from `pcode.usage`, which can take seconds per provider, so what was
last read is kept on disk (percentages and reset times only) and shared by every
session of the profile, and by Pcode.app's own usage reads.
"""

from __future__ import annotations

import json
import logging
import threading
import time
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path

from pcode.usage import USAGE_PROVIDERS, UsageUnavailable, duration, usage_summary

logger = logging.getLogger(__name__)

AUTO = "auto"
RESERVE_PERCENT = 20
# How long a reading decides without being read again, and how long it is worth
# showing (or deciding by, when the provider does not answer).
FRESH_SECONDS = 300
KEEP_SECONDS = 3600
WAIT_SECONDS = 10.0
# How long one session's reading keeps the others from starting theirs.
CLAIM_SECONDS = 60

DEFAULT_MODELS = {
    "claude": "claude:claude-opus-latest",
    "openai-codex": "openai-codex:gpt-astra-latest",
    "antigravity": "antigravity:gemini-4-neon",
    "grok": "grok:grok-4.7",
}
_NAMES = {
    "claude": "Claude",
    "openai-codex": "ChatGPT",
    "antigravity": "Antigravity",
    "grok": "Grok",
}
# Plans whose provider shows the person what is left, but not pcode.
UNMETERED = frozenset({"openai-codex"})
_WINDOWS = {"5h": "5h", "weekly": "weekly", "monthly": "monthly"}


def is_auto(spec: str | None) -> bool:
    return spec == AUTO


# --- What each plan has left ---


@dataclass(frozen=True)
class Budget:
    """What a subscription has left in its tightest limit."""

    provider: str
    left: int | None = None
    window: str = ""
    reset_at: float | None = None
    # A provider with no plan to run out of (an API key).
    unlimited: bool = False
    # A plan with limits pcode can't see (`UNMETERED`). Worth its place in the order
    # until it turns a request down.
    unmetered: bool = False
    error: str = ""

    @property
    def rank(self) -> tuple[int, int]:
        """Greater is better, for when no plan has room.

        An unknown plan may not even be signed in, so it only beats an empty one.
        """
        if self.has_room:
            return 3, 0
        if self.left is None:
            return 1, 0
        return (2, self.left) if self.left > 0 else (0, 0)

    @property
    def has_room(self) -> bool:
        return (
            self.unlimited
            or self.unmetered
            or (self.left is not None and self.left >= RESERVE_PERCENT)
        )

    def text(self, now: float | None = None) -> str:
        if self.unlimited:
            return "no plan limit"
        if self.unmetered:
            return "limits not shown to pcode"
        if self.left is None:
            return "usage unknown"
        if self.provider in UNMETERED and self.left == 0:
            return "limit reached recently"  # Possibly only pcode's share of the plan.
        now = time.time() if now is None else now
        text = f"{self.left}% left"
        if self.window:
            text += f" ({self.window})"
        if not self.has_room and self.reset_at is not None and self.reset_at > now:
            text += f", resets in {duration(self.reset_at - now)}"
        return text


def _cache_path() -> Path:
    from pcode.antigravity import _state_dir
    from pcode.profiles import active_profile_id

    return _state_dir() / f"usage-{active_profile_id()}.json"


def cache_path_for(profile_id: str | None = None) -> Path:
    """The usage cache file for `profile_id`, or the active profile when omitted."""
    if profile_id is None:
        return _cache_path()
    from pcode.antigravity import _state_dir
    from pcode.profiles import is_valid_profile_id

    cleaned = profile_id.strip()
    if not is_valid_profile_id(cleaned):
        raise ValueError(f"Invalid profile id: {profile_id!r}")
    return _state_dir() / f"usage-{cleaned.upper()}.json"


def _load_usage(path: Path | None = None) -> dict[str, dict]:
    try:
        data = json.loads((path or _cache_path()).read_text())
    except OSError, ValueError:
        return {}
    if not isinstance(data, dict):
        return {}
    return {key: value for key, value in data.items() if isinstance(value, dict)}


def _write_usage(provider: str, entry: dict, path: Path) -> None:
    from filelock import FileLock, Timeout

    from pcode.preferences import write_json

    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with FileLock(str(path) + ".lock", timeout=5):
            data = _load_usage(path)
            # A provider that did not answer keeps its last reading, still dated then.
            data[provider] = {**data.get(provider, {}), **entry}
            write_json(path, data)
    except (OSError, Timeout) as error:
        logger.warning("Could not keep %s usage: %s", provider, error)


def record_usage(provider: str, summary: dict, path: Path | None = None) -> None:
    """Keep a `usage_summary`'s limits (never its account) for the next pick."""
    now = time.time()
    entry = {
        "at": now,
        "tried": now,
        "error": "",
        "windows": summary.get("windows") or [],
        "groups": summary.get("groups") or [],
        "manage_url": str(summary.get("manage_url") or ""),
        "manage_hint": str(summary.get("manage_hint") or ""),
    }
    _write_usage(provider, entry, path or _cache_path())


def forget_usage(spec: str) -> None:
    """`spec` just hit its limit: whatever was last read about its plan is out of date."""
    provider = spec.partition(":")[0].partition("@")[0]
    # Any rate limit ends up here. An `UNMETERED` plan has nothing read to forget, and
    # its own refusals say when it is used up (`mark_limited`).
    if provider in USAGE_PROVIDERS and provider not in UNMETERED:
        _write_usage(provider, {"at": 0, "tried": 0}, _cache_path())


def mark_limited(provider: str) -> None:
    """An `UNMETERED` plan refused a request as over its limit: pass it over for a while.

    For every account of the provider: Auto must not answer one's limit with another.
    """
    _write_usage(provider, {"limited_at": time.time()}, _cache_path())


def clear_limited(provider: str) -> None:
    """`provider` answered again, or has a new sign-in."""
    path = _cache_path()
    if _load_usage(path).get(provider, {}).get("limited_at"):
        _write_usage(provider, {"limited_at": 0}, path)


def _read(provider: str, path: Path) -> None:
    try:
        summary = usage_summary(provider)
    except UsageUnavailable as error:
        update: dict = {"tried": time.time(), "error": str(error)}
        if error.manage_url:
            update["manage_url"] = error.manage_url
        _write_usage(provider, update, path)
    except Exception as error:  # noqa: BLE001 - an unreadable plan must not stop a session.
        logger.warning("Could not read %s usage: %s", provider, error)
        _write_usage(
            provider, {"tried": time.time(), "error": f"{type(error).__name__} reading usage"}, path
        )
    else:
        record_usage(provider, summary, path)


def _number(value) -> float:
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else 0.0


def _is_fresh(entry: dict | None, now: float) -> bool:
    return entry is not None and 0 <= now - _number(entry.get("tried")) < FRESH_SECONDS


def _windows(spec: str, entry: dict) -> list[dict]:
    """The limits `spec` counts against; Antigravity has a set per model family."""
    from pcode.implementation_routing import _antigravity_family

    groups = [group for group in entry.get("groups") or () if isinstance(group, dict)]
    windows = entry.get("windows")
    if groups:
        family = _antigravity_family(spec)
        for group in groups:
            if _antigravity_family(str(group.get("name") or "")) == family:
                windows = group.get("windows")
                break
    return [window for window in windows or () if isinstance(window, dict)]


def budget_for(spec: str, usage: dict[str, dict], now: float | None = None) -> Budget:
    now = time.time() if now is None else now
    head = spec.partition(":")[0]
    provider, _, profile = head.partition("@")
    if provider not in USAGE_PROVIDERS:
        return Budget(provider, unlimited=True)
    unmetered = provider in UNMETERED
    if unmetered and 0 <= now - _number(usage.get(provider, {}).get("limited_at")) < KEEP_SECONDS:
        return Budget(provider, left=0)
    if profile and profile != "default":
        # The reading is the default login's, which says nothing about this one.
        return Budget(provider, error="Usage is only read for the default account.")
    entry = usage.get(provider)
    if entry is None:
        return Budget(provider, unmetered=True) if unmetered else Budget(provider)
    error = str(entry.get("error") or "")
    if now - _number(entry.get("at")) > KEEP_SECONDS:
        return Budget(provider, unmetered=True) if unmetered else Budget(provider, error=error)
    tightest: Budget | None = None
    for window in _windows(spec, entry):
        used = window.get("used_percent")
        # Pay-as-you-go on top of a plan is not the plan running out.
        if window.get("key") == "extra_usage" or used is None:
            continue
        reset_at = _number(window.get("reset_at")) or None
        left = 100 if reset_at is not None and reset_at <= now else round(100 - _number(used))
        if tightest is None or tightest.left is None or left < tightest.left:
            key = str(window.get("key") or "")
            tightest = Budget(
                provider,
                left=max(0, min(100, left)),
                window=_WINDOWS.get(key, key),
                reset_at=reset_at,
            )
    if tightest is not None:
        return tightest
    if unmetered:
        return Budget(provider, unmetered=True)
    return Budget(provider, error=error or "No limits reported.")


# --- The order ---


def subscriptions(providers: Iterable[str]) -> list[str]:
    """The subscription providers among `providers`."""
    providers = set(providers)
    return [provider for provider in USAGE_PROVIDERS if provider in providers]


def is_offered(providers: Iterable[str]) -> bool:
    """Whether pickers list Auto: there is something to choose between."""
    return len(subscriptions(providers)) > 1


def custom_order(workspace: Path | None = None) -> list[str]:
    from pcode.preferences import load_preferences

    names = load_preferences(workspace=workspace).get("auto_model_order", "").split(",")
    return list(dict.fromkeys(name.strip() for name in names if name.strip()))


def model_order(providers: Iterable[str], workspace: Path | None = None) -> list[str]:
    """Every model Auto considers, best first, `-latest` names resolved."""
    from pcode.models import resolve_latest
    from pcode.preferences import load_preferences

    if custom := custom_order(workspace):
        return list(dict.fromkeys(resolve_latest(name) for name in custom))
    order = []
    own = str(load_preferences(workspace=workspace).get("model") or "").strip()
    own_provider = own.partition(":")[0].partition("@")[0]
    if ":" in own and own_provider in USAGE_PROVIDERS:
        order.append(own)
    order += [DEFAULT_MODELS[name] for name in subscriptions(providers) if name != own_provider]
    return [resolve_latest(name) for name in order]


# --- The pick ---


@dataclass(frozen=True)
class Candidate:
    model: str
    budget: Budget
    # False when its provider is not set up here, so it is never picked.
    available: bool = True


@dataclass(frozen=True)
class AutoPick:
    """The model Auto chose, and why."""

    model: str
    reason: str

    def as_dict(self) -> dict[str, str]:
        """What a session manifest records (`SessionInfo.auto`)."""
        return {"model": self.model, "reason": self.reason}

    @classmethod
    def from_dict(cls, data) -> AutoPick | None:
        if not isinstance(data, dict):
            return None
        model, reason = data.get("model"), data.get("reason")
        if not isinstance(model, str) or not model or not isinstance(reason, str):
            return None
        return cls(model, reason)


def decide(candidates: list[Candidate], now: float | None = None) -> AutoPick | None:
    """The first candidate with room, else the one with the most left; None without any."""
    usable = [candidate for candidate in candidates if candidate.available]
    if not usable:
        return None
    # `max` keeps the first of equals, so the order breaks ties.
    best = max(usable, key=lambda candidate: candidate.budget.rank)
    name = _NAMES.get(best.budget.provider, best.budget.provider)
    reason = f"{name}: {best.budget.text(now)}"
    if not best.budget.has_room:
        others = [candidate for candidate in usable if candidate is not best]
        if others and best.budget.left is not None:
            reason += "; no plan has more left"
        elif any(candidate.budget.left == 0 for candidate in others):
            reason += "; the plans it could read are used up"
        return AutoPick(best.model, reason)
    passed = usable[: usable.index(best)]
    if passed:
        skipped = ", ".join(
            f"{candidate.model.partition(':')[2]} ({candidate.budget.text(now)})"
            for candidate in passed
        )
        reason += f"; passed over {skipped}"
    return AutoPick(best.model, reason)


def candidates(providers: set[str] | None = None) -> list[Candidate]:
    """The order with what each plan had left when last read. Does not wait for any."""
    if providers is None:
        providers = _active_providers()
    usage, now = _load_usage(), time.time()
    return [
        Candidate(
            model,
            budget_for(model, usage, now),
            model.partition(":")[0].partition("@")[0] in providers,
        )
        for model in model_order(providers)
    ]


def _active_providers() -> set[str]:
    from pcode.models import active_providers

    return active_providers(None)


def refresh(found: list[Candidate]) -> dict[str, threading.Thread]:
    """Start reading each usable plan whose last reading is old, beside the caller."""
    path = _cache_path()
    usage, now = _load_usage(path), time.time()
    readers: dict[str, threading.Thread] = {}
    for candidate in found:
        provider = candidate.budget.provider
        if (
            not candidate.available
            or candidate.budget.unlimited
            or provider in readers
            or _is_fresh(usage.get(provider), now)
        ):
            continue
        # Daemons: a CLI that never answers must not hold pcode open.
        readers[provider] = threading.Thread(target=_read, args=(provider, path), daemon=True)
        readers[provider].start()
    return readers


def _is_signed_out(error: str) -> bool:
    """Whether a plan has no usage because it isn't used here, going by `UsageUnavailable`."""
    text = error.lower()
    return any(said in text for said in ("/login", "log in", "not logged in", "was not found"))


_reading: dict[tuple[str, Path], threading.Thread] = {}
_reading_lock = threading.Lock()


def _start_reading(path: Path, max_age: float) -> list[threading.Thread]:
    """Read every plan last read over `max_age` ago, joining a reading that is under way."""
    with _reading_lock:
        usage, now, readers = _load_usage(path), time.time(), []
        for provider in USAGE_PROVIDERS:
            reader = _reading.get((provider, path))
            if reader is None or not reader.is_alive():
                tried = _number(usage.get(provider, {}).get("tried"))
                if 0 <= now - tried < max_age:
                    continue
                reader = threading.Thread(target=_read, args=(provider, path), daemon=True)
                _reading[provider, path] = reader
                reader.start()
            readers.append(reader)
        return readers


def plan_usage(
    *, refresh: bool, max_age: float = 60.0, profile_id: str | None = None
) -> list[dict]:
    """What each signed-in plan has used, for a person to look at.

    As last read, unless `refresh` waits for those older than `max_age` to be read again.
    """
    path = cache_path_for(profile_id)
    if refresh:
        if profile_id is not None:
            from pcode.profiles import active_profile_id

            if profile_id.strip().upper() != active_profile_id():
                raise ValueError("Cannot refresh usage for another profile in-process.")
        for reader in _start_reading(path, max_age):
            reader.join()
    usage, plans = _load_usage(path), []
    for provider in USAGE_PROVIDERS:
        entry = usage.get(provider, {})
        windows, groups = entry.get("windows") or [], entry.get("groups") or []
        error = str(entry.get("error") or "")
        manage_url = str(entry.get("manage_url") or "")
        manage_hint = str(entry.get("manage_hint") or "")
        if _is_signed_out(error) or not (windows or groups or error or manage_url):
            continue
        plan: dict = {
            "provider": provider,
            "name": _NAMES[provider],
            "at": _number(entry.get("at")),
            "error": error,
            "windows": windows,
            "groups": groups,
        }
        if manage_url:
            plan["manage_url"] = manage_url
        if manage_hint:
            plan["manage_hint"] = manage_hint
        plans.append(plan)
    return plans


def watch_budget(spec: str) -> Budget:
    """What `spec`'s plan had left when last read, starting a new reading when that is old.

    For sessions that ask over and over: they share one reading, which one of them starts.
    Does not wait for it, but blocks on small files.
    """
    path = _cache_path()
    budget = budget_for(spec, _load_usage(path))
    head = spec.partition(":")[0]
    if budget.unlimited or head.partition("@")[2] not in ("", "default"):
        return budget
    if _claim_reading(budget.provider, path):
        threading.Thread(target=_read, args=(budget.provider, path), daemon=True).start()
    return budget


def _claim_reading(provider: str, path: Path) -> bool:
    """Whether the caller is to read `provider` now: it is due, and nobody else is at it."""
    from filelock import FileLock, Timeout

    from pcode.preferences import write_json

    def due(entry: dict | None, now: float) -> bool:
        claimed = _number((entry or {}).get("claimed"))
        return not _is_fresh(entry, now) and not 0 <= now - claimed < CLAIM_SECONDS

    if not due(_load_usage(path).get(provider), time.time()):
        return False
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with FileLock(str(path) + ".lock", timeout=1):
            data, now = _load_usage(path), time.time()
            if not due(data.get(provider), now):
                return False
            data[provider] = {**data.get(provider, {}), "claimed": now}
            write_json(path, data)
    except (OSError, Timeout) as error:
        logger.warning("Could not claim reading %s usage: %s", provider, error)
        return False
    return True


def survey(*, wait: float = WAIT_SECONDS, enough: bool = False) -> list[Candidate]:
    """The candidates with current budgets, waiting up to `wait` seconds in all. Blocks.

    `enough` stops at the first in order that has room, since none after it matters.
    """
    providers = _active_providers()
    found = candidates(providers)
    readers = refresh(found)
    deadline = time.monotonic() + wait
    for candidate in found:
        if reader := readers.get(candidate.budget.provider):
            reader.join(max(0.0, deadline - time.monotonic()))
        if enough and candidate.available:
            if budget_for(candidate.model, _load_usage()).has_room:
                break
    return candidates(providers)


def pick() -> AutoPick:
    """Choose the model for a session that starts now. Blocks for up to `WAIT_SECONDS`."""
    if (chosen := decide(survey(enough=True))) is None:
        raise ValueError(
            "Auto found no signed-in subscription to choose from. Run /login, "
            "or pick a model with /model."
        )
    return chosen


def preview(providers: set[str]) -> dict[str, str] | None:
    """The picker's Auto row: what it would choose by the last readings; None to leave it out."""
    if not is_offered(providers):
        return None
    chosen = decide(candidates(providers))
    return chosen.as_dict() if chosen is not None else None
