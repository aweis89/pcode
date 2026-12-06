"""`/usage`: plan limits and spend for the Claude Code, Codex, and Antigravity logins.

All three come from the logins pcode already runs on, so no admin key is involved:

- Claude: Claude Code's own `/usage`, run headless (`claude -p /usage`). The
  CLI answers from its own login; pcode never reads Claude Code's token.
- Codex: `GET chatgpt.com/backend-api/wham/usage`, an undocumented endpoint the
  Codex CLI calls, through the Codex provider's auth, which injects the token,
  refreshes it on a 401, and never writes the Codex CLI's `auth.json`.
- Antigravity: `agy -p /usage --output-format json`, run headless. The CLI
  answers from its own login without a model turn.
"""

import asyncio
import contextlib
import json
import math
import os
import re
import selectors
import shutil
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import httpx2

USAGE_JSON_COMMAND = "--usage-json"
CODEX_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
TIMEOUT = httpx2.Timeout(15, connect=5)
CLAUDE_USAGE_ARGS = (
    "-p",
    "/usage",
    "--output-format",
    "stream-json",
    "--verbose",
    "--no-session-persistence",
)
CLAUDE_USAGE_TIMEOUT = 30
CLAUDE_AUTH_STATUS_TIMEOUT = 2.0
ANTIGRAVITY_USAGE_ARGS = ("-p", "/usage", "--output-format", "json")
ANTIGRAVITY_USAGE_TIMEOUT = 15
ANTIGRAVITY_WINDOW_LABELS = {"5h": "5h", "weekly": "Weekly"}
# The CLI's report continues with a local breakdown of what drove usage.
CLAUDE_BREAKDOWN_HEADING = "What's contributing"
CODEX_WINDOW_LABELS = {5 * 3600: "Session (5h)", 7 * 86400: "Weekly"}
USAGE_PROVIDERS = ("claude", "openai-codex", "antigravity")
_PROVIDER_TITLES = {
    "claude": "Claude Code",
    "openai-codex": "Codex",
    "antigravity": "Antigravity",
}


class UsageUnavailable(Exception):
    """A provider's usage could not be read; the message says why."""

    def __init__(self, message: str, *, email: str | None = None, timed_out: bool = False) -> None:
        super().__init__(message)
        self.email = _clean_email(email)
        self.timed_out = timed_out


def usage_provider_for(model: str | None) -> str | None:
    """The `/usage` provider for `model`, or None if it is not a subscription provider."""
    provider = (model or "").partition(":")[0]
    return provider if provider in USAGE_PROVIDERS else None


def usage_report(provider: str | None = None) -> list[str]:
    """Transcript lines for one provider, or all of them; one failing never hides another."""
    lines: list[str] = []
    all_sources: tuple[tuple[str, str, Callable[[], list[str]]], ...] = (
        ("claude", "Claude Code", claude_usage),
        ("openai-codex", "Codex", codex_usage),
        ("antigravity", "Antigravity", antigravity_usage),
    )
    if provider is None or provider == "all":
        sources = all_sources
    elif provider in USAGE_PROVIDERS:
        sources = tuple(entry for entry in all_sources if entry[0] == provider)
    else:
        raise ValueError(f"Unknown usage provider: {provider!r}")
    for _key, title, fetch in sources:
        try:
            body = fetch()
        except UsageUnavailable as error:
            body = [str(error)]
        lines.append(title)
        lines.extend(f"  {line}" for line in body)
    if provider is None or provider == "all":
        total = total_usage_summary()
        if (usd := total.get("api_equivalent_usd")) and usd > 0:
            headline = _format_api_equivalent(
                float(usd), partial=bool(total.get("api_equivalent_partial"))
            )
            by_provider = total.get("by_provider") or {}
            breakdown_parts = [
                f"{_PROVIDER_TITLES[key]} {_format_api_amount(float(amount))}"
                for key in USAGE_PROVIDERS
                if (amount := by_provider.get(key)) and amount > 0
            ]
            if len(breakdown_parts) >= 2:
                headline += f" ({' · '.join(breakdown_parts)})"
            lines.append("All-time total")
            lines.append(f"  {headline}")
    return lines


# Claude Code

_CLAUDE_SESSION_RE = re.compile(r"^current session:\s*(\d+(?:\.\d+)?)%\s*used\b", re.IGNORECASE)
_CLAUDE_WEEKLY_ALL_RE = re.compile(
    r"^current week\s*\(all models\):\s*(\d+(?:\.\d+)?)%\s*used\b", re.IGNORECASE
)
_CLAUDE_WEEKLY_ANY_RE = re.compile(
    r"^current week(?:\s*\([^)]*\))?:\s*(\d+(?:\.\d+)?)%\s*used\b", re.IGNORECASE
)
_CLAUDE_RESETS_RE = re.compile(r"\bresets\s+(.+?)\s*$", re.IGNORECASE)
_CLAUDE_TZ_RE = re.compile(r"^(.*?)\s*\(([^()]+)\)\s*$")
_CLAUDE_DATE_TIME_RE = re.compile(
    r"^([A-Za-z]+)\s+(\d{1,2})(?:\s*(?:,|at)\s*|\s+)(\d{1,2})(?::(\d{2}))?\s*(am|pm)$",
    re.IGNORECASE,
)
_CLAUDE_TIME_ONLY_RE = re.compile(r"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)$", re.IGNORECASE)
_CLAUDE_RELATIVE_RE = re.compile(
    r"^in\s+(?:(\d+)\s*d)?\s*(?:(\d+)\s*h)?\s*(?:(\d+)\s*m)?$",
    re.IGNORECASE,
)
_MONTHS = {
    "jan": 1,
    "feb": 2,
    "mar": 3,
    "apr": 4,
    "may": 5,
    "jun": 6,
    "jul": 7,
    "aug": 8,
    "sep": 9,
    "oct": 10,
    "nov": 11,
    "dec": 12,
}


def _to_24h(hour: int, meridiem: str) -> int | None:
    if not 1 <= hour <= 12:
        return None
    is_pm = meridiem.lower() == "pm"
    if hour == 12:
        return 12 if is_pm else 0
    return hour + 12 if is_pm else hour


_CLAUDE_MAX_RESET_SECONDS = 35 * 86400


def _local_or_zone_timestamp(
    year: int, month: int, day: int, hour: int, minute: int, tz: ZoneInfo | None, fold: int
) -> float | None:
    try:
        if tz is not None:
            return datetime(year, month, day, hour, minute, tzinfo=tz, fold=fold).timestamp()
        return datetime(year, month, day, hour, minute, fold=fold).astimezone().timestamp()
    except ValueError:
        return None


def _parse_claude_reset(line: str, now: float | None = None) -> float | None:
    """Parse Claude Code's `· resets Oct 19 at 6pm (America/Los_Angeles)` into epoch seconds."""
    resets_match = _CLAUDE_RESETS_RE.search(line)
    if not resets_match:
        return None
    text = resets_match.group(1).strip()
    tz: ZoneInfo | None = None
    if tz_match := _CLAUDE_TZ_RE.match(text):
        text = tz_match.group(1).strip()
        try:
            tz = ZoneInfo(tz_match.group(2).strip())
        except ZoneInfoNotFoundError, ValueError:
            return None

    now_ts = time.time() if now is None else now
    ref = (
        datetime.fromtimestamp(now_ts, tz)
        if tz is not None
        else datetime.fromtimestamp(now_ts).astimezone()
    )

    if rel_match := _CLAUDE_RELATIVE_RE.match(text):
        days = int(rel_match.group(1) or 0)
        hours = int(rel_match.group(2) or 0)
        minutes = int(rel_match.group(3) or 0)
        total = days * 86400 + hours * 3600 + minutes * 60
        return now_ts + total if total > 0 else None

    if dt_match := _CLAUDE_DATE_TIME_RE.match(text):
        month = _MONTHS.get(dt_match.group(1)[:3].lower())
        day = int(dt_match.group(2))
        hour24 = _to_24h(int(dt_match.group(3)), dt_match.group(5))
        minute = int(dt_match.group(4) or 0)
        if month is None or hour24 is None or not 0 <= minute <= 59:
            return None
        candidates: list[float] = []
        for year_offset in (0, 1):
            for fold in (0, 1):
                ts = _local_or_zone_timestamp(
                    ref.year + year_offset, month, day, hour24, minute, tz, fold
                )
                if ts is not None and 0 < ts - now_ts <= _CLAUDE_MAX_RESET_SECONDS:
                    candidates.append(ts)
        return min(candidates) if candidates else None

    if time_match := _CLAUDE_TIME_ONLY_RE.match(text):
        hour24 = _to_24h(int(time_match.group(1)), time_match.group(3))
        minute = int(time_match.group(2) or 0)
        if hour24 is None or not 0 <= minute <= 59:
            return None
        candidates = []
        for day_offset in (0, 1):
            target_date = ref.date() + timedelta(days=day_offset)
            for fold in (0, 1):
                ts = _local_or_zone_timestamp(
                    target_date.year, target_date.month, target_date.day, hour24, minute, tz, fold
                )
                if ts is not None and ts > now_ts:
                    candidates.append(ts)
        return min(candidates) if candidates else None

    return None


def _clean_email(value: object) -> str | None:
    if not isinstance(value, str):
        return None
    cleaned = value.strip()
    if not cleaned or any(ch.isspace() for ch in cleaned):
        return None
    local, sep, domain = cleaned.partition("@")
    if not sep or not local or not domain or "@" in domain:
        return None
    return cleaned


def _claude_executable() -> tuple[str, dict[str, str]]:
    from pcode.models import claude_sdk_installed

    if not claude_sdk_installed():
        from pcode.claude_sdk import MISSING_SDK

        raise UsageUnavailable(MISSING_SDK)
    from pcode.claude_sdk import LOGIN_ENV, cli_path

    executable = cli_path()
    if executable is None:
        raise UsageUnavailable("Claude Code (`claude`) was not found.")
    # Scrubbed as `claude:` requests are, so an API key cannot answer for the
    # plan; and a `claude` found on PATH must not update itself mid-command.
    env = {**os.environ, **LOGIN_ENV, "DISABLE_AUTOUPDATER": "1"}
    return executable, env


_CLAUDE_COST_ONLY_PREFIXES = ("Total cost:", "Estimated cost:")
_ZERO_DECIMAL_CURRENCIES = frozenset(
    {
        "BIF",
        "CLP",
        "DJF",
        "GNF",
        "JPY",
        "KMF",
        "KRW",
        "MGA",
        "PYG",
        "RWF",
        "UGX",
        "VND",
        "VUV",
        "XAF",
        "XOF",
        "XPF",
    }
)
_CURRENCY_SYMBOLS = {"USD": "$", "EUR": "€", "GBP": "£", "JPY": "¥"}


def _finite_number(value: object) -> float | None:
    if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value):
        return float(value)
    return None


def _currency_code(value: object) -> str:
    if isinstance(value, str):
        cleaned = value.strip().upper()
        if len(cleaned) == 3 and cleaned.isascii() and cleaned.isalpha():
            return cleaned
    return "USD"


def _minor_to_major(minor: float, currency: str) -> float:
    decimals = 0 if currency in _ZERO_DECIMAL_CURRENCIES else 2
    return round(minor / (10**decimals), decimals)


def _format_money(amount: float, currency: str) -> str:
    decimals = 0 if currency in _ZERO_DECIMAL_CURRENCIES else 2
    symbol = _CURRENCY_SYMBOLS.get(currency)
    if symbol is not None:
        return f"{symbol}{amount:,.{decimals}f}"
    return f"{amount:,.{decimals}f} {currency}"


def _next_month_utc_timestamp(now: float) -> float:
    """UTC midnight on the 1st of the next calendar month (when monthly caps reset)."""
    dt = datetime.fromtimestamp(now, tz=UTC)
    year, month = (dt.year + 1, 1) if dt.month == 12 else (dt.year, dt.month + 1)
    return datetime(year, month, 1, tzinfo=UTC).timestamp()


def _parse_claude_output(stdout: str) -> tuple[dict | None, dict | None]:
    """Parse `claude -p /usage` output (NDJSON stream-json or single JSON object)."""
    result_event: dict | None = None
    usage_report: dict | None = None
    for raw_line in stdout.split("\n"):
        line = raw_line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        if isinstance(obj.get("usage_report"), dict):
            usage_report = obj["usage_report"]
        event_type = obj.get("type")
        if event_type == "result":
            result_event = obj
        elif result_event is None and isinstance(obj.get("result"), str):
            result_event = obj
    if result_event is None and stdout.strip():
        try:
            obj = json.loads(stdout)
        except ValueError:
            obj = None
        if isinstance(obj, dict):
            result_event = obj
            if isinstance(obj.get("usage_report"), dict):
                usage_report = obj["usage_report"]
    return result_event, usage_report


def _fetch_claude_report(
    *, executable: str | None = None, env: dict[str, str] | None = None
) -> tuple[str, dict | None]:
    """Run `claude -p /usage` headless and return `(report_text, usage_report)`."""
    if executable is None or env is None:
        executable, env = _claude_executable()
    try:
        result = subprocess.run(
            # No setting sources: a user or project hook has no business here.
            [executable, *CLAUDE_USAGE_ARGS, "--setting-sources", ""],
            capture_output=True,
            text=True,
            timeout=CLAUDE_USAGE_TIMEOUT,
            stdin=subprocess.DEVNULL,
            cwd=tempfile.gettempdir(),
            env=env,
        )
    except subprocess.TimeoutExpired:
        raise UsageUnavailable("Claude Code did not answer in time.", timed_out=True) from None
    except OSError as error:
        raise UsageUnavailable(f"Could not run Claude Code ({type(error).__name__}).") from None
    data, usage_report = _parse_claude_output(result.stdout)
    if not isinstance(data, dict) or not isinstance(data.get("result"), str):
        detail = (result.stderr or "").strip().splitlines()[:1]
        reason = f": {detail[0]}" if detail else ""
        raise UsageUnavailable(f"Claude Code's /usage failed (exit {result.returncode}){reason}.")
    if data.get("is_error"):
        first = data["result"].strip().splitlines()[:1]
        raise UsageUnavailable(first[0] if first else "Claude Code's /usage failed.")
    return data["result"], usage_report


def _start_claude_auth_status(executable: str, env: dict[str, str]) -> subprocess.Popen[str] | None:
    """Launch `claude auth status --json` in parallel; returns None if spawn fails."""
    try:
        return subprocess.Popen(
            [executable, "auth", "status", "--json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            stdin=subprocess.DEVNULL,
            cwd=tempfile.gettempdir(),
            env=env,
        )
    except OSError:
        return None


def _read_claude_email(process: subprocess.Popen[str]) -> str | None:
    """Collect the logged-in email from a running `claude auth status --json` process."""
    try:
        stdout, _ = process.communicate(timeout=CLAUDE_AUTH_STATUS_TIMEOUT)
        data = json.loads(stdout)
    except OSError, subprocess.SubprocessError, ValueError:
        return None
    if not isinstance(data, dict) or data.get("loggedIn") is not True:
        return None
    return _clean_email(data.get("email"))


def _reap_process(process: subprocess.Popen[str] | None) -> None:
    if process is None:
        return
    try:
        if process.poll() is None:
            with contextlib.suppress(OSError):
                process.kill()
        with contextlib.suppress(OSError, subprocess.SubprocessError):
            process.wait(timeout=1.0)
    finally:
        if process.stdout is not None:
            with contextlib.suppress(OSError):
                process.stdout.close()


def _extract_claude_structured(
    usage_report: dict | None,
) -> tuple[list[dict], dict | None]:
    """Extract structured rate-limit windows and monthly spend from `usage_report`."""
    rate_limits = usage_report.get("rate_limits") if isinstance(usage_report, dict) else None
    if not isinstance(rate_limits, dict):
        return [], None

    windows: list[dict] = []
    raw_limits = rate_limits.get("limits")
    if isinstance(raw_limits, list):
        session_pct: int | None = None
        session_reset: float | None = None
        weekly_all_pct: int | None = None
        weekly_all_reset: float | None = None
        weekly_any_pct: int | None = None
        weekly_any_reset: float | None = None
        for entry in raw_limits:
            if not isinstance(entry, dict):
                continue
            pct = _finite_number(entry.get("percent"))
            if pct is None:
                continue
            kind = entry.get("kind")
            group = entry.get("group")
            reset_at = _iso_timestamp(entry.get("resets_at"))
            if session_pct is None and kind == "session":
                session_pct = _clamp_percent(pct)
                session_reset = reset_at
            elif weekly_all_pct is None and kind == "weekly_all":
                weekly_all_pct = _clamp_percent(pct)
                weekly_all_reset = reset_at
            elif weekly_any_pct is None and (
                (isinstance(kind, str) and kind.startswith("weekly")) or group == "weekly"
            ):
                weekly_any_pct = _clamp_percent(pct)
                weekly_any_reset = reset_at
        if session_pct is not None:
            item: dict = {"key": "5h", "label": "5h", "used_percent": session_pct}
            if session_reset is not None:
                item["reset_at"] = session_reset
            windows.append(item)
        if weekly_all_pct is not None:
            weekly_pct, weekly_reset = weekly_all_pct, weekly_all_reset
        else:
            weekly_pct, weekly_reset = weekly_any_pct, weekly_any_reset
        if weekly_pct is not None:
            item = {"key": "weekly", "label": "wk", "used_percent": weekly_pct}
            if weekly_reset is not None:
                item["reset_at"] = weekly_reset
            windows.append(item)

    extra_spend: dict | None = None
    extra = rate_limits.get("extra_usage")
    if isinstance(extra, dict) and extra.get("is_enabled") is True:
        raw_limit = extra.get("monthly_limit")
        limit_minor = _finite_number(raw_limit)
        raw_used = extra.get("used_credits")
        used_minor = _finite_number(raw_used)
        if used_minor is None and raw_used is None and limit_minor is not None and limit_minor > 0:
            used_minor = 0.0
        if used_minor is not None and used_minor >= 0:
            currency = _currency_code(extra.get("currency"))
            used_amount = _minor_to_major(used_minor, currency)
            reset_at = _iso_timestamp(extra.get("resets_at"))
            if limit_minor is not None and limit_minor > 0:
                limit_amount = _minor_to_major(limit_minor, currency)
                utilization = _finite_number(extra.get("utilization"))
                raw_pct = (
                    utilization if utilization is not None else (used_minor / limit_minor) * 100.0
                )
                pct = _clamp_percent(raw_pct)
                if used_minor < limit_minor:
                    pct = min(99, pct)
                extra_spend = {
                    "used_amount": used_amount,
                    "limit_amount": limit_amount,
                    "used_percent": pct,
                    "currency": currency,
                    "reset_at": reset_at,
                }
            elif raw_limit is None:
                extra_spend = {
                    "used_amount": used_amount,
                    "limit_amount": None,
                    "used_percent": None,
                    "currency": currency,
                    "reset_at": reset_at,
                }

    return windows, extra_spend


def _parse_claude_text_windows(report: str, now: float | None = None) -> list[dict]:
    """Fallback parser for session/weekly limits in Claude Code's plain-text `/usage`."""
    section = report.split(CLAUDE_BREAKDOWN_HEADING, 1)[0]
    session_pct: int | None = None
    session_reset: float | None = None
    weekly_all_pct: int | None = None
    weekly_all_reset: float | None = None
    weekly_any_pct: int | None = None
    weekly_any_reset: float | None = None
    for raw_line in section.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if session_pct is None and (match := _CLAUDE_SESSION_RE.match(line)):
            session_pct = _clamp_percent(float(match.group(1)))
            session_reset = _parse_claude_reset(line, now=now)
        elif weekly_all_pct is None and (match := _CLAUDE_WEEKLY_ALL_RE.match(line)):
            weekly_all_pct = _clamp_percent(float(match.group(1)))
            weekly_all_reset = _parse_claude_reset(line, now=now)
        elif weekly_any_pct is None and (match := _CLAUDE_WEEKLY_ANY_RE.match(line)):
            weekly_any_pct = _clamp_percent(float(match.group(1)))
            weekly_any_reset = _parse_claude_reset(line, now=now)
    windows: list[dict] = []
    if session_pct is not None:
        item: dict = {"key": "5h", "label": "5h", "used_percent": session_pct}
        if session_reset is not None:
            item["reset_at"] = session_reset
        windows.append(item)
    if weekly_all_pct is not None:
        weekly_pct, weekly_reset = weekly_all_pct, weekly_all_reset
    else:
        weekly_pct, weekly_reset = weekly_any_pct, weekly_any_reset
    if weekly_pct is not None:
        item = {"key": "weekly", "label": "wk", "used_percent": weekly_pct}
        if weekly_reset is not None:
            item["reset_at"] = weekly_reset
        windows.append(item)
    return windows


def _format_api_amount(usd: float, *, partial: bool = False) -> str:
    suffix = "+" if partial else ""
    if usd < 0.01:
        return f"<$0.01{suffix}"
    return f"~{_format_money(usd, 'USD')}{suffix}"


def _format_api_equivalent(usd: float, *, partial: bool = False) -> str:
    return f"{_format_api_amount(usd, partial=partial)} API value"


def attach_api_equivalents(
    summary: dict,
    *,
    now: float | None = None,
    ledger_path=None,
    profile_id: str | None = None,
    backfill: bool = True,
) -> dict:
    """Attach `api_equivalent_usd` (from pcode's local ledger) to 5h & weekly windows."""
    provider = summary.get("provider")
    if provider not in USAGE_PROVIDERS:
        return summary

    from pcode.usage_ledger import WINDOW_LENGTHS, ensure_backfilled, query_window_cost

    if backfill:
        ensure_backfilled(path=ledger_path, require_full=False)

    now_ts = time.time() if now is None else now

    def enrich(windows: list[dict], *, group_name: str | None = None) -> None:
        for window in windows:
            if not isinstance(window, dict):
                continue
            key = window.get("key")
            if key not in WINDOW_LENGTHS or "used_amount" in window:
                continue
            if "api_equivalent_usd" in window:
                continue
            cost = query_window_cost(
                provider=provider,
                window_key=key,
                reset_at=window.get("reset_at"),
                now=now_ts,
                profile_id=profile_id,
                group_name=group_name,
                path=ledger_path,
                backfill=False,
            )
            if cost is not None and cost.has_cost:
                # Preserve a positive floor so tiny sub-0.0001 non-zero usage renders
                # consistently as `<$0.01 API value` in both Python and Swift.
                window["api_equivalent_usd"] = max(0.0001, round(cost.usd, 4))
                if cost.partial:
                    window["api_equivalent_partial"] = True

    groups = summary.get("groups")
    if provider == "antigravity" and isinstance(groups, list) and groups:
        for group in groups:
            if isinstance(group, dict) and isinstance(group.get("windows"), list):
                enrich(group["windows"], group_name=str(group.get("name") or ""))
        if isinstance(groups[0], dict) and isinstance(groups[0].get("windows"), list):
            summary["windows"] = groups[0]["windows"]
    elif isinstance(summary.get("windows"), list):
        enrich(summary["windows"])

    return summary


def _annotate_claude_lines(lines: list[str], summary: dict) -> list[str]:
    by_key = {
        w.get("key"): w
        for w in summary.get("windows") or ()
        if isinstance(w, dict) and w.get("api_equivalent_usd") is not None
    }
    if not by_key:
        return lines
    annotated: list[str] = []
    seen: set[str] = set()
    has_weekly_all = any(_CLAUDE_WEEKLY_ALL_RE.match(line) for line in lines)
    for line in lines:
        key: str | None = None
        if "5h" in by_key and "5h" not in seen and _CLAUDE_SESSION_RE.match(line):
            key = "5h"
        elif "weekly" in by_key and "weekly" not in seen and _CLAUDE_WEEKLY_ALL_RE.match(line):
            key = "weekly"
        elif (
            not has_weekly_all
            and "weekly" in by_key
            and "weekly" not in seen
            and _CLAUDE_WEEKLY_ANY_RE.match(line)
        ):
            key = "weekly"
        if key is not None:
            seen.add(key)
            win = by_key[key]
            note = _format_api_equivalent(
                float(win["api_equivalent_usd"]),
                partial=bool(win.get("api_equivalent_partial")),
            )
            annotated.append(f"{line} ({note})")
        else:
            annotated.append(line)
    return annotated


def claude_usage() -> list[str]:
    """The plan limits Claude Code's own `/usage` reports, run headless.

    `claude -p /usage` answers locally from the CLI's login without a model
    turn, so pcode never reads Claude Code's token.
    """
    report, usage_report = _fetch_claude_report()
    now_ts = time.time()
    lines = claude_lines(report, usage_report=usage_report, now=now_ts)
    summary = attach_api_equivalents(
        claude_summary(report, now=now_ts, usage_report=usage_report), now=now_ts
    )
    return _annotate_claude_lines(lines, summary)


def claude_summary(
    report: str,
    now: float | None = None,
    *,
    email: str | None = None,
    usage_report: dict | None = None,
) -> dict:
    """Structured session/weekly/monthly summary from Claude Code's `/usage` output."""
    cleaned_email = _clean_email(email)
    structured_windows, extra_spend = _extract_claude_structured(usage_report)
    if (
        report.lstrip().startswith(_CLAUDE_COST_ONLY_PREFIXES)
        and not structured_windows
        and extra_spend is None
    ):
        summary: dict = {"provider": "claude", "windows": []}
        if cleaned_email:
            summary["email"] = cleaned_email
        return summary

    windows = structured_windows or _parse_claude_text_windows(report, now=now)

    if (
        extra_spend is not None
        and extra_spend["limit_amount"] is not None
        and extra_spend["used_percent"] is not None
    ):
        now_ts = time.time() if now is None else now
        key, label = ("extra_usage", "extra") if windows else ("monthly", "mo")
        reset_at = extra_spend.get("reset_at")
        if reset_at is None:
            reset_at = _next_month_utc_timestamp(now_ts)
        windows.append(
            {
                "key": key,
                "label": label,
                "used_percent": extra_spend["used_percent"],
                "reset_at": reset_at,
                "used_amount": extra_spend["used_amount"],
                "limit_amount": extra_spend["limit_amount"],
                "currency": extra_spend["currency"],
            }
        )

    summary = {"provider": "claude", "windows": windows}
    if cleaned_email:
        summary["email"] = cleaned_email
    return summary


def claude_usage_summary() -> dict:
    executable, env = _claude_executable()
    auth_proc = _start_claude_auth_status(executable, env)
    try:
        try:
            report, usage_report = _fetch_claude_report(executable=executable, env=env)
        except UsageUnavailable as error:
            if auth_proc is not None and (not error.timed_out or auth_proc.poll() is not None):
                if email := _read_claude_email(auth_proc):
                    raise UsageUnavailable(
                        str(error), email=email, timed_out=error.timed_out
                    ) from None
            raise
        email = _read_claude_email(auth_proc) if auth_proc is not None else None
        return attach_api_equivalents(
            claude_summary(report, email=email, usage_report=usage_report)
        )
    finally:
        _reap_process(auth_proc)


def claude_lines(
    report: str,
    *,
    usage_report: dict | None = None,
    now: float | None = None,
) -> list[str]:
    """The limits part of the CLI's report, without its local usage breakdown."""
    structured_windows, extra_spend = _extract_claude_structured(usage_report)
    is_cost_only = report.lstrip().startswith(_CLAUDE_COST_ONLY_PREFIXES)
    # Without a subscription login the CLI reports this session's cost instead.
    if is_cost_only and not structured_windows and extra_spend is None:
        return ["No Claude subscription login; run /login claude."]
    section = "" if is_cost_only else report.split(CLAUDE_BREAKDOWN_HEADING, 1)[0]
    lines = [line.strip() for line in section.splitlines() if line.strip()]
    if extra_spend is not None and not any(
        any(ch.isdigit() for ch in line)
        and any(token in line.lower() for token in ("spend limit", "monthly limit", "extra usage"))
        for line in lines
    ):
        has_rate_limits = bool(structured_windows) or any(
            _CLAUDE_SESSION_RE.match(line) or _CLAUDE_WEEKLY_ANY_RE.match(line) for line in lines
        )
        used_str = _format_money(extra_spend["used_amount"], extra_spend["currency"])
        if extra_spend["limit_amount"] is not None and extra_spend["used_percent"] is not None:
            limit_str = _format_money(extra_spend["limit_amount"], extra_spend["currency"])
            prefix = "Extra usage" if has_rate_limits else "Monthly limit"
            now_ts = time.time() if now is None else now
            resets = extra_spend.get("reset_at")
            if resets is None:
                resets = _next_month_utc_timestamp(now_ts)
            spend_line = f"{prefix}: {used_str} / {limit_str} ({extra_spend['used_percent']}% used)"
            if resets > now_ts:
                spend_line += f", resets in {duration(resets - now_ts)}"
            lines.append(spend_line)
        elif not has_rate_limits:
            lines.append(f"Monthly spend: {used_str} (no monthly limit)")
    return lines or ["No limits reported for this login."]


# Codex


def codex_usage() -> list[str]:
    data = _fetch_codex_sync()
    now_ts = time.time()
    summary = attach_api_equivalents(codex_summary(data), now=now_ts)
    return codex_lines(data, now=now_ts, api_equivalents=summary)


def _fetch_codex_sync() -> dict:
    try:
        return asyncio.run(_fetch_codex())
    except UsageUnavailable:
        raise
    except httpx2.HTTPError as error:
        raise UsageUnavailable(f"Request failed: {type(error).__name__}") from None
    except Exception as error:  # noqa: BLE001 - credential errors are the provider's own types.
        raise UsageUnavailable(str(error).split("\n")[0]) from None


def codex_summary(data: dict) -> dict:
    """Structured primary/secondary window summary from Codex's usage response."""
    details = data.get("rate_limit")
    windows: list[dict] = []
    if isinstance(details, dict):
        for key in ("primary_window", "secondary_window"):
            window = details.get(key)
            if not isinstance(window, dict):
                continue
            used = window.get("used_percent")
            if (
                not isinstance(used, (int, float))
                or isinstance(used, bool)
                or not math.isfinite(used)
            ):
                continue
            seconds = window.get("limit_window_seconds")
            valid_seconds = (
                isinstance(seconds, (int, float))
                and not isinstance(seconds, bool)
                and math.isfinite(seconds)
                and seconds > 0
            )
            if valid_seconds and seconds == 5 * 3600:
                win_key, label = "5h", "5h"
            elif valid_seconds and seconds == 7 * 86400:
                win_key, label = "weekly", "wk"
            elif valid_seconds:
                win_key = label = duration(seconds)
            elif key == "primary_window":
                win_key, label = "5h", "5h"
            else:
                win_key, label = "weekly", "wk"
            item: dict = {"key": win_key, "label": label, "used_percent": _clamp_percent(used)}
            reset_at = window.get("reset_at")
            if (
                isinstance(reset_at, (int, float))
                and not isinstance(reset_at, bool)
                and math.isfinite(reset_at)
                and reset_at > 0
            ):
                item["reset_at"] = float(reset_at)
            windows.append(item)
    summary: dict = {"provider": "openai-codex", "windows": windows}
    if email := _clean_email(data.get("email")):
        summary["email"] = email
    return summary


def codex_usage_summary() -> dict:
    return attach_api_equivalents(codex_summary(_fetch_codex_sync()))


async def _fetch_codex() -> dict:
    from pydantic_ai.providers.openai_codex import OpenAICodexProvider

    from pcode.codex_login import credential_source

    # The same route Codex model requests take: PCODE_LLM_PROXY when set.
    proxy = os.environ.get("PCODE_LLM_PROXY", "").strip()
    options = {"proxy": proxy, "trust_env": False} if proxy else {}
    async with httpx2.AsyncClient(timeout=TIMEOUT, **options) as client:
        source = credential_source()
        # Attaches the provider's auth to `client`; without a pcode login it
        # reads the Codex CLI's auth.json read-only.
        if source is not None:
            OpenAICodexProvider(credential_source=source, http_client=client)
        else:
            OpenAICodexProvider(http_client=client)
        try:
            response = await client.get(CODEX_USAGE_URL, headers={"Accept": "application/json"})
        except (httpx2.ConnectError, httpx2.ConnectTimeout, httpx2.ProxyError) as error:
            route = " through PCODE_LLM_PROXY" if proxy else ""
            raise UsageUnavailable(
                f"Could not reach chatgpt.com{route} ({type(error).__name__})."
            ) from None
    if response.status_code == 403 and "json" not in response.headers.get("content-type", ""):
        hint = "" if proxy else "; set PCODE_LLM_PROXY if chatgpt.com needs a proxy here"
        raise UsageUnavailable(f"chatgpt.com blocked the request (HTTP 403){hint}.")
    if response.status_code != 200:
        raise UsageUnavailable(f"The usage endpoint answered HTTP {response.status_code}.")
    return response.json()


def codex_lines(
    data: dict, now: float | None = None, *, api_equivalents: dict | None = None
) -> list[str]:
    now = time.time() if now is None else now
    lines = []
    if data.get("plan_type"):
        lines.append(f"Plan: {data['plan_type']}")
    by_key = {
        w.get("key"): w
        for w in (api_equivalents or {}).get("windows") or ()
        if isinstance(w, dict) and w.get("api_equivalent_usd") is not None
    }
    lines.extend(codex_window_lines(data.get("rate_limit"), "", now, api_by_key=by_key))
    for extra in data.get("additional_rate_limits") or ():
        name = extra.get("limit_name") or extra.get("metered_feature") or "Other"
        lines.extend(codex_window_lines(extra.get("rate_limit"), f"{name} ", now))
    credits = data.get("credits") or {}
    if credits.get("unlimited"):
        lines.append("Credits: unlimited")
    elif credits.get("has_credits") and credits.get("balance") is not None:
        lines.append(f"Credits: {credits['balance']}")
    spend = data.get("spend_control") or {}
    cap = spend.get("individual_limit")
    if cap:
        line = f"Spend: {cap.get('used')} of {cap.get('limit')} ({cap.get('used_percent', 0)}%)"
        lines.append(line + (", limit reached" if spend.get("reached") else ""))
    return lines or ["No limits reported for this login."]


def codex_window_lines(
    details: dict | None,
    prefix: str,
    now: float,
    *,
    api_by_key: dict[str, dict] | None = None,
) -> list[str]:
    lines = []
    for key in ("primary_window", "secondary_window"):
        window = (details or {}).get(key)
        if not window:
            continue
        seconds = window.get("limit_window_seconds") or 0
        label = CODEX_WINDOW_LABELS.get(seconds) or f"{duration(seconds)} window"
        line = percent_line(prefix + label, window.get("used_percent"), window.get("reset_at"), now)
        if api_by_key:
            win_key = (
                "5h"
                if seconds == 5 * 3600
                else "weekly"
                if seconds == 7 * 86400
                else ("5h" if key == "primary_window" else "weekly")
                if not seconds
                else None
            )
            if win_key and (win := api_by_key.get(win_key)):
                note = _format_api_equivalent(
                    float(win["api_equivalent_usd"]),
                    partial=bool(win.get("api_equivalent_partial")),
                )
                line += f" ({note})"
        lines.append(line)
    return lines


# Antigravity


def _run_antigravity_usage(
    executable: str, env: dict[str, str], timeout: float
) -> tuple[int, str, str]:
    """Run `agy -p /usage --output-format json`, bailing early if it asks to log in."""
    process = subprocess.Popen(
        [executable, *ANTIGRAVITY_USAGE_ARGS],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=tempfile.gettempdir(),
        env=env,
    )
    assert process.stdout is not None and process.stderr is not None
    stdout_chunks: list[bytes] = []
    stderr_chunks: list[bytes] = []
    selector = selectors.DefaultSelector()
    needle = b"authentication required"
    stderr_tail = b""
    deadline = time.monotonic() + timeout
    try:
        os.set_blocking(process.stdout.fileno(), False)
        os.set_blocking(process.stderr.fileno(), False)
        selector.register(process.stdout, selectors.EVENT_READ, "stdout")
        selector.register(process.stderr, selectors.EVENT_READ, "stderr")
        while selector.get_map():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(executable, timeout)
            events = selector.select(timeout=remaining)
            if not events:
                raise subprocess.TimeoutExpired(executable, timeout)
            for key, _ in events:
                try:
                    chunk = os.read(key.fd, 4096)
                except BlockingIOError:
                    continue
                if not chunk:
                    selector.unregister(key.fileobj)
                    continue
                if key.data == "stdout":
                    stdout_chunks.append(chunk)
                else:
                    stderr_chunks.append(chunk)
                    # Without a login, `agy -p` prints an auth URL and waits 60s on stdin.
                    window = stderr_tail + chunk.lower()
                    if needle in window:
                        raise UsageUnavailable("No Antigravity login; run /login antigravity.")
                    stderr_tail = window[-(len(needle) - 1) :]
        remaining = max(0.1, deadline - time.monotonic())
        returncode = process.wait(timeout=remaining)
    finally:
        selector.close()
        process.stdout.close()
        process.stderr.close()
        if process.poll() is None:
            process.kill()
            process.wait()
    stdout = b"".join(stdout_chunks).decode("utf-8", "replace")
    stderr = b"".join(stderr_chunks).decode("utf-8", "replace")
    return returncode, stdout, stderr


def _fetch_antigravity_data() -> dict:
    """Run `agy -p /usage --output-format json` and return the parsed payload."""
    from pcode.antigravity import COMMAND, child_env

    executable = shutil.which(COMMAND)
    if executable is None:
        raise UsageUnavailable(f"Antigravity CLI (`{COMMAND}`) was not found.")
    try:
        returncode, stdout, stderr = _run_antigravity_usage(
            executable, child_env(), ANTIGRAVITY_USAGE_TIMEOUT
        )
    except UsageUnavailable:
        raise
    except subprocess.TimeoutExpired:
        raise UsageUnavailable("Antigravity CLI did not answer in time.") from None
    except OSError as error:
        raise UsageUnavailable(f"Could not run Antigravity CLI ({type(error).__name__}).") from None
    try:
        data = json.loads(stdout)
    except ValueError:
        data = None
    if not isinstance(data, dict) or returncode != 0:
        detail = stderr.strip().splitlines()[:1]
        reason = f": {detail[0]}" if detail else ""
        raise UsageUnavailable(f"Antigravity's /usage failed (exit {returncode}){reason}.")
    status = data.get("status")
    if isinstance(status, str) and status.upper() not in ("", "SUCCESS"):
        raise UsageUnavailable(f"Antigravity's /usage failed ({status}).")
    return data


def antigravity_usage() -> list[str]:
    """The quota limits `agy -p /usage --output-format json` reports."""
    data = _fetch_antigravity_data()
    now_ts = time.time()
    summary = attach_api_equivalents(antigravity_summary(data), now=now_ts)
    return antigravity_lines(data, now=now_ts, api_equivalents=summary)


_WINDOW_ORDER = {"5h": 0, "weekly": 1}


def antigravity_summary(data: dict) -> dict:
    """Structured per-group quota summary from `agy -p /usage --output-format json`."""
    command = data.get("command")
    command_data = (
        command.get("data")
        if isinstance(command, dict) and isinstance(command.get("data"), dict)
        else None
    )
    raw_groups = command_data.get("groups") if command_data is not None else None
    groups: list[dict] = []
    if isinstance(raw_groups, list):
        for group in raw_groups:
            if not isinstance(group, dict):
                continue
            group_name = str(group.get("name") or "Models")
            windows: list[dict] = []
            for bucket in group.get("buckets") or ():
                if not isinstance(bucket, dict):
                    continue
                remaining = bucket.get("remaining_fraction")
                if (
                    not isinstance(remaining, (int, float))
                    or isinstance(remaining, bool)
                    or not math.isfinite(remaining)
                ):
                    continue
                window = bucket.get("window")
                window_str = window if isinstance(window, str) else ""
                if window_str == "5h":
                    win_key, label = "5h", "5h"
                elif window_str == "weekly":
                    win_key, label = "weekly", "wk"
                else:
                    fallback = window_str or str(bucket.get("name") or "limit")
                    win_key, label = fallback, fallback
                used_pct = _clamp_percent((1.0 - float(remaining)) * 100.0)
                item: dict = {"key": win_key, "label": label, "used_percent": used_pct}
                reset_at = _iso_timestamp(bucket.get("reset_time"))
                if reset_at is not None:
                    item["reset_at"] = reset_at
                windows.append(item)
            windows.sort(key=lambda item: _WINDOW_ORDER.get(item["key"], 99))
            if windows:
                groups.append({"name": group_name, "windows": windows})
    default_windows = groups[0]["windows"] if groups else []
    summary: dict = {"provider": "antigravity", "windows": default_windows, "groups": groups}
    email = _clean_email(data.get("email")) or (
        _clean_email(command_data.get("email")) if command_data is not None else None
    )
    if email:
        summary["email"] = email
    return summary


def antigravity_usage_summary() -> dict:
    return attach_api_equivalents(antigravity_summary(_fetch_antigravity_data()))


def _iso_timestamp(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return datetime.fromisoformat(value).timestamp()
    except ValueError:
        return None


def antigravity_lines(
    data: dict, now: float | None = None, *, api_equivalents: dict | None = None
) -> list[str]:
    """Format the quota groups from `agy -p /usage --output-format json`."""
    now = time.time() if now is None else now
    command = data.get("command")
    groups = (
        command.get("data", {}).get("groups")
        if isinstance(command, dict) and isinstance(command.get("data"), dict)
        else None
    )
    api_by_group: dict[tuple[str, str], dict] = {}
    for g in (api_equivalents or {}).get("groups") or ():
        if not isinstance(g, dict):
            continue
        g_name = str(g.get("name") or "Models")
        for w in g.get("windows") or ():
            if isinstance(w, dict) and w.get("api_equivalent_usd") is not None:
                api_by_group[(g_name, str(w.get("key") or ""))] = w
    lines: list[str] = []
    if isinstance(groups, list):
        for group in groups:
            if not isinstance(group, dict):
                continue
            group_name = group.get("name") or "Models"
            for bucket in group.get("buckets") or ():
                if not isinstance(bucket, dict):
                    continue
                window = bucket.get("window")
                window_str = window if isinstance(window, str) else None
                window_label = (
                    (ANTIGRAVITY_WINDOW_LABELS.get(window_str) if window_str else None)
                    or bucket.get("name")
                    or window_str
                    or "Limit"
                )
                remaining = bucket.get("remaining_fraction")
                used = (
                    max(0.0, min(100.0, (1.0 - float(remaining)) * 100.0))
                    if isinstance(remaining, (int, float))
                    and not isinstance(remaining, bool)
                    and math.isfinite(remaining)
                    else None
                )
                resets = _iso_timestamp(bucket.get("reset_time"))
                line = percent_line(f"{group_name} ({window_label})", used, resets, now)
                if window_str and (win := api_by_group.get((str(group_name), window_str))):
                    note = _format_api_equivalent(
                        float(win["api_equivalent_usd"]),
                        partial=bool(win.get("api_equivalent_partial")),
                    )
                    line += f" ({note})"
                lines.append(line)
    if lines:
        return lines
    response = data.get("response")
    if isinstance(response, str):
        fallback = [line.strip() for line in response.splitlines() if line.strip()]
        if fallback:
            return fallback
    return ["No limits reported for this login."]


def _clamp_percent(value: float) -> int:
    return round(max(0.0, min(100.0, float(value))))


def usage_summary(provider: str) -> dict:
    """Structured percentage summary for one subscription provider."""
    sources: dict[str, Callable[[], dict]] = {
        "claude": claude_usage_summary,
        "openai-codex": codex_usage_summary,
        "antigravity": antigravity_usage_summary,
    }
    fetch = sources.get(provider)
    if fetch is None:
        raise ValueError(f"Unknown usage provider: {provider!r}")
    return fetch()


def total_usage_summary(
    *,
    ledger_path=None,
    profile_id: str | None = None,
    backfill: bool = True,
) -> dict:
    """All-time estimated API value across subscription providers for the active profile."""
    from pcode.usage_ledger import query_total_cost

    total = query_total_cost(profile_id=profile_id, path=ledger_path, backfill=backfill)
    if total is None or not total.has_cost:
        return {"api_equivalent_usd": 0.0}
    payload: dict = {"api_equivalent_usd": max(0.0001, round(total.usd, 4))}
    if total.partial:
        payload["api_equivalent_partial"] = True
    if total.since_ts is not None:
        payload["since"] = round(total.since_ts, 3)
    by_provider = {
        provider: max(0.0001, round(amount, 4))
        for provider in USAGE_PROVIDERS
        if (amount := total.by_provider.get(provider, 0.0)) > 0.0
    }
    if by_provider:
        payload["by_provider"] = by_provider
    return payload


def print_usage_json(argv: list[str]) -> int:
    """Fast-path CLI entry for `pcode --usage-json <provider|total> [--profile <id>]`."""
    from pcode.profiles import ProfileNotFoundError, _parse_profile_flag, apply_profile_env

    profile_id, rest = _parse_profile_flag(argv)
    target = rest[0].strip() if len(rest) == 1 else ""
    allowed = (*USAGE_PROVIDERS, "total")
    if target not in allowed:
        print(
            f"Usage: pcode {USAGE_JSON_COMMAND} [{'|'.join(allowed)}] [--profile <id>]",
            file=sys.stderr,
        )
        return 2
    try:
        apply_profile_env(profile_id=profile_id, strict=profile_id is not None)
    except ProfileNotFoundError as error:
        print(str(error), file=sys.stderr)
        return 2
    if target == "total":
        print(json.dumps(total_usage_summary(), separators=(",", ":")))
        return 0
    try:
        payload = usage_summary(target)
    except UsageUnavailable as error:
        if error.email:
            print(
                json.dumps(
                    {"provider": target, "windows": [], "email": error.email},
                    separators=(",", ":"),
                )
            )
        print(str(error), file=sys.stderr)
        return 1
    print(json.dumps(payload, separators=(",", ":")))
    return 0


# Formatting


def percent_line(label: str, percent: float | None, resets: float | None, now: float) -> str:
    line = f"{label}: {percent:.0f}% used" if percent is not None else f"{label}: unknown"
    if resets is not None and resets > now:
        line += f", resets in {duration(resets - now)}"
    return line


def duration(seconds: float) -> str:
    minutes = int(seconds // 60)
    days, minutes = divmod(minutes, 1440)
    hours, minutes = divmod(minutes, 60)
    if days:
        return f"{days}d {hours}h" if hours else f"{days}d"
    if hours:
        return f"{hours}h {minutes}m" if minutes else f"{hours}h"
    return f"{max(minutes, 1)}m"
