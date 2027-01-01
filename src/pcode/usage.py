"""`/usage`: plan limits and spend for the Claude Code, Codex, Antigravity, and Grok logins.

They all come from the logins pcode already runs on, so no admin key is involved:

- Claude: Claude Code's own `/usage`, run headless (`claude -p /usage`), or for
  the app's polling the same limits over its control channel. The CLI answers
  from its own login; pcode never reads Claude Code's token.
- ChatGPT: `codex app-server` when the Codex CLI is installed and signed into
  the same ChatGPT account; otherwise a link to ChatGPT settings.
- Antigravity: `agy -p /usage --output-format json`, run headless. The CLI
  answers from its own login without a model turn.
- Grok: `grok usage --json`, which also answers from the CLI's own login.
"""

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

USAGE_JSON_COMMAND = "--usage-json"
CLAUDE_USAGE_ARGS = (
    "-p",
    "/usage",
    "--output-format",
    "stream-json",
    "--verbose",
    "--no-session-persistence",
)
# The same limits without `/usage`'s breakdown, which rereads a week of local
# transcripts: with many sessions that is seconds of CPU on every poll.
CLAUDE_LIMITS_ARGS = (
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--no-session-persistence",
)
CLAUDE_LIMITS_REQUEST = {
    "type": "control_request",
    "request_id": "limits",
    "request": {"subtype": "get_usage", "skip_behaviors": True},
}
CLAUDE_USAGE_TIMEOUT = 30
CLAUDE_LIMITS_TIMEOUT = 8  # Normally under a second; leaves the rest to `/usage`.
CLAUDE_AUTH_STATUS_TIMEOUT = 2.0
CODEX_COMMAND = "codex"
CODEX_APP_SERVER_ARGS = ("app-server", "--listen", "stdio://")
CODEX_USAGE_TIMEOUT = 10.0
CODEX_WINDOW_LABELS = {300: "5-hour limit", 10080: "Weekly limit"}
ANTIGRAVITY_USAGE_ARGS = ("-p", "/usage", "--output-format", "json")
ANTIGRAVITY_USAGE_TIMEOUT = 15
GROK_USAGE_ARGS = ("--no-auto-update", "usage", "--json")
# It starts Grok's background service first, which alone takes about 5 seconds.
GROK_USAGE_TIMEOUT = 25
ANTIGRAVITY_WINDOW_LABELS = {"5h": "5h", "weekly": "Weekly"}
# The CLI's report continues with a local breakdown of what drove usage.
CLAUDE_BREAKDOWN_HEADING = "What's contributing"
USAGE_PROVIDERS = ("claude", "openai-codex", "antigravity", "grok")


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
        ("openai-codex", "ChatGPT", codex_usage),
        ("antigravity", "Antigravity", antigravity_usage),
        ("grok", "Grok Build", grok_usage),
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
    *,
    executable: str | None = None,
    env: dict[str, str] | None = None,
    timeout: float = CLAUDE_USAGE_TIMEOUT,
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
            timeout=timeout,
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


def _fetch_claude_limits(executable: str, env: dict[str, str]) -> dict | None:
    """The CLI's limits as a `usage_report`, or None when it reports none this way.

    An older CLI, a login without limits, or a failed read all give None; the
    caller falls back to `/usage`, which also says what went wrong.
    """
    try:
        result = subprocess.run(
            [executable, *CLAUDE_LIMITS_ARGS, "--setting-sources", ""],
            capture_output=True,
            text=True,
            timeout=CLAUDE_LIMITS_TIMEOUT,
            input=json.dumps(CLAUDE_LIMITS_REQUEST) + "\n",
            cwd=tempfile.gettempdir(),
            env=env,
        )
    except OSError, subprocess.SubprocessError:
        return None
    for line in result.stdout.splitlines():
        try:
            report = json.loads(line)["response"]["response"]
        except ValueError, KeyError, TypeError:
            continue
        windows, spend = _extract_claude_structured(report)
        # Spend alone is a whole answer only when the CLI says there are no windows.
        if windows or (spend and report["rate_limits"].get("limits") == []):
            return report
    return None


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


def claude_usage() -> list[str]:
    """The plan limits Claude Code's own `/usage` reports, run headless.

    `claude -p /usage` answers locally from the CLI's login without a model
    turn, so pcode never reads Claude Code's token.
    """
    report, usage_report = _fetch_claude_report()
    return claude_lines(report, usage_report=usage_report)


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
            report, usage_report = "", _fetch_claude_limits(executable, env)
            if usage_report is None:
                # One budget for both: the app gives up on this command soon after it.
                report, usage_report = _fetch_claude_report(
                    executable=executable,
                    env=env,
                    timeout=CLAUDE_USAGE_TIMEOUT - CLAUDE_LIMITS_TIMEOUT,
                )
        except UsageUnavailable as error:
            if auth_proc is not None and (not error.timed_out or auth_proc.poll() is not None):
                if email := _read_claude_email(auth_proc):
                    raise UsageUnavailable(
                        str(error), email=email, timed_out=error.timed_out
                    ) from None
            raise
        email = _read_claude_email(auth_proc) if auth_proc is not None else None
        return claude_summary(report, email=email, usage_report=usage_report)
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


# ChatGPT

_CODEX_HINT_INSTALL = "Or install Codex CLI & run codex login"
_CODEX_HINT_LOGIN = "Or run codex login for live meters"
_CODEX_HINT_ACCOUNT = "Or sign Codex CLI into this account"
_CODEX_HINT_DEFAULT_LOGIN = "Live meters need a default login matching codex login"
_CODEX_HINT_UNREADABLE = "Could not read Codex CLI usage"
_CODEX_MAX_OUTPUT_BYTES = 1024 * 1024


def _is_codex_auth_error(error: object) -> bool:
    if not isinstance(error, dict):
        return False
    message = str(error.get("message") or "").lower()
    return any(token in message for token in ("401", "token_expired", "unauthorized", "sign in"))


def _check_codex_account(response: dict | None, expected_email: str) -> str:
    if not isinstance(response, dict) or "error" in response:
        return "error"
    result = response.get("result")
    account = result.get("account") if isinstance(result, dict) else None
    if not isinstance(account, dict) or account.get("type") != "chatgpt":
        return "logged_out"
    cli_email = _clean_email(account.get("email"))
    if cli_email is None:
        return "logged_out"
    if cli_email.casefold() != expected_email.casefold():
        return "mismatch"
    return "ok"


def _codex_app_server_fetch(
    executable: str,
    expected_email: str,
    *,
    timeout: float = CODEX_USAGE_TIMEOUT,
) -> tuple[dict | None, str | None]:
    """Read ChatGPT rate limits from `codex app-server` over stdio JSON-RPC.

    Returns `(result_dict, None)` on success, or `(None, manage_hint)` when the
    CLI is logged out, on a different account, or does not answer cleanly.
    """
    from importlib.metadata import PackageNotFoundError, version

    try:
        client_version = version("pcode")
    except PackageNotFoundError:
        client_version = "0.0.0"

    try:
        process = subprocess.Popen(
            [executable, *CODEX_APP_SERVER_ARGS],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            cwd=tempfile.gettempdir(),
        )
    except OSError:
        return None, _CODEX_HINT_UNREADABLE
    assert process.stdin is not None and process.stdout is not None
    selector = selectors.DefaultSelector()
    buffer = bytearray()
    total_read = 0
    deadline = time.monotonic() + timeout

    def send(payload: dict) -> bool:
        try:
            raw = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
            process.stdin.write(raw)
            process.stdin.flush()
            return True
        except OSError:
            return False

    def read_response(request_id: int) -> dict | None:
        nonlocal total_read
        while True:
            while (newline := buffer.find(b"\n")) != -1:
                line = bytes(buffer[:newline]).strip()
                del buffer[: newline + 1]
                if not line:
                    continue
                try:
                    msg = json.loads(line.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if isinstance(msg, dict) and msg.get("id") == request_id:
                    return msg
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not selector.select(timeout=remaining):
                return None
            try:
                chunk = os.read(process.stdout.fileno(), 4096)
            except BlockingIOError:
                continue
            except OSError:
                return None
            if not chunk:
                return None
            total_read += len(chunk)
            if total_read > _CODEX_MAX_OUTPUT_BYTES:
                return None
            buffer.extend(chunk)

    try:
        os.set_blocking(process.stdout.fileno(), False)
        selector.register(process.stdout, selectors.EVENT_READ)

        init_params = {"clientInfo": {"name": "pcode", "version": client_version}}
        if not send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": init_params}):
            return None, _CODEX_HINT_UNREADABLE
        init_resp = read_response(1)
        if not isinstance(init_resp, dict) or "error" in init_resp:
            return None, _CODEX_HINT_UNREADABLE
        if not send({"jsonrpc": "2.0", "method": "initialized"}):
            return None, _CODEX_HINT_UNREADABLE

        if not send(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "account/read",
                "params": {"refreshToken": False},
            }
        ):
            return None, _CODEX_HINT_UNREADABLE
        status = _check_codex_account(read_response(2), expected_email)
        if status == "mismatch":
            return None, _CODEX_HINT_ACCOUNT
        if status == "logged_out":
            return None, _CODEX_HINT_LOGIN
        if status != "ok":
            return None, _CODEX_HINT_UNREADABLE

        if not send({"jsonrpc": "2.0", "id": 3, "method": "account/rateLimits/read", "params": {}}):
            return None, _CODEX_HINT_UNREADABLE
        limits_resp = read_response(3)
        if (
            isinstance(limits_resp, dict)
            and "error" in limits_resp
            and _is_codex_auth_error(limits_resp["error"])
        ):
            if not send(
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "account/read",
                    "params": {"refreshToken": True},
                }
            ):
                return None, _CODEX_HINT_LOGIN
            refreshed_status = _check_codex_account(read_response(4), expected_email)
            if refreshed_status == "mismatch":
                return None, _CODEX_HINT_ACCOUNT
            if refreshed_status != "ok":
                return None, _CODEX_HINT_LOGIN
            if not send(
                {"jsonrpc": "2.0", "id": 5, "method": "account/rateLimits/read", "params": {}}
            ):
                return None, _CODEX_HINT_UNREADABLE
            limits_resp = read_response(5)

        if not isinstance(limits_resp, dict):
            return None, _CODEX_HINT_UNREADABLE
        if "error" in limits_resp:
            if _is_codex_auth_error(limits_resp["error"]):
                return None, _CODEX_HINT_LOGIN
            return None, _CODEX_HINT_UNREADABLE
        result = limits_resp.get("result")
        if not isinstance(result, dict):
            return None, _CODEX_HINT_UNREADABLE
        return result, None
    finally:
        selector.close()
        with contextlib.suppress(OSError):
            process.stdin.close()
        with contextlib.suppress(OSError):
            process.stdout.close()
        if process.poll() is None:
            with contextlib.suppress(OSError):
                process.terminate()
            try:
                process.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                with contextlib.suppress(OSError):
                    process.kill()
                with contextlib.suppress(OSError, subprocess.SubprocessError):
                    process.wait(timeout=1.0)


def _codex_usage_state() -> tuple[dict | None, str | None, str | None]:
    """Optional Codex CLI rate limits plus fallback hint for a signed-in ChatGPT login."""
    from pcode.accounts import configured_profiles
    from pcode.codex_login import stored_email

    if not configured_profiles("openai-codex"):
        raise UsageUnavailable("No ChatGPT login; run /login openai-codex.")
    pcode_email = _clean_email(stored_email())
    if pcode_email is None:
        return None, None, _CODEX_HINT_DEFAULT_LOGIN
    executable = shutil.which(CODEX_COMMAND)
    if executable is None:
        return None, pcode_email, _CODEX_HINT_INSTALL
    data, hint = _codex_app_server_fetch(executable, pcode_email)
    return data, pcode_email, hint


def codex_summary(data: dict, *, email: str | None = None) -> dict:
    """Structured quota windows from `codex app-server`'s `account/rateLimits/read`."""
    from pcode.diagnostics import CHATGPT_USAGE_URL

    rate_limits = data.get("rateLimits") if isinstance(data, dict) else None
    windows: list[dict] = []
    if isinstance(rate_limits, dict):
        for slot in ("primary", "secondary"):
            window = rate_limits.get(slot)
            if not isinstance(window, dict):
                continue
            used = _finite_number(window.get("usedPercent"))
            if used is None:
                continue
            mins = _finite_number(window.get("windowDurationMins"))
            valid_mins = mins is not None and mins > 0
            if valid_mins and round(mins) == 300:
                win_key, label = "5h", "5h"
            elif valid_mins and round(mins) == 10080:
                win_key, label = "weekly", "wk"
            elif valid_mins:
                win_key = label = duration(mins * 60)
            elif slot == "primary":
                win_key, label = "5h", "5h"
            else:
                win_key, label = "weekly", "wk"
            item: dict = {"key": win_key, "label": label, "used_percent": _clamp_percent(used)}
            reset_at = _finite_number(window.get("resetsAt"))
            if reset_at is not None and reset_at > 0:
                item["reset_at"] = reset_at
            windows.append(item)
    windows.sort(key=lambda item: _WINDOW_ORDER.get(item["key"], 99))
    summary: dict = {
        "provider": "openai-codex",
        "windows": windows,
        "manage_url": CHATGPT_USAGE_URL,
    }
    if cleaned := _clean_email(email):
        summary["email"] = cleaned
    return summary


def _codex_window_lines(snapshot: dict | None, prefix: str, now: float) -> list[str]:
    if not isinstance(snapshot, dict):
        return []
    lines: list[str] = []
    for slot in ("primary", "secondary"):
        window = snapshot.get(slot)
        if not isinstance(window, dict):
            continue
        used = _finite_number(window.get("usedPercent"))
        if used is None:
            continue
        mins = _finite_number(window.get("windowDurationMins"))
        valid_mins = mins is not None and mins > 0
        if valid_mins:
            label = CODEX_WINDOW_LABELS.get(round(mins)) or f"{duration(mins * 60)} window"
        else:
            label = "5-hour limit" if slot == "primary" else "Weekly limit"
        reset_at = _finite_number(window.get("resetsAt"))
        resets = reset_at if reset_at is not None and reset_at > 0 else None
        lines.append(percent_line(prefix + label, used, resets, now))
    return lines


def codex_lines(data: dict, now: float | None = None) -> list[str]:
    """Format `codex app-server`'s `account/rateLimits/read` response for `/usage`."""
    now = time.time() if now is None else now
    rate_limits = data.get("rateLimits") if isinstance(data, dict) else None
    if not isinstance(rate_limits, dict):
        return []
    lines: list[str] = []
    plan = rate_limits.get("planType")
    if isinstance(plan, str) and plan and plan != "unknown":
        lines.append(f"Plan: {plan}")
    lines.extend(_codex_window_lines(rate_limits, "", now))
    by_id = data.get("rateLimitsByLimitId")
    primary_id = rate_limits.get("limitId")
    if isinstance(by_id, dict):
        for bucket_id, bucket in by_id.items():
            if not isinstance(bucket, dict):
                continue
            limit_id = bucket.get("limitId") or bucket_id
            if primary_id is not None and limit_id == primary_id:
                continue
            if primary_id is None and bucket_id == "codex":
                continue
            name = bucket.get("limitName") or str(limit_id)
            lines.extend(_codex_window_lines(bucket, f"{name} ", now))
    credits = rate_limits.get("credits")
    if isinstance(credits, dict):
        if credits.get("unlimited"):
            lines.append("Credits: unlimited")
        elif credits.get("hasCredits") and credits.get("balance") is not None:
            lines.append(f"Credits: {credits['balance']}")
    cap = rate_limits.get("individualLimit")
    if isinstance(cap, dict) and cap.get("used") is not None and cap.get("limit") is not None:
        remaining = _finite_number(cap.get("remainingPercent"))
        line = f"Spend: {cap['used']} of {cap['limit']}"
        if remaining is not None:
            line += f" ({_clamp_percent(100.0 - remaining)}% used)"
        if rate_limits.get("spendControlReached"):
            line += ", limit reached"
        lines.append(line)
    return lines


def codex_usage() -> list[str]:
    from pcode.diagnostics import CHATGPT_USAGE_URL

    data, _email, hint = _codex_usage_state()
    if data is not None:
        lines = codex_lines(data)
        if lines:
            return lines
    lines = [f"Manage usage in ChatGPT settings: {CHATGPT_USAGE_URL}"]
    if hint:
        lines.append(hint if hint.endswith(".") else f"{hint}.")
    return lines


def codex_usage_summary() -> dict:
    """ChatGPT limits via optional Codex CLI when matching, else a link to ChatGPT settings."""
    from pcode.diagnostics import CHATGPT_USAGE_URL

    data, email, hint = _codex_usage_state()
    if data is not None:
        summary = codex_summary(data, email=email)
        if summary["windows"]:
            return summary
    summary: dict = {
        "provider": "openai-codex",
        "windows": [],
        "manage_url": CHATGPT_USAGE_URL,
    }
    if email:
        summary["email"] = email
    if hint:
        summary["manage_hint"] = hint
    return summary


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
    return antigravity_lines(_fetch_antigravity_data())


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
    return antigravity_summary(_fetch_antigravity_data())


def _iso_timestamp(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return datetime.fromisoformat(value).timestamp()
    except ValueError:
        return None


def antigravity_lines(data: dict, now: float | None = None) -> list[str]:
    """Format the quota groups from `agy -p /usage --output-format json`."""
    now = time.time() if now is None else now
    command = data.get("command")
    groups = (
        command.get("data", {}).get("groups")
        if isinstance(command, dict) and isinstance(command.get("data"), dict)
        else None
    )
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
                lines.append(percent_line(f"{group_name} ({window_label})", used, resets, now))
    if lines:
        return lines
    response = data.get("response")
    if isinstance(response, str):
        fallback = [line.strip() for line in response.splitlines() if line.strip()]
        if fallback:
            return fallback
    return ["No limits reported for this login."]


# Grok Build

_GROK_WINDOWS = {"weekly": ("weekly", "wk"), "monthly": ("monthly", "mo")}


def _fetch_grok_data() -> dict:
    """Run `grok usage --json` and return the parsed payload."""
    from pcode.grok import COMMAND, GROK

    executable = shutil.which(COMMAND)
    if executable is None:
        raise UsageUnavailable(f"{GROK.install_hint} Then run /login grok.")
    try:
        result = subprocess.run(
            [executable, *GROK_USAGE_ARGS],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=GROK_USAGE_TIMEOUT,
            cwd=tempfile.gettempdir(),
            env=GROK.env(),
        )
    except subprocess.TimeoutExpired:
        raise UsageUnavailable("Grok Build CLI did not answer in time.") from None
    except OSError as error:
        raise UsageUnavailable(f"Could not run Grok Build CLI ({type(error).__name__}).") from None
    if result.returncode and "not signed in" in result.stderr.lower():
        raise UsageUnavailable("No Grok login; run /login grok.")
    try:
        data = json.loads(result.stdout)
    except ValueError:
        data = None
    if not isinstance(data, dict) or result.returncode:
        detail = result.stderr.strip().splitlines()[:1]
        reason = f": {detail[0]}" if detail else ""
        raise UsageUnavailable(f"`grok usage` failed (exit {result.returncode}){reason}.")
    return data


def _grok_spend(data: dict) -> tuple[float, float] | None:
    """Pay-as-you-go dollars used and their limit, or None without a limit."""
    extra = data.get("payAsYouGo")
    if not isinstance(extra, dict):
        return None
    used, limit = _finite_number(extra.get("usedCents")), _finite_number(extra.get("limitCents"))
    if used is None or limit is None or limit <= 0:
        return None
    return used / 100, limit / 100


def grok_summary(data: dict) -> dict:
    """Structured plan window, plus pay-as-you-go once some of it is spent."""
    windows: list[dict] = []
    used = _finite_number(data.get("usedPercent"))
    period = str(data.get("period") or "limit")
    reset_at = _iso_timestamp(data.get("resetsAt"))
    if used is not None:
        key, label = _GROK_WINDOWS.get(period, (period, period))
        windows.append({"key": key, "label": label, "used_percent": _clamp_percent(used)})
    spend = _grok_spend(data)
    if spend is not None and spend[0] > 0:
        windows.append(
            {
                "key": "extra_usage",
                "label": "extra",
                "used_percent": _clamp_percent(spend[0] / spend[1] * 100),
                "used_amount": spend[0],
                "limit_amount": spend[1],
                "currency": "USD",
            }
        )
    if reset_at is not None:
        for window in windows:
            window["reset_at"] = reset_at
    return {"provider": "grok", "windows": windows}


def grok_usage_summary() -> dict:
    data = _fetch_grok_data()
    summary = grok_summary(data)
    if not summary["windows"]:
        # Signed in, but nothing to chart; the app reads an empty success as signed out.
        raise UsageUnavailable(grok_lines(data)[0])
    return summary


def grok_usage() -> list[str]:
    return grok_lines(_fetch_grok_data())


def grok_lines(data: dict, now: float | None = None) -> list[str]:
    now = time.time() if now is None else now
    if data.get("status") == "managedByTeam":
        return ["Usage limits are managed by your team."]
    lines: list[str] = []
    used = _finite_number(data.get("usedPercent"))
    if used is not None:
        label = str(data.get("period") or "limit").capitalize()
        lines.append(percent_line(label, used, _iso_timestamp(data.get("resetsAt")), now))
    if spend := _grok_spend(data):
        lines.append(f"Pay-as-you-go: ${spend[0]:.2f} of ${spend[1]:.2f}")
    if not lines:
        return ["No limits reported for this login."]
    plan = data.get("plan")
    return [f"Plan: {plan}", *lines] if isinstance(plan, str) and plan else lines


def _clamp_percent(value: float) -> int:
    return round(max(0.0, min(100.0, float(value))))


def usage_summary(provider: str) -> dict:
    """Structured percentage summary for one subscription provider."""
    sources: dict[str, Callable[[], dict]] = {
        "claude": claude_usage_summary,
        "openai-codex": codex_usage_summary,
        "antigravity": antigravity_usage_summary,
        "grok": grok_usage_summary,
    }
    fetch = sources.get(provider)
    if fetch is None:
        raise ValueError(f"Unknown usage provider: {provider!r}")
    return fetch()


def print_usage_json(argv: list[str]) -> int:
    """Fast-path CLI entry for `pcode --usage-json <provider> [--profile <id>]`."""
    from pcode.profiles import ProfileNotFoundError, _parse_profile_flag, apply_profile_env

    profile_id, rest = _parse_profile_flag(argv)
    target = rest[0].strip() if len(rest) == 1 else ""
    if target not in USAGE_PROVIDERS:
        print(
            f"Usage: pcode {USAGE_JSON_COMMAND} [{'|'.join(USAGE_PROVIDERS)}] [--profile <id>]",
            file=sys.stderr,
        )
        return 2
    try:
        apply_profile_env(profile_id=profile_id, strict=profile_id is not None)
    except ProfileNotFoundError as error:
        print(str(error), file=sys.stderr)
        return 2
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
    from pcode.auto_model import record_usage

    # The app reads usage all along; what it learns saves `/model auto` the wait.
    record_usage(target, payload)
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
