"""Compact for a smaller backup model while the current plan can still pay for it.

When a plan runs out, a fallback chain or the profile's rate-limit backups move the
session to another model. If the history doesn't fit there, that model has to
summarize what it can't read whole, so tool output is clipped hard; an agent that
keeps its own context (`antigravity:`, `grok:`) can't compact pcode's history at all.
So once the current plan is nearly used up, the session compacts at the size its
next backup would, on the model that can still read all of it.

`AutoCompaction` asks before each request of a turn, and `watch_quota` while the
session is idle.
"""

from __future__ import annotations

import asyncio
import logging
from dataclasses import dataclass

from pcode.auto_model import Budget, watch_budget
from pcode.compaction import compaction_trigger
from pcode.fallback_chains import (
    FailoverCandidate,
    expand_profile_fallbacks,
    find_failover_model,
)

logger = logging.getLogger(__name__)

# Enough left to write a summary with other sessions still working: readings are
# up to five minutes old (`auto_model.FRESH_SECONDS`).
LOW_PERCENT = 10
# How often an idle session checks.
CHECK_SECONDS = 60


@dataclass(frozen=True)
class NextBackup:
    """The backup a session is about to move to."""

    model: str
    window: int
    budget: Budget

    def threshold(self, limit: int | None) -> int:
        """The size to compact at so the history fits the backup; `limit` is the user's cap."""
        return compaction_trigger(self.window, 0, limit)

    @property
    def notice(self) -> str:
        return (
            f"Compacting context to fit {self.model}, the next backup: "
            f"this plan has {self.budget.text()}…"
        )


# Windows already looked up, by spec: some providers only tell over the network.
_windows: dict[str, int] = {}


async def next_backup(model, spec: str) -> NextBackup | None:
    """The backup `model` (named `spec`) gives way to soon, or None while its plan has room."""
    try:
        return await _next_backup(model, spec)
    except Exception:  # noqa: BLE001 - looking ahead must not fail the turn at hand.
        logger.warning("Could not look for a backup model to fit", exc_info=True)
        return None


async def _next_backup(model, spec: str) -> NextBackup | None:
    current, backups = await asyncio.to_thread(_upcoming, model, spec)
    if not backups:
        return None
    budget = await asyncio.to_thread(watch_budget, current)
    if budget.left is None or budget.left > LOW_PERCENT:
        return None
    for candidate in backups:
        theirs = await asyncio.to_thread(watch_budget, candidate.spec)
        # Used up too, or another model on the very plan that is running out.
        if theirs.left == 0 or theirs == budget:
            continue
        try:
            window = await _window(candidate.spec)
        except Exception:  # noqa: BLE001 - not signed in, say: failover passes over it too.
            logger.info("Backup %s can't be used; looking past it", candidate.spec, exc_info=True)
            continue
        return NextBackup(candidate.spec, window, budget) if window else None
    return None


def _upcoming(model, spec: str) -> tuple[str, list[FailoverCandidate]]:
    """The spec answering now, and what would take over from it, in order."""
    from pcode.models import resolve_latest
    from pcode.profiles import active_profile_fallback_models

    known, rest = [spec], []
    if (failover := find_failover_model(model)) is not None:
        known = [candidate.spec for candidate in failover.candidates]
        spec = known[failover.active_index]
        rest = list(failover.candidates[failover.active_index + 1 :])
    rest += expand_profile_fallbacks(active_profile_fallback_models(), exclude_specs=known)
    return resolve_latest(spec), rest


async def _window(spec: str) -> int | None:
    """`spec`'s context window. Raises when the model can't be used here."""
    if (known := _windows.get(spec)) is not None:
        return known
    from pcode.agent import resolve_candidate_model
    from pcode.model_metadata import context_window, refresh_context
    from pcode.models import resolve_latest

    # The model itself, not its name: Codex reports windows only to a signed-in client.
    model = resolve_candidate_model(resolve_latest(spec), side=True)
    try:
        await refresh_context(model)
        window = context_window(model)
    finally:
        if callable(retire := getattr(model, "retire", None)):
            retire()
    if window is not None:
        _windows[spec] = window
    return window


async def watch_quota(controller) -> None:
    """Keep an idle session's conversation small enough for the backup it is about to need."""
    tried = None
    while True:
        await asyncio.sleep(CHECK_SECONDS)
        tried = await compact_idle(controller, tried)


async def compact_idle(controller, tried: list | None = None) -> list | None:
    """Start compacting an idle conversation too big for its next backup.

    `tried` is the history last compacted here, which isn't tried again: a
    failure would otherwise repeat every minute. Returns what to pass next time.
    """
    from pcode.activity import SYSTEM_COMMAND_LABELS
    from pcode.antigravity import unwrap
    from pcode.compaction import context_estimate

    runtime = controller.runtime
    history = getattr(runtime, "history", None)
    if not history or history is tried or not controller.at_rest():
        return tried
    if not getattr(runtime, "auto_compact", False) or runtime.recovery_blocked:
        return tried
    # An agent that keeps its own context compacts that, not what a backup is sent.
    if unwrap(runtime.agent.model) is not None:
        return tried
    if (backup := await runtime.next_backup()) is None:
        return tried
    # The user may have sent something, or moved elsewhere, meanwhile.
    if runtime is not controller.runtime or runtime.history is not history:
        return tried
    if not controller.at_rest():
        return tried
    if context_estimate(history) < backup.threshold(runtime.auto_compact_limit):
        return tried
    controller.start_history_task(
        runtime.compact(backup=backup),
        label=SYSTEM_COMMAND_LABELS["/compact"],
        detail="",
        status="Compacting context…",
        note=f"{backup.notice} Ctrl+C cancels.",
        done=lambda result: result.description(),
        cancelled="Compaction cancelled; history unchanged.",
        failed="Compaction failed",
        keep_queue=True,
    )
    return history
