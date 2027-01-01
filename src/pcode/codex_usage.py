"""Optional ChatGPT plan usage via the local Codex CLI (`codex app-server`).

OpenAI's Sign in with ChatGPT API does not expose quota percentages directly.
When the user has `codex` installed and signed into the same ChatGPT account as
pcode, pcode queries `account/read` and `account/rateLimits/read` over stdio
JSON-RPC (without reading `~/.codex` credentials). Otherwise it falls back to a
link to ChatGPT usage settings with a brief setup hint.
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
        if Path(configured).expanduser().is_dir():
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
) -> tuple[dict | None, str | None]:
    """Read ChatGPT rate limits from `codex app-server` over stdio JSON-RPC.

    Returns `(result_dict, None)` on success, or `(None, manage_hint)` when the
    CLI is logged out, on a different account, or does not answer cleanly.
    """
    from importlib.metadata import PackageNotFoundError, version

    child_env, has_codex_home = _codex_child_env()
    if not has_codex_home:
        return None, _CODEX_HINT_LOGIN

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
        nonlocal total_read
        while True:
            while (newline := buffer.find(b"\n")) != -1:
                line = bytes(buffer[:newline]).strip()
                del buffer[: newline + 1]
                if (msg := _parse_response_line(line, request_id)) is not None:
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
                tail = bytes(buffer).strip()
                buffer.clear()
                return _parse_response_line(tail, request_id)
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
        if not isinstance(init_resp, dict) or init_resp.get("error") is not None:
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
        if status in ("logged_out", "auth_error"):
            return None, _CODEX_HINT_LOGIN
        if status != "ok":
            return None, _CODEX_HINT_UNREADABLE

        if not send({"jsonrpc": "2.0", "id": 3, "method": "account/rateLimits/read", "params": {}}):
            return None, _CODEX_HINT_UNREADABLE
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
                return None, _CODEX_HINT_UNREADABLE
            refreshed_status = _check_codex_account(read_response(4), expected_email)
            if refreshed_status == "mismatch":
                return None, _CODEX_HINT_ACCOUNT
            if refreshed_status in ("logged_out", "auth_error"):
                return None, _CODEX_HINT_LOGIN
            if refreshed_status != "ok":
                return None, _CODEX_HINT_UNREADABLE
            if not send(
                {"jsonrpc": "2.0", "id": 5, "method": "account/rateLimits/read", "params": {}}
            ):
                return None, _CODEX_HINT_UNREADABLE
            limits_resp = read_response(5)

        if not isinstance(limits_resp, dict):
            return None, _CODEX_HINT_UNREADABLE
        if (error := limits_resp.get("error")) is not None:
            if _is_codex_auth_error(error):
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
    """Optional Codex CLI rate limits plus fallback hint for a signed-in ChatGPT login."""
    from pcode.accounts import configured_profiles
    from pcode.codex_login import stored_email
    from pcode.usage import UsageUnavailable, _clean_email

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
    from pcode.usage import _WINDOW_ORDER, _clamp_percent, _clean_email, _finite_number, duration

    rate_limits = data.get("rateLimits") if isinstance(data, dict) else None
    windows: list[dict] = []
    seen_keys: set[str] = set()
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
            elif slot == "primary" and "5h" not in seen_keys:
                win_key, label = "5h", "5h"
            elif "weekly" not in seen_keys:
                win_key, label = "weekly", "wk"
            elif "5h" not in seen_keys:
                win_key, label = "5h", "5h"
            else:
                continue
            if win_key in seen_keys:
                continue
            seen_keys.add(win_key)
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
    from pcode.usage import _finite_number, duration, percent_line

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
