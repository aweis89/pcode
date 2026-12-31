"""Named model fallback chains (`chain:NAME`) and unified failover orchestration.

Chains live in `<config_dir>/chains.json` (honoring `PCODE_CONFIG_DIR` and
`XDG_CONFIG_HOME`). A chain maps a short name to an ordered list of model specs
(`provider:model`, `provider@profile:model`, `provider@*:model`, or another
`chain:other` without cycles).

`FailoverModel` subclasses Pydantic AI's `FallbackModel`:
- In sub-agents (`delegate_task`) and `/btw`, Pydantic AI's `FallbackModel.request_stream`
  provides automatic stream-start failover.
- In `AgentRuntime.stream`, pcode drives failover across `FailoverModel.candidates`
  directly so each fallback model receives its own `model_settings` (caching,
  effort, thinking), emits clear transcript notices, and coordinates safely with
  `RequestCheckpoint` and account rotation (`PROVIDER@*`).
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import tempfile
from collections.abc import Awaitable, Callable, Sequence
from contextlib import asynccontextmanager, contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
from pathlib import Path

from filelock import FileLock
from pydantic_ai.exceptions import ModelAPIError, UsageLimitExceeded, UserError
from pydantic_ai.models import Model
from pydantic_ai.models.fallback import FallbackModel

from pcode.accounts import (
    DEFAULT_PROFILE,
    _is_mcp_error,
    account_provider,
    expand_wildcard_profiles,
    parse_model_spec,
    should_rotate_account,
)
from pcode.auth import LoginError
from pcode.diagnostics import error_details, quota_exhausted, transient
from pcode.preferences import config_dir

CHAIN_PREFIX = "chain:"
_CHAIN_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$")

_RATE_LIMIT_ERROR_TYPES = frozenset(
    {
        "RateLimitError",
        "ModelRateLimitError",
        "ModelQuotaExceededError",
    }
)
_RATE_LIMIT_MARKERS = (
    "rate_limit_error",
    "rate_limit_exceeded",
    "rate_limit",
    "rate limit",
    "rate-limit",
    "rate limited",
    "too many requests",
    "resource_exhausted",
    "resource exhausted",
    "quota exceeded",
    "quota_exceeded",
    "quota exhausted",
    "quota reached",
    "quota limit",
    "out of quota",
    "model quota",
    "no quota",
    "exhausted your capacity",
    "capacity exhausted",
    "model capacity",
    "no capacity available",
    "hit your limit",
    "usage_limit_reached",
    "usage_limit",
    "usage limit",
    "http 429",
    "status 429",
    "code 429",
    "error 429",
    "(429)",
    '"status": 429',
    '"status":429',
    '"code": 429',
    '"code":429',
)


class ChainCycleError(ValueError):
    """Raised when a fallback chain references itself directly or indirectly."""


def chains_path() -> Path:
    """Path to the user's named fallback chains file."""
    return config_dir() / "chains.json"


def is_chain_spec(spec: str) -> bool:
    """Whether `spec` is a `chain:NAME` reference."""
    return spec.startswith(CHAIN_PREFIX) and len(spec) > len(CHAIN_PREFIX)


def parse_chain_name(spec: str) -> str | None:
    """Extract `NAME` from `chain:NAME`, or `None` if `spec` is not a chain reference."""
    if not is_chain_spec(spec):
        return None
    return spec.removeprefix(CHAIN_PREFIX)


def validate_chain_name(name: str) -> str:
    """Validate a chain name; raises ValueError if invalid."""
    cleaned = name.strip()
    if not cleaned:
        raise ValueError("Chain name cannot be empty.")
    if not _CHAIN_NAME_RE.fullmatch(cleaned):
        raise ValueError(
            f"Invalid chain name {name!r}. Use letters, digits, hyphens, or underscores "
            "(starting with a letter or digit, up to 64 characters)."
        )
    return cleaned


def _write_chains_json(path: Path, chains: dict[str, list[str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = {"version": 1, "chains": chains}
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


def load_chains(path: Path | None = None) -> dict[str, list[str]]:
    """Load all named fallback chains from `chains.json`."""
    target = path if path is not None else chains_path()
    try:
        data = json.loads(target.read_text(encoding="utf-8"))
    except OSError, ValueError:
        return {}
    if not isinstance(data, dict):
        return {}
    raw = data.get("chains", data) if "chains" in data else data
    if not isinstance(raw, dict):
        return {}
    result: dict[str, list[str]] = {}
    for name, members in raw.items():
        if isinstance(name, str) and _CHAIN_NAME_RE.fullmatch(name) and isinstance(members, list):
            cleaned = [m.strip() for m in members if isinstance(m, str) and m.strip()]
            if cleaned:
                result[name] = cleaned
    return result


def list_chains(path: Path | None = None) -> dict[str, list[str]]:
    """Return all configured chains sorted by name."""
    loaded = load_chains(path)
    return {name: loaded[name] for name in sorted(loaded)}


def get_chain(name: str, *, path: Path | None = None) -> list[str] | None:
    """Return the model list for `name`, or `None` if not defined."""
    return load_chains(path).get(name)


def check_no_cycles(chains: dict[str, list[str]], start: str) -> None:
    """Verify `start` has no direct or indirect cycle in `chains`."""

    def visit(current: str, stack: tuple[str, ...]) -> None:
        if current in stack:
            cycle = " -> ".join(f"{CHAIN_PREFIX}{n}" for n in (*stack, current))
            raise ChainCycleError(f"Cycle detected in fallback chain: {cycle}")
        members = chains.get(current)
        if not members:
            return
        next_stack = (*stack, current)
        for member in members:
            if (ref := parse_chain_name(member)) is not None:
                visit(ref, next_stack)

    visit(start, ())


def validate_model_member(member: str) -> str:
    """Validate one model spec a chain, a team or rate-limit backups may hold.

    That is `PROVIDER:MODEL`, `PROVIDER@PROFILE:MODEL`, `PROVIDER@*:MODEL`,
    or `chain:NAME`; never a `team:NAME`. Returns it stripped.
    """
    from pcode.models import has_provider
    from pcode.teams import refuse_team

    cleaned = member.strip()
    if not cleaned or any(ch.isspace() for ch in cleaned):
        raise ValueError(f"Invalid model entry: {member!r}.")
    refuse_team(cleaned)
    if is_chain_spec(cleaned):
        validate_chain_name(cleaned.removeprefix(CHAIN_PREFIX))
        return cleaned
    parsed = parse_model_spec(cleaned)
    if parsed.provider == "openai-codex" and parsed.is_wildcard:
        raise ValueError("Choose a ChatGPT account explicitly with openai-codex@PROFILE:MODEL.")
    if not has_provider(cleaned) or not cleaned.partition(":")[2]:
        raise ValueError(
            f"Invalid model entry {cleaned!r}: use PROVIDER:MODEL, "
            "PROVIDER@PROFILE:MODEL, PROVIDER@*:MODEL, or chain:NAME."
        )
    return cleaned


def save_chain(
    name: str,
    models: Sequence[str],
    *,
    path: Path | None = None,
) -> list[str]:
    """Create or replace fallback chain `name`, checking for cycles before writing."""
    validated_name = validate_chain_name(name)
    cleaned = [validate_model_member(m) for m in models]
    if not cleaned:
        raise ValueError("A fallback chain must include at least one model.")
    target = path if path is not None else chains_path()
    target.parent.mkdir(parents=True, exist_ok=True)
    with FileLock(str(target) + ".lock", timeout=5):
        chains = load_chains(target)
        updated = {**chains, validated_name: cleaned}
        check_no_cycles(updated, validated_name)
        _write_chains_json(target, updated)
    return cleaned


def remove_chain(name: str, *, path: Path | None = None) -> bool:
    """Delete fallback chain `name`; returns whether it existed."""
    validated_name = validate_chain_name(name)
    target = path if path is not None else chains_path()
    if not target.exists():
        return False
    with FileLock(str(target) + ".lock", timeout=5):
        chains = load_chains(target)
        if validated_name not in chains:
            return False
        chains.pop(validated_name)
        _write_chains_json(target, chains)
    return True


@dataclass(frozen=True)
class FailoverCandidate:
    """One concrete model attempt in an expanded failover plan.

    `group` identifies which chain entry produced this candidate: multiple
    profiles expanded from one `PROVIDER@*:MODEL` share a `group`, while
    distinct entries in a fallback chain get distinct `group`s.
    `is_profile_backup` marks candidates appended from the active profile's
    rate-limit backup list (entered only on rate-limit/quota failures).
    """

    spec: str
    group: int = 0
    is_account_rotation: bool = False
    is_profile_backup: bool = False


def _dedup_spec_key(spec: str) -> str:
    """Canonical dedup key equating `provider:model`, `provider@default:model`, and wire aliases."""
    parsed = parse_model_spec(spec)
    if parsed.provider:
        provider = account_provider(parsed.provider)
        profile = DEFAULT_PROFILE if parsed.profile in (None, DEFAULT_PROFILE) else parsed.profile
        return f"{provider}@{profile}:{parsed.model_id}"
    return spec


def _single_chatgpt_account(
    candidates: Sequence[FailoverCandidate], *, previous: Sequence[str] = ()
) -> list[FailoverCandidate]:
    """Keep model fallbacks, but never switch ChatGPT accounts within a plan."""

    def account(spec: str) -> str | None:
        parsed = parse_model_spec(spec)
        if parsed.provider == "openai-codex":
            return parsed.profile or DEFAULT_PROFILE
        return None

    selected = next((p for spec in previous if (p := account(spec))), None)
    allowed = []
    for candidate in candidates:
        if profile := account(candidate.spec):
            selected = selected or profile
            if profile != selected:
                continue
        allowed.append(candidate)
    return allowed


def expand_failover_plan(
    spec: str,
    *,
    chains: dict[str, list[str]] | None = None,
) -> list[FailoverCandidate]:
    """Resolve `chain:NAME` and/or `PROVIDER@*:MODEL` into ordered concrete candidates.

    Raises:
        ChainCycleError: if a chain references itself directly or indirectly.
        ValueError: if a chain name is unknown or a wildcard provider has no accounts.
    """
    loaded_chains = load_chains() if chains is None else chains
    candidates: list[FailoverCandidate] = []
    seen_specs: set[str] = set()
    next_group = 0

    def add_leaf(entry: str, *, allow_empty_wildcard: bool) -> None:
        nonlocal next_group
        parsed = parse_model_spec(entry)
        if parsed.is_wildcard:
            try:
                expanded = expand_wildcard_profiles(entry)
            except ValueError:
                if allow_empty_wildcard:
                    return
                raise
            group = next_group
            next_group += 1
            rotating = len(expanded) > 1
            for concrete in expanded:
                key = _dedup_spec_key(concrete)
                if key not in seen_specs:
                    seen_specs.add(key)
                    candidates.append(
                        FailoverCandidate(concrete, group=group, is_account_rotation=rotating)
                    )
            return
        key = _dedup_spec_key(entry)
        if key not in seen_specs:
            seen_specs.add(key)
            candidates.append(FailoverCandidate(entry, group=next_group, is_account_rotation=False))
            next_group += 1

    def walk(entry: str, stack: tuple[str, ...]) -> None:
        chain_name = parse_chain_name(entry)
        if chain_name is None:
            add_leaf(entry, allow_empty_wildcard=bool(stack))
            return
        if chain_name in stack:
            cycle = " -> ".join(f"{CHAIN_PREFIX}{n}" for n in (*stack, chain_name))
            raise ChainCycleError(f"Cycle detected in fallback chain: {cycle}")
        if chain_name not in loaded_chains:
            raise ValueError(
                f"Unknown fallback chain: {CHAIN_PREFIX}{chain_name}. List with /chain."
            )
        next_stack = (*stack, chain_name)
        for member in loaded_chains[chain_name]:
            walk(member, next_stack)

    walk(spec, ())
    if not candidates:
        raise ValueError(
            f"Fallback chain {spec} has no runnable models "
            "(check that referenced wildcard providers have configured accounts)."
        )
    return _single_chatgpt_account(candidates)


def expand_profile_fallbacks(
    entries: Sequence[str],
    *,
    exclude_specs: Sequence[str] = (),
    current_spec: str = "",
    chains: dict[str, list[str]] | None = None,
    start_group: int = 1,
) -> list[FailoverCandidate]:
    """Expand a profile's `fallback_models` into concrete backup candidates.

    Deduplicates against `exclude_specs` (such as the model that just hit a
    rate limit) and across backup entries, preserving order. Missing/cyclic
    nested chains or empty wildcard providers are skipped rather than raising,
    so one stale entry never prevents falling back to later entries. Lookahead
    passes `current_spec` to pin its account without losing its list position.
    """
    if not entries:
        return []
    loaded_chains = load_chains() if chains is None else chains
    candidates: list[FailoverCandidate] = []

    # A one-candidate chain can be bound as a plain model with just the
    # chain name on the turn. Recover its account before adding backups.
    def concrete_specs(spec: str) -> list[str]:
        if not is_chain_spec(spec):
            return [spec] if spec else []
        try:
            return [c.spec for c in expand_failover_plan(spec, chains=loaded_chains)]
        except ValueError:
            return []

    previous = [entry for spec in exclude_specs for entry in concrete_specs(spec)]
    seen_specs: set[str] = {_dedup_spec_key(spec) for spec in previous}
    previous.extend(concrete_specs(current_spec))
    next_group = start_group

    def add_leaf(entry: str) -> None:
        nonlocal next_group
        parsed = parse_model_spec(entry)
        if parsed.is_wildcard:
            try:
                expanded = expand_wildcard_profiles(entry)
            except ValueError:
                return
            group = next_group
            next_group += 1
            rotating = len(expanded) > 1
            for concrete in expanded:
                key = _dedup_spec_key(concrete)
                if key not in seen_specs:
                    seen_specs.add(key)
                    candidates.append(
                        FailoverCandidate(
                            concrete,
                            group=group,
                            is_account_rotation=rotating,
                            is_profile_backup=True,
                        )
                    )
            return
        key = _dedup_spec_key(entry)
        if key not in seen_specs:
            seen_specs.add(key)
            candidates.append(
                FailoverCandidate(
                    entry,
                    group=next_group,
                    is_account_rotation=False,
                    is_profile_backup=True,
                )
            )
            next_group += 1

    def walk(entry: str, stack: tuple[str, ...]) -> None:
        cleaned = entry.strip()
        if not cleaned:
            return
        chain_name = parse_chain_name(cleaned)
        if chain_name is None:
            add_leaf(cleaned)
            return
        if chain_name in stack or chain_name not in loaded_chains:
            return
        next_stack = (*stack, chain_name)
        for member in loaded_chains[chain_name]:
            walk(member, next_stack)

    for item in entries:
        walk(item, ())
    return _single_chatgpt_account(candidates, previous=previous)


def _is_excluded_local_error(error: BaseException) -> bool:
    """Whether `error` (or any member of a group) is a local non-failover error."""
    from pcode.compaction import CompactionError
    from pcode.live import retry_ceiling
    from pcode.sessions import SessionError
    from pcode.workspace import WorkspaceGoneError
    from pcode.worktree import WorktreeError

    if isinstance(error, BaseExceptionGroup):
        return any(_is_excluded_local_error(exc) for exc in error.exceptions)
    if isinstance(
        error,
        (
            asyncio.CancelledError,
            KeyboardInterrupt,
            SystemExit,
            UsageLimitExceeded,
            SessionError,
            CompactionError,
            WorkspaceGoneError,
            WorktreeError,
        ),
    ):
        return True
    if _is_mcp_error(error):
        return True
    return isinstance(error, Exception) and retry_ceiling(error) is not None


def _is_provider_error(error: BaseException) -> bool:
    """Whether `error` (or a cause in its chain) originated from a model provider."""
    from pcode.antigravity import AcpError

    cur: BaseException | None = error
    seen: set[int] = set()
    while cur is not None and id(cur) not in seen and len(seen) < 16:
        seen.add(id(cur))
        if isinstance(cur, (ModelAPIError, AcpError, LoginError)):
            return True
        if isinstance(getattr(cur, "status_code", None), int):
            return True
        if type(cur).__name__ in _RATE_LIMIT_ERROR_TYPES:
            return True
        cur = cur.__cause__ if cur.__cause__ is not None else cur.__context__
    return False


def is_rate_limit_error(error: BaseException) -> bool:
    """Whether `error` indicates a provider rate limit or quota/capacity exhaustion.

    Covers Claude Code (`ClaudeHTTPError` 429, "hit your limit"), Antigravity
    (`AcpError` with RESOURCE_EXHAUSTED / quota / capacity / 429),
    OpenAI Codex / API providers (HTTP 429, `ModelRateLimitError`,
    `ModelQuotaExceededError`, usage limits), and quota exhaustion messages.
    Rejects local cancellations, budgets, MCP errors, non-provider errors, and
    non-429 HTTP errors (except explicit quota/billing exhaustion).
    """
    if _is_excluded_local_error(error):
        return False
    if isinstance(error, BaseExceptionGroup):
        return any(is_rate_limit_error(exc) for exc in error.exceptions)
    if not _is_provider_error(error):
        return False
    if quota_exhausted(error):
        return True
    detail = error_details(error)
    while detail:
        status = detail.get("status")
        if status == 429:
            return True
        if detail.get("type", "") in _RATE_LIMIT_ERROR_TYPES:
            return True
        if status is None:
            text = " ".join(
                str(detail.get(key, ""))
                for key in ("provider_code", "provider_type", "provider_message", "message")
            ).lower()
            if any(marker in text for marker in _RATE_LIMIT_MARKERS):
                return True
        detail = detail.get("cause", detail.get("context", {}))
    return False


def should_failover_chain(error: BaseException) -> bool:
    """Whether `error` warrants falling back to the next model in a fallback chain.

    Allows retryable/API/rate-limit/quota/provider/auth errors while rejecting
    local errors (cancellation, local usage limits, MCP server failures, session
    or workspace errors, local tool-argument retry ceilings).
    """
    from pcode.antigravity import AcpError

    if _is_excluded_local_error(error):
        return False
    if isinstance(error, BaseExceptionGroup):
        return any(should_failover_chain(exc) for exc in error.exceptions)
    if is_rate_limit_error(error):
        return True
    if should_rotate_account(error):
        return True
    if transient(error):
        return True
    if isinstance(error, (ModelAPIError, LoginError, AcpError)):
        return True
    if isinstance(error, UserError):
        text = str(error).lower()
        if any(
            marker in text
            for marker in (
                "anthropic_api_key",
                "api_key",
                "api key",
                "credentials",
            )
        ):
            return True
    return False


def next_failover_index(
    candidates: Sequence[FailoverCandidate],
    current_index: int,
    error: BaseException,
    *,
    resolving: bool = False,
) -> tuple[int, str] | None:
    """Choose the next candidate index and failover kind, or `None`.

    Kind is `"account"`, `"chain"`, or `"backup"`.

    When `resolving=True`, candidate-resolution errors (`LoginError`, `UserError`,
    `ValueError`, `ImportError`) are failover-eligible, matching `build_failover_model`.
    Crossing from a non-backup candidate into profile-backup candidates requires
    `is_rate_limit_error(error)`; once inside profile backups, resolution and
    chain-eligible provider errors advance to the next backup.
    """
    if current_index + 1 >= len(candidates):
        return None
    current = candidates[current_index]
    rate_limited = is_rate_limit_error(error)

    def _allowed(target: FailoverCandidate) -> bool:
        if target.is_profile_backup and not current.is_profile_backup:
            return rate_limited
        return True

    def _kind(target: FailoverCandidate) -> str:
        if target.group == current.group:
            return "account"
        return "backup" if target.is_profile_backup else "chain"

    if should_rotate_account(error):
        nxt = candidates[current_index + 1]
        if _allowed(nxt):
            return current_index + 1, _kind(nxt)
    if should_failover_chain(error) or (
        resolving and isinstance(error, (LoginError, UserError, ValueError, ImportError))
    ):
        if resolving and isinstance(error, (UserError, ValueError)):
            # A credential/config failure on one profile (e.g. missing env var on
            # `default`) may not affect a saved named profile in the same group.
            nxt = candidates[current_index + 1]
            if _allowed(nxt):
                return current_index + 1, _kind(nxt)
        for idx in range(current_index + 1, len(candidates)):
            target = candidates[idx]
            if target.group != current.group and _allowed(target):
                return idx, _kind(target)
    return None


def failover_notice(
    failed_spec: str,
    next_spec: str,
    error: BaseException,
    *,
    kind: str,
) -> str:
    """Format a clear, redacted user-facing notice when failover advances."""
    from pcode.live import error_message

    reason = (
        error_message(error) if isinstance(error, Exception) else type(error).__name__
    ).rstrip(".")
    if kind == "account":
        return f"{failed_spec} failed ({reason}). Rotating to account {next_spec}…"
    if kind == "backup" and is_rate_limit_error(error):
        return f"{failed_spec} rate limited ({reason}). Falling back to {next_spec}…"
    return f"{failed_spec} failed ({reason}). Falling back to {next_spec}…"


_FailoverCallback = Callable[[str, Model | None], Awaitable[None]]
_failover_observer: ContextVar[tuple[FailoverModel, _FailoverCallback] | None] = ContextVar(
    "pcode_failover_observer", default=None
)
_selected_model_box: ContextVar[list[Model] | None] = ContextVar(
    "pcode_failover_selected_model", default=None
)


def find_failover_model(model: object) -> FailoverModel | None:
    seen: set[int] = set()
    for _ in range(8):
        if model is None or id(model) in seen:
            break
        if isinstance(model, FailoverModel):
            return model
        seen.add(id(model))
        wrapped = getattr(model, "wrapped", None)
        if wrapped is not None and wrapped is not model:
            model = wrapped
            continue
        break
    return None


@contextmanager
def observe_failover(target: object, callback: _FailoverCallback):
    """Observe which candidate a specific `FailoverModel` selects in this task."""
    failover = find_failover_model(target)
    if failover is None:
        yield
        return
    token = _failover_observer.set((failover, callback))
    try:
        yield
    finally:
        _failover_observer.reset(token)


def _unwrap_inner_model(model: Model | None) -> Model | None:
    seen: set[int] = set()
    for _ in range(8):
        if model is None or id(model) in seen:
            break
        seen.add(id(model))
        wrapped = getattr(model, "wrapped", None)
        if isinstance(wrapped, Model) and wrapped is not model:
            model = wrapped
            continue
        break
    return model


class FailoverModel(FallbackModel):
    """A `FallbackModel` carrying pcode's structured failover candidates.

    `AgentRuntime.stream` reads `candidates` to drive failover with per-model
    settings and transcript notices, while sub-agents (`delegate_task`) and
    `/btw` inherit `FallbackModel.request_stream` directly.
    """

    def __init__(
        self,
        spec: str,
        candidates: Sequence[FailoverCandidate],
        models: Sequence[Model],
        *,
        prebound_models: dict[int, Model] | None = None,
        candidate_settings: dict[int, dict | None] | None = None,
    ) -> None:
        if not models:
            raise ValueError(f"Cannot build FailoverModel for {spec}: no usable models.")
        if len(_single_chatgpt_account(candidates)) != len(candidates):
            raise ValueError("A fallback plan cannot switch ChatGPT accounts.")
        all_same_group = len({c.group for c in candidates}) == 1
        predicate = should_rotate_account if all_same_group else should_failover_chain
        super().__init__(models[0], *models[1:], fallback_on=predicate)
        self.spec = spec
        self.candidates = tuple(candidates)
        self.prebound_models: dict[int, Model] = dict(prebound_models or {})
        self.candidate_settings: dict[int, dict | None] = dict(candidate_settings or {})
        self.active_index: int = min(self.prebound_models) if self.prebound_models else 0

    def index_of(self, model: object) -> int | None:
        """Which candidate `model` is, wrapped or not."""
        inner = _unwrap_inner_model(model)
        for index, _spec, candidate in self._candidate_entries():
            if candidate is not None and _unwrap_inner_model(candidate) is inner:
                return index
        return None

    @property
    def active_model(self) -> Model:
        """The currently active inner model (for metadata, cache settings, and image checks)."""
        if self.active_index in self.prebound_models:
            return self.prebound_models[self.active_index]
        if 0 <= self.active_index < len(self.models):
            return self.models[self.active_index]
        return self.models[0]

    def _candidate_entries(self) -> list[tuple[int, str, Model | None]]:
        if self.prebound_models:
            return [
                (idx, self.candidates[idx].spec, self.prebound_models[idx])
                for idx in range(len(self.candidates))
                if idx in self.prebound_models
            ]
        return [
            (idx, cand.spec, self.models[idx] if idx < len(self.models) else None)
            for idx, cand in enumerate(self.candidates)
        ]

    def _match_candidate(
        self,
        provider_name: str | None,
        model_name: str | None,
        *,
        selected_model: Model | None = None,
    ) -> tuple[str, Model | None] | None:
        raw_entries = self._candidate_entries()
        if selected_model is not None:
            for _idx, spec, model in raw_entries:
                if model is selected_model:
                    return spec, model

        if not provider_name and not model_name:
            return None
        entries: list[tuple[str, Model | None, set[str], set[str]]] = []
        for _idx, spec, model in raw_entries:
            inner = _unwrap_inner_model(model)
            parsed = parse_model_spec(spec)
            providers = {
                p
                for p in (getattr(inner, "system", None), parsed.provider)
                if isinstance(p, str) and p
            }
            models = {
                m
                for m in (getattr(inner, "model_name", None), parsed.model_id)
                if isinstance(m, str) and m
            }
            entries.append((spec, model, providers, models))

        if model_name:
            for spec, model, providers, models in entries:
                if model_name in models and (not provider_name or provider_name in providers):
                    return spec, model
            best_prefix: tuple[int, str, Model | None] | None = None
            for spec, model, providers, models in entries:
                if provider_name and provider_name not in providers:
                    continue
                for candidate_name in models:
                    if model_name.startswith(f"{candidate_name}-"):
                        if best_prefix is None or len(candidate_name) > best_prefix[0]:
                            best_prefix = (len(candidate_name), spec, model)
            if best_prefix is not None:
                return best_prefix[1], best_prefix[2]

        if provider_name:
            provider_matches = [
                (spec, model) for spec, model, providers, _ in entries if provider_name in providers
            ]
            if len(provider_matches) == 1:
                return provider_matches[0]
        return None

    def _set_span_attributes(self, model: Model, model_request_parameters) -> None:
        if (box := _selected_model_box.get()) is not None:
            box.append(model)
        super()._set_span_attributes(model, model_request_parameters)

    async def _notify_selected(self, result, *, selected_model: Model | None = None) -> None:
        observer = _failover_observer.get()
        if observer is None or observer[0] is not self:
            return
        matched = self._match_candidate(
            getattr(result, "provider_name", None),
            getattr(result, "model_name", None),
            selected_model=selected_model,
        )
        if matched is None:
            return
        spec, inner_model = matched
        await observer[1](spec, inner_model)

    async def request(self, messages, model_settings, model_request_parameters):
        selected_box: list[Model] = []
        token = _selected_model_box.set(selected_box)
        try:
            response = await super().request(messages, model_settings, model_request_parameters)
        finally:
            _selected_model_box.reset(token)
        picked = selected_box[-1] if selected_box else None
        await self._notify_selected(response, selected_model=picked)
        return response

    @asynccontextmanager
    async def request_stream(
        self, messages, model_settings, model_request_parameters, run_context=None
    ):
        selected_box: list[Model] = []
        token = _selected_model_box.set(selected_box)
        try:
            async with super().request_stream(
                messages, model_settings, model_request_parameters, run_context=run_context
            ) as streamed_response:
                picked = selected_box[-1] if selected_box else None
                _selected_model_box.reset(token)
                token = None
                await self._notify_selected(streamed_response, selected_model=picked)
                yield streamed_response
        finally:
            if token is not None:
                _selected_model_box.reset(token)

    def _unique_inner_models(self) -> list[Model]:
        seen: set[int] = set()
        unique: list[Model] = []
        for model in (*self.models, *self.prebound_models.values()):
            if id(model) not in seen:
                seen.add(id(model))
                unique.append(model)
        return unique

    def retire(self) -> None:
        """Retire every instantiated inner model (e.g. `AcpModel` subprocesses)."""
        for model in self._unique_inner_models():
            retire = getattr(model, "retire", None)
            if callable(retire):
                retire()

    def reset(self) -> None:
        """Reset every instantiated inner model (e.g. on `/new`)."""
        for model in self._unique_inner_models():
            reset = getattr(model, "reset", None)
            if callable(reset):
                reset()

    def has_non_side_antigravity(self) -> bool:
        """Whether any inner model is a main-conversation (`side=False`) `AcpModel`."""
        from pcode.antigravity import unwrap

        return any(
            (native := unwrap(model)) is not None and not native._side
            for model in self._unique_inner_models()
        )

    def side_copy(self) -> FailoverModel:
        """Clone with fresh `side=True` `AcpModel` instances for `/btw` isolation."""
        from pcode.antigravity import unwrap

        rebuilt: dict[int, Model] = {}

        def _for_side(model: Model) -> Model:
            key = id(model)
            if key in rebuilt:
                return rebuilt[key]
            native = unwrap(model)
            if native is not None and not native._side:
                clone = native.fresh(side=True)
                rebuilt[key] = clone
                return clone
            rebuilt[key] = model
            return model

        new_models = [_for_side(model) for model in self.models]
        new_prebound = {idx: _for_side(model) for idx, model in self.prebound_models.items()}
        clone = FailoverModel(
            self.spec,
            self.candidates,
            new_models,
            prebound_models=new_prebound,
            candidate_settings=self.candidate_settings,
        )
        clone.active_index = self.active_index
        return clone

    @classmethod
    def from_models(
        cls,
        spec: str,
        entries: Sequence[tuple[str, Model] | tuple[str, Model, dict | None]],
        *,
        account_rotation: bool = False,
    ) -> FailoverModel:
        """Build a `FailoverModel` directly from pre-instantiated models (useful in tests)."""
        candidates: list[FailoverCandidate] = []
        models: list[Model] = []
        prebound: dict[int, Model] = {}
        settings_map: dict[int, dict | None] = {}
        for idx, entry in enumerate(entries):
            if len(entry) == 3:
                cand_spec, model, settings = entry
                settings_map[idx] = settings
            else:
                cand_spec, model = entry
            group = 0 if account_rotation else idx
            candidates.append(
                FailoverCandidate(
                    cand_spec,
                    group=group,
                    is_account_rotation=account_rotation and len(entries) > 1,
                )
            )
            models.append(model)
            prebound[idx] = model
        return cls(
            spec,
            candidates,
            models,
            prebound_models=prebound,
            candidate_settings=settings_map,
        )


def unwrap_failover(model):
    """Return the active inner model for a `FailoverModel`, else `model` unchanged."""
    while isinstance(model, FailoverModel):
        model = model.active_model
    return model
