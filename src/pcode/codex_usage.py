"""Optional ChatGPT plan usage via the local Codex CLI (`codex app-server`).

OpenAI's Sign in with ChatGPT API does not expose quota percentages directly.
When the user has `codex` installed and signed into the same ChatGPT account as
pcode, pcode queries `account/read` and `account/rateLimits/read` over stdio
JSON-RPC (without reading `~/.codex` credentials). Otherwise it falls back to a
link to ChatGPT usage settings with a brief setup hint.

Account matching uses email (the identity claim both pcode and `account/read`
expose); if the same email belongs to both a personal and Team/Business
workspace and pcode and Codex CLI are signed into different workspaces, their
emails match and Codex CLI's active workspace limits are shown.
"""

from __future__ import annotations

import contextlib
import json
import os
import selectors
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

CODEX_COMMAND = "codex"
CODEX_APP_SERVER_ARGS = ("app-server", "--listen", "stdio://")
CODEX_USAGE_TIMEOUT = 10.0
CODEX_WINDOW_LABELS = {300: "5-hour limit", 10080: "Weekly limit"}
_MONTHLY_MIN_MINUTES = 28 * 1440
_MONTHLY_MAX_MINUTES = 31 * 1440

_CODEX_HINT_INSTALL = "Or install Codex CLI & run codex login"
_CODEX_HINT_LOGIN = "Or run codex login for live meters"
_CODEX_HINT_ACCOUNT = "Or sign Codex CLI into this account"
_CODEX_HINT_DEFAULT_LOGIN = "Live meters need a default login matching codex login"
_CODEX_HINT_RELOGIN = "Run /login openai-codex again for live meters"
_CODEX_ERROR_UNREADABLE = "Could not read Codex CLI usage."
_CODEX_ERROR_TIMEOUT = "Codex CLI did not answer in time."
_CODEX_MAX_OUTPUT_BYTES = 1024 * 1024


def _is_codex_auth_error(error: object) -> bool:
    if not isinstance(error, dict):
        return False
    message = str(error.get("message") or "").lower()
    return any(
        token in message
        for token in (
            "401",
            "token_expired",
            "unauthorized",
            "sign in",
            "log in",
            "authentication required",
            "not authenticated",
            "invalid_grant",
            "refresh_token",
        )
    )


def _check_codex_account(response: dict | None, expected_email: str) -> str:
    from pcode.usage import _clean_email

    if not isinstance(response, dict):
        return "error"
    if (error := response.get("error")) is not None:
        return "auth_error" if _is_codex_auth_error(error) else "error"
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


def _codex_child_env() -> tuple[dict[str, str] | None, bool]:
    """Environment for `codex app-server`, and whether an existing Codex home was found.

    Non-default Pcode profiles point `CODEX_HOME` at an uncreated profile dir; spawning
    `codex` there either crashes or creates ~19 SQLite files. Fall back to `~/.codex`
    when that profile dir is absent (email matching still prevents cross-account leaks).
    """
    from pcode.profiles import _points_into_profiles_dir

    configured = os.environ.get("CODEX_HOME", "").strip()
    if configured:
        expanded = Path(configured).expanduser()
        if expanded.is_dir():
            resolved = str(expanded.resolve())
            if resolved != configured:
                env = dict(os.environ)
                env["CODEX_HOME"] = resolved
                return env, True
            return None, True
        if _points_into_profiles_dir(configured) and (Path.home() / ".codex").is_dir():
            env = dict(os.environ)
            env.pop("CODEX_HOME", None)
            return env, True
        return None, False
    return None, (Path.home() / ".codex").is_dir()


def _codex_app_server_fetch(
    executable: str,
    expected_email: str,
    *,
    timeout: float = CODEX_USAGE_TIMEOUT,
) -> tuple[dict | None, str | None, str | None, bool]:
    """Read ChatGPT rate limits from `codex app-server` over stdio JSON-RPC.

    Returns `(result_dict, manage_hint, transient_error, timed_out)`:
    - Success: `(result, None, None, False)`
    - Not configured / logged out / account mismatch: `(None, hint, None, False)`
    - Transient failure (spawn/timeout/RPC error): `(None, None, message, timed_out)`
    """
    from importlib.metadata import PackageNotFoundError, version

    child_env, has_codex_home = _codex_child_env()
    if not has_codex_home:
        return None, _CODEX_HINT_LOGIN, None, False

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
            env=child_env,
            start_new_session=True,
        )
    except OSError:
        return None, None, _CODEX_ERROR_UNREADABLE, False
    assert process.stdin is not None and process.stdout is not None
    selector = selectors.DefaultSelector()
    buffer = bytearray()
    total_read = 0
    deadline = time.monotonic() + timeout
    timed_out = False

    def send(payload: dict) -> bool:
        try:
            raw = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
            process.stdin.write(raw)
            process.stdin.flush()
            return True
        except OSError:
            return False

    def _parse_response_line(line: bytes, request_id: int) -> dict | None:
        if not line:
            return None
        try:
            msg = json.loads(line.decode("utf-8", "replace"))
        except ValueError:
            return None
        if (
            isinstance(msg, dict)
            and type(msg.get("id")) is int
            and msg["id"] == request_id
            and "method" not in msg
            and ("result" in msg or "error" in msg)
        ):
            return msg
        return None

    def read_response(request_id: int) -> dict | None:
        nonlocal total_read, timed_out
        while True:
            while (newline := buffer.find(b"\n")) != -1:
                line = bytes(buffer[:newline]).strip()
                del buffer[: newline + 1]
                if (msg := _parse_response_line(line, request_id)) is not None:
                    return msg
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not selector.select(timeout=remaining):
                timed_out = True
                return None
            try:
                chunk = os.read(process.stdout.fileno(), 4096)
            except BlockingIOError:
                continue
            except OSError:
                return None
            if not chunk:
                tail = bytes(buffer).strip()
                buffer.clear()
                return _parse_response_line(tail, request_id)
            total_read += len(chunk)
            if total_read > _CODEX_MAX_OUTPUT_BYTES:
                return None
            buffer.extend(chunk)

    def _transient() -> tuple[None, None, str, bool]:
        return None, None, _CODEX_ERROR_TIMEOUT if timed_out else _CODEX_ERROR_UNREADABLE, timed_out

    try:
        os.set_blocking(process.stdout.fileno(), False)
        selector.register(process.stdout, selectors.EVENT_READ)

        init_params = {"clientInfo": {"name": "pcode", "version": client_version}}
        if not send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": init_params}):
            return _transient()
        init_resp = read_response(1)
        if not isinstance(init_resp, dict) or init_resp.get("error") is not None:
            return _transient()
        if not send({"jsonrpc": "2.0", "method": "initialized"}):
            return _transient()

        if not send(
            {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "account/read",
                "params": {"refreshToken": False},
            }
        ):
            return _transient()
        status = _check_codex_account(read_response(2), expected_email)
        if status == "mismatch":
            return None, _CODEX_HINT_ACCOUNT, None, False
        if status in ("logged_out", "auth_error"):
            return None, _CODEX_HINT_LOGIN, None, False
        if status != "ok":
            return _transient()

        if not send({"jsonrpc": "2.0", "id": 3, "method": "account/rateLimits/read", "params": {}}):
            return _transient()
        limits_resp = read_response(3)
        if (
            isinstance(limits_resp, dict)
            and limits_resp.get("error") is not None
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
                return _transient()
            refreshed_status = _check_codex_account(read_response(4), expected_email)
            if refreshed_status == "mismatch":
                return None, _CODEX_HINT_ACCOUNT, None, False
            if refreshed_status in ("logged_out", "auth_error"):
                return None, _CODEX_HINT_LOGIN, None, False
            if refreshed_status != "ok":
                return _transient()
            if not send(
                {"jsonrpc": "2.0", "id": 5, "method": "account/rateLimits/read", "params": {}}
            ):
                return _transient()
            limits_resp = read_response(5)

        if not isinstance(limits_resp, dict):
            return _transient()
        if (error := limits_resp.get("error")) is not None:
            if _is_codex_auth_error(error):
                return None, _CODEX_HINT_LOGIN, None, False
            return _transient()
        result = limits_resp.get("result")
        if not isinstance(result, dict):
            return _transient()
        return result, None, None, False
    finally:
        selector.close()
        with contextlib.suppress(OSError):
            process.stdin.close()
        with contextlib.suppress(OSError):
            process.stdout.close()
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except OSError:
                with contextlib.suppress(OSError):
                    process.terminate()
            try:
                process.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except OSError:
                    with contextlib.suppress(OSError):
                        process.kill()
                with contextlib.suppress(OSError, subprocess.SubprocessError):
                    process.wait(timeout=1.0)


def _codex_usage_state() -> tuple[dict | None, str | None, str | None]:
    """Optional Codex CLI rate limits plus fallback hint for a signed-in ChatGPT login.

    Raises `UsageUnavailable` (without `manage_url`) when ChatGPT isn't signed in to pcode,
    or `UsageUnavailable` (with `manage_url`) on a transient Codex CLI failure so callers
    preserve cached meters instead of overwriting them with an empty success.
    """
    from pcode.accounts import configured_profiles
    from pcode.codex_login import have_credentials, stored_email
    from pcode.diagnostics import CHATGPT_USAGE_URL
    from pcode.usage import UsageUnavailable, _clean_email

    if not configured_profiles("openai-codex"):
        raise UsageUnavailable("No ChatGPT login; run /login openai-codex.")
    pcode_email = _clean_email(stored_email())
    if pcode_email is None:
        hint = _CODEX_HINT_RELOGIN if have_credentials() else _CODEX_HINT_DEFAULT_LOGIN
        return None, None, hint
    executable = shutil.which(CODEX_COMMAND)
    if executable is None:
        return None, pcode_email, _CODEX_HINT_INSTALL
    data, hint, transient_error, timed_out = _codex_app_server_fetch(executable, pcode_email)
    if transient_error is not None:
        raise UsageUnavailable(
            transient_error,
            email=pcode_email,
            manage_url=CHATGPT_USAGE_URL,
            timed_out=timed_out,
        )
    return data, pcode_email, hint


def _codex_classify_windows(
    snapshot: dict | None,
) -> list[tuple[str, str, str, int, float | None]]:
    """Classify `primary`/`secondary` windows into `(key, short_label, text_label, used, reset)`.

    Known durations are assigned first so a missing duration on one slot never collides with
    or drops a dated window on the other slot.
    """
    from pcode.usage import _WINDOW_ORDER, _clamp_percent, _finite_number, duration

    if not isinstance(snapshot, dict):
        return []
    raw_slots: list[tuple[str, int, float | None, float | None]] = []
    for slot in ("primary", "secondary"):
        window = snapshot.get(slot)
        if not isinstance(window, dict):
            continue
        used = _finite_number(window.get("usedPercent"))
        if used is None:
            continue
        mins = _finite_number(window.get("windowDurationMins"))
        valid_mins = mins if mins is not None and mins > 0 else None
        reset_at = _finite_number(window.get("resetsAt"))
        resets = reset_at if reset_at is not None and reset_at > 0 else None
        raw_slots.append((slot, _clamp_percent(used), valid_mins, resets))

    known: dict[str, tuple[str, str, str]] = {}
    used_keys: set[str] = set()
    for slot, _used, mins, _resets in raw_slots:
        if mins is None:
            continue
        rounded = round(mins)
        if rounded == 300:
            spec = ("5h", "5h", "5-hour limit")
        elif rounded == 10080:
            spec = ("weekly", "wk", "Weekly limit")
        elif _MONTHLY_MIN_MINUTES <= rounded <= _MONTHLY_MAX_MINUTES:
            spec = ("monthly", "mo", "Monthly limit")
        else:
            d = duration(mins * 60)
            spec = (d, d, f"{d} window")
        known[slot] = spec
        used_keys.add(spec[0])

    classified: list[tuple[str, str, str, int, float | None]] = []
    seen: set[str] = set()
    for slot, used, mins, resets in raw_slots:
        if slot in known:
            key, short_label, text_label = known[slot]
        else:
            defaults = (
                [("5h", "5h", "5-hour limit"), ("weekly", "wk", "Weekly limit")]
                if slot == "primary"
                else [("weekly", "wk", "Weekly limit"), ("5h", "5h", "5-hour limit")]
            )
            choice = next((item for item in defaults if item[0] not in used_keys), None)
            if choice is None:
                continue
            key, short_label, text_label = choice
            used_keys.add(key)
        if key in seen:
            continue
        seen.add(key)
        classified.append((key, short_label, text_label, used, resets))

    classified.sort(key=lambda item: _WINDOW_ORDER.get(item[0], 99))
    return classified


def codex_summary(data: dict, *, email: str | None = None) -> dict:
    """Structured quota windows from `codex app-server`'s `account/rateLimits/read`."""
    from pcode.diagnostics import CHATGPT_USAGE_URL
    from pcode.usage import _clean_email

    rate_limits = data.get("rateLimits") if isinstance(data, dict) else None
    windows: list[dict] = []
    for key, short_label, _text_label, used, reset_at in _codex_classify_windows(rate_limits):
        item: dict = {"key": key, "label": short_label, "used_percent": used}
        if reset_at is not None:
            item["reset_at"] = reset_at
        windows.append(item)
    summary: dict = {
        "provider": "openai-codex",
        "windows": windows,
        "manage_url": CHATGPT_USAGE_URL,
    }
    if cleaned := _clean_email(email):
        summary["email"] = cleaned
    return summary


def _codex_window_lines(snapshot: dict | None, prefix: str, now: float) -> list[str]:
    from pcode.usage import percent_line

    return [
        percent_line(prefix + text_label, used, reset_at, now)
        for _key, _short, text_label, used, reset_at in _codex_classify_windows(snapshot)
    ]


def codex_lines(data: dict, now: float | None = None) -> list[str]:
    """Format `codex app-server`'s `account/rateLimits/read` response for `/usage`."""
    from pcode.usage import _clamp_percent, _finite_number

    now = time.time() if now is None else now
    rate_limits = data.get("rateLimits") if isinstance(data, dict) else None
    if not isinstance(rate_limits, dict):
        return []
    detail_lines = _codex_window_lines(rate_limits, "", now)
    by_id = data.get("rateLimitsByLimitId")
    primary_id = rate_limits.get("limitId")
    if isinstance(by_id, dict):
        for bucket_id, bucket in by_id.items():
            if not isinstance(bucket, dict):
                continue
            limit_id = bucket.get("limitId") or bucket_id
            if primary_id and limit_id == primary_id:
                continue
            if not primary_id and bucket_id == "codex":
                continue
            name = bucket.get("limitName") or str(limit_id)
            detail_lines.extend(_codex_window_lines(bucket, f"{name} ", now))
    credits = rate_limits.get("credits")
    if isinstance(credits, dict):
        if credits.get("unlimited"):
            detail_lines.append("Credits: unlimited")
        elif credits.get("hasCredits") and str(credits.get("balance") or "").strip():
            detail_lines.append(f"Credits: {credits['balance']}")
    cap = rate_limits.get("individualLimit")
    if (
        isinstance(cap, dict)
        and str(cap.get("used") or "").strip()
        and str(cap.get("limit") or "").strip()
    ):
        remaining = _finite_number(cap.get("remainingPercent"))
        line = f"Spend: {cap['used']} of {cap['limit']}"
        if remaining is not None:
            line += f" ({_clamp_percent(100.0 - remaining)}% used)"
        if rate_limits.get("spendControlReached"):
            line += ", limit reached"
        detail_lines.append(line)
    if not detail_lines:
        return []
    plan = rate_limits.get("planType")
    if isinstance(plan, str) and plan and plan != "unknown":
        return [f"Plan: {plan}", *detail_lines]
    return detail_lines


def codex_usage() -> list[str]:
    from pcode.diagnostics import CHATGPT_USAGE_URL
    from pcode.usage import UsageUnavailable

    try:
        data, _email, hint = _codex_usage_state()
    except UsageUnavailable as error:
        if error.manage_url:
            return [f"Manage usage in ChatGPT settings: {error.manage_url}", str(error)]
        raise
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
