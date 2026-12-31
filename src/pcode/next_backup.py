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
import time
from dataclasses import dataclass

from pcode.auto_model import Budget, watch_budget
from pcode.compaction import compaction_trigger
from pcode.fallback_chains import (
    FailoverCandidate,
    expand_profile_fallbacks,
    find_failover_model,
    unwrap_failover,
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

    def outgrown(self, runtime, tokens: int) -> bool:
        """Whether `runtime`'s conversation, now of `tokens`, is to be compacted for this backup.

        After a try that left it too big, only once it is a tenth bigger: what
        doesn't fit would otherwise be summarized again and again.
        """
        tried, size = getattr(runtime, "backup_tried", (None, 0))
        floor = int(size * 1.1) if tried == self._key(runtime) else 0
        return tokens >= max(self.threshold(runtime.auto_compact_limit), floor)

    def compacted(self, runtime, tokens: int) -> None:
        """Remember that a try at fitting this backup left the conversation at `tokens`."""
        runtime.backup_tried = (self._key(runtime), tokens)

    def _key(self, runtime) -> tuple:
        return getattr(runtime, "conversation_id", None), self.model

    @property
    def notice(self) -> str:
        return (
            f"Compacting context to fit {self.model}, the next backup: "
            f"this plan has {self.budget.text()}…"
        )


# Windows already looked up, by spec: some providers only tell over the network.
_windows: dict[str, int] = {}
# When to look again for a window that nobody could tell, and whether the model
# itself couldn't be used.
_unknown: dict[str, tuple[float, bool]] = {}
RETRY_SECONDS = 120


async def next_backup(model, spec: str, answering=None) -> NextBackup | None:
    """The backup that soon takes over from `spec`, or None while its plan has room.

    `model` is the session's, a fallback chain perhaps, and `answering` the one of
    its models (or a profile backup) that a request goes to.
    """
    try:
        return await _next_backup(model, spec, answering)
    except Exception:  # noqa: BLE001 - looking ahead must not fail the turn at hand.
        logger.warning("Could not look for a backup model to fit", exc_info=True)
        return None


async def _next_backup(model, spec: str, answering) -> NextBackup | None:
    current, backups = await asyncio.to_thread(_upcoming, model, spec, answering)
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


def _upcoming(model, spec: str, answering) -> tuple[str, list[FailoverCandidate]]:
    """The spec answering now, and what would take over from it, in order."""
    from pcode.models import resolve_latest
    from pcode.profiles import active_profile_fallback_models

    known, rest = [], []
    if (failover := find_failover_model(model)) is not None:
        known = [candidate.spec for candidate in failover.candidates]
        index = failover.active_index if answering is None else failover.index_of(answering)
        if index is not None:
            spec = known[index]
            rest = list(failover.candidates[index + 1 :])
    backups = expand_profile_fallbacks(
        active_profile_fallback_models(), exclude_specs=known, current_spec=spec
    )
    # On a profile backup already, only those after it are left.
    at = next((i for i, backup in enumerate(backups) if backup.spec == spec), -1)
    return resolve_latest(spec), rest + backups[at + 1 :]


async def _window(spec: str) -> int | None:
    """`spec`'s context window, None if nobody says. Raises if the model can't be used here."""
    if (known := _windows.get(spec)) is not None:
        return known
    again, unusable = _unknown.get(spec, (0.0, False))
    if time.monotonic() < again:
        if unusable:
            raise LookupError(f"{spec} could not be used a moment ago")
        return None
    try:
        window = await _look_up(spec)
    except Exception:
        _unknown[spec] = (time.monotonic() + RETRY_SECONDS, True)
        raise
    if window is None:
        _unknown[spec] = (time.monotonic() + RETRY_SECONDS, False)
    else:
        _windows[spec] = window
    return window


async def _look_up(spec: str) -> int | None:
    from pcode.agent import resolve_candidate_model
    from pcode.model_metadata import context_window, refresh_context
    from pcode.models import resolve_latest

    # The model itself, not its name: Codex reports windows only to a signed-in client.
    # Off the event loop, as its provider's SDK may be imported for it.
    model = await asyncio.to_thread(resolve_candidate_model, resolve_latest(spec), side=True)
    try:
        await refresh_context(model)
        return context_window(model)
    finally:
        if callable(retire := getattr(model, "retire", None)):
            retire()


async def watch_quota(controller) -> None:
    """Keep an idle session's conversation small enough for the backup it is about to need."""
    while True:
        await asyncio.sleep(CHECK_SECONDS)
        await compact_idle(controller)


async def compact_idle(controller) -> None:
    """Start compacting an idle conversation too big for its next backup."""
    from pcode.activity import SYSTEM_COMMAND_LABELS
    from pcode.antigravity import unwrap
    from pcode.compaction import context_estimate

    runtime = controller.runtime
    history = getattr(runtime, "history", None)
    if not history or not controller.at_rest() or runtime.recovery_blocked:
        return
    # An agent that keeps its own context compacts that, not what a backup is sent.
    agent = runtime.agent
    if not runtime.auto_compact or unwrap(unwrap_failover(agent.model)) is not None:
        return
    backup = await runtime.next_backup()
    # The user may have sent something, switched models or moved elsewhere meanwhile.
    if backup is None or not controller.at_rest() or runtime is not controller.runtime:
        return
    if runtime.agent is not agent or runtime.history is not history:
        return
    size = context_estimate(history)
    if not backup.outgrown(runtime, size):
        return
    # Counts as tried from the start: a failure isn't repeated every minute.
    backup.compacted(runtime, size)

    def done(result) -> str:
        backup.compacted(runtime, result.after)
        return result.description()

    controller.start_history_task(
        runtime.compact(backup=backup),
        label=SYSTEM_COMMAND_LABELS["/compact"],
        detail="",
        status="Compacting context…",
        note=f"{backup.notice} Ctrl+C cancels.",
        done=done,
        cancelled="Compaction cancelled; history unchanged.",
        failed="Compaction failed",
        keep_queue=True,
    )
