"""Turn the Claude Code CLI's plan rate-limit events and model swaps into one-line notices.

`claude:` sessions (`pcode.claude_sdk.session`) pass each `RateLimitEvent`'s
info here; the controller registers the notifier that flashes it. This module
sits outside `pcode.claude_sdk` and imports nothing heavy because the
controller loads it at startup, before the agent stack (tests/test_startup.py).

The limits are the account's, not a process's, so every warm CLI can report
the same change. State is kept per window (5-hour, weekly, ...): a window's
notice repeats only when its status or reset time moves, and a plain `allowed`
speaks only after that window warned, when it means the window reset.

The CLI also answers with another model than the one asked for when the
account's organization restricts it or a safeguard redirects the request.
"""

import re
import weakref
from collections.abc import Callable
from datetime import datetime, timedelta
from types import MethodType

# A weak reference, so a controller that was replaced (/attach, /detach) is
# not kept alive by having registered.
_notifier: Callable[[], Callable[[str], None] | None] | None = None
_model_notifier: Callable[[], Callable[[str], None] | None] | None = None
# (requested, served) pairs already warned about.
_swapped: set[tuple[str, str]] = set()
_last: dict[str | None, tuple[str, int | None]] = {}

_WINDOWS = {
    "five_hour": "5-hour",
    "seven_day": "weekly",
    "seven_day_opus": "weekly Opus",
    "seven_day_sonnet": "weekly Sonnet",
    "overage": "extra usage",
}


def _reference(notifier: Callable[[str], None] | None):
    if notifier is None:
        return None
    if isinstance(notifier, MethodType):
        return weakref.WeakMethod(notifier)
    return lambda: notifier


def set_notifier(notifier: Callable[[str], None] | None) -> None:
    """Send future plan-usage notices to `notifier` (the latest registration wins)."""
    global _notifier
    _notifier = _reference(notifier)


def set_model_notifier(notifier: Callable[[str], None] | None) -> None:
    """Send future model-swap warnings to `notifier` (the latest registration wins)."""
    global _model_notifier
    _model_notifier = _reference(notifier)


def reset() -> None:
    """Forget the notifiers and everything already reported (for tests)."""
    global _notifier, _model_notifier
    _notifier = _model_notifier = None
    _last.clear()
    _swapped.clear()


def _when(timestamp: int | None, now: datetime) -> str:
    if not timestamp:
        return ""
    at = datetime.fromtimestamp(timestamp)
    if at <= now:
        return ""
    clock = f"{at:%I:%M %p}".lstrip("0")
    if at.date() == now.date():
        return f"resets {clock}"
    if at - now < timedelta(days=6):
        return f"resets {at:%a} {clock}"
    return f"resets {at:%b} {at.day} {clock}"


def describe(info, now: datetime | None = None) -> str | None:
    """The notice for a `RateLimitInfo`, or None when there is nothing to say."""
    window = _WINDOWS.get(info.rate_limit_type or "", "usage")
    resets = _when(info.resets_at, now or datetime.now())
    tail = f"; {resets}" if resets else ""
    if info.status == "allowed_warning":
        if info.utilization is not None:
            return f"Claude: {round(info.utilization * 100)}% of {window} limit used{tail}."
        return f"Claude: nearing {window} limit{tail}."
    if info.status == "rejected":
        overage = " (now using extra usage)" if info.overage_status == "allowed" else ""
        return f"Claude: {window} limit reached{overage}{tail}."
    return None


def notice(info, now: datetime | None = None) -> str | None:
    """The notice for this event if it is news for its window, recording it."""
    window = info.rate_limit_type
    state = (info.status, info.resets_at)
    previous = _last.get(window)
    if state == previous:
        return None
    _last[window] = state
    if info.status == "allowed":
        if previous is None or previous[0] == "allowed":
            return None
        return f"Claude: {_WINDOWS.get(window or '', 'usage')} limit reset."
    return describe(info, now)


def report(info) -> None:
    """Pass a rate-limit change to the registered notifier, if it is news."""
    notifier = _notifier() if _notifier is not None else None
    if notifier is None:
        return
    text = notice(info)
    if text:
        notifier(text)


def _exact(model: str) -> str:
    """`model` without its context size (`[1m]`), snapshot date or `-0` minor version."""
    return re.sub(r"[-@]\d{8}$", "", model.partition("[")[0]).removesuffix("-0")


def report_model(requested: str, served: str | None) -> None:
    """Warn when `served` answers instead of `requested`, once for each such pair.

    A lead and its workers can share a model and be treated differently, so a
    normal answer in between is not news.
    """
    # An alias (`opus`, `claude-opus-latest`) names no exact model to compare.
    if not served or not requested.startswith("claude-") or requested.endswith("-latest"):
        return
    if _exact(served) == _exact(requested):
        return
    notifier = _model_notifier() if _model_notifier is not None else None
    if notifier is None or (requested, served) in _swapped:
        return
    _swapped.add((requested, served))
    notifier(
        f"Claude Code answered with {served}, not {requested}. Your organization's settings "
        "may restrict that model, or a safeguard redirected the request. "
        "Use /model to choose another."
    )
