"""`/login google-cloud` and in-place Google Cloud ADC credential reload.

`google-genai`'s `BaseApiClient._async_access_token()` loads Application Default
Credentials once and caches the `Credentials` object on `api_client._credentials`
for the lifetime of the client. Once a user reauthenticates with
`gcloud auth application-default login` (updating the ADC file on disk), existing
sessions would keep failing on the stale in-memory credentials until restarted.
This module tracks the ADC file's `(mtime_ns, size)` stamp, clears stale cached
credentials on `RefreshError`, and runs `gcloud auth application-default login`
for `/login google-cloud`.
"""

from __future__ import annotations

import asyncio
import os
import re
import shlex
import shutil
import subprocess
import sys
from collections.abc import Iterator
from contextlib import suppress
from pathlib import Path

from pcode.auth import LoginError

LOGIN_TIMEOUT_SECONDS = 300.0
RETRY = "/login google-cloud"
GOOGLE_CLOUD_LOGIN_HINT = (
    "Sign in again with `/login google-cloud` (or `gcloud auth application-default login`)."
)
ESCAPES = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[ -/]*[@-~]")
REMOTE_VARIABLES = ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "NO_BROWSER")
MAX_CAUSE_DEPTH = 16
_UNSET = object()


def remote_session() -> bool:
    return any(os.environ.get(name) for name in REMOTE_VARIABLES)


def gcloud_adc_credentials_path() -> Path:
    """Path where `gcloud auth application-default login` writes credentials."""
    config_dir = os.environ.get("CLOUDSDK_CONFIG", "").strip()
    if config_dir:
        return Path(config_dir).expanduser() / "application_default_credentials.json"
    if sys.platform == "win32":
        appdata = os.environ.get("APPDATA", "").strip()
        if appdata:
            return Path(appdata) / "gcloud" / "application_default_credentials.json"
    return Path.home() / ".config" / "gcloud" / "application_default_credentials.json"


def explicit_adc_override() -> Path | None:
    """Return `$GOOGLE_APPLICATION_CREDENTIALS` when it overrides gcloud's ADC file."""
    explicit = os.environ.get("GOOGLE_APPLICATION_CREDENTIALS", "").strip()
    if not explicit:
        return None
    explicit_path = Path(explicit).expanduser()
    try:
        if explicit_path.resolve() == gcloud_adc_credentials_path().resolve():
            return None
    except OSError:
        if explicit_path == gcloud_adc_credentials_path():
            return None
    return explicit_path


def adc_credentials_path() -> Path:
    """Path to the active Google Application Default Credentials file."""
    explicit = os.environ.get("GOOGLE_APPLICATION_CREDENTIALS", "").strip()
    if explicit:
        return Path(explicit).expanduser()
    return gcloud_adc_credentials_path()


def adc_file_stamp(path: Path | None = None) -> tuple[int, int] | None:
    """Return `(mtime_ns, size)` for the ADC file without reading credential bytes."""
    target = path if path is not None else adc_credentials_path()
    try:
        info = target.stat()
    except OSError:
        return None
    if info.st_size <= 0:
        return None
    return (info.st_mtime_ns, info.st_size)


def manual_login_command() -> str:
    config_dir = os.environ.get("CLOUDSDK_CONFIG", "").strip()
    if config_dir:
        return f"CLOUDSDK_CONFIG={shlex.quote(config_dir)} gcloud auth application-default login"
    return "gcloud auth application-default login"


def is_google_refresh_error(error: BaseException) -> bool:
    """Whether `error` or its cause/context chain contains Google Auth's `RefreshError`."""
    stack: list[tuple[BaseException, int]] = [(error, 0)]
    seen: set[int] = set()
    while stack:
        cur, depth = stack.pop()
        if id(cur) in seen or depth > MAX_CAUSE_DEPTH:
            continue
        seen.add(id(cur))
        if type(cur).__name__ == "RefreshError":
            return True
        if isinstance(cur, BaseExceptionGroup):
            for child in cur.exceptions:
                stack.append((child, depth + 1))
        if cur.__cause__ is not None:
            stack.append((cur.__cause__, depth + 1))
        if cur.__context__ is not None:
            stack.append((cur.__context__, depth + 1))
    return False


def _iter_google_cloud_api_clients(target) -> Iterator[object]:
    """Yield every `google-genai` `BaseApiClient` reachable from `target`."""
    from unittest.mock import NonCallableMock

    queue: list[tuple[object, int]] = [(target, 0)]
    seen_objs: set[int] = set()
    seen_clients: set[int] = set()
    max_depth = 8
    max_nodes = 64
    while queue and len(seen_objs) < max_nodes:
        obj, depth = queue.pop()
        if (
            obj is None
            or depth > max_depth
            or isinstance(obj, (str, bytes, int, float, bool, NonCallableMock))
        ):
            continue
        oid = id(obj)
        if oid in seen_objs:
            continue
        seen_objs.add(oid)
        if isinstance(obj, (list, tuple, set)):
            queue.extend((item, depth + 1) for item in obj)
            continue
        if isinstance(obj, dict):
            queue.extend((value, depth + 1) for value in obj.values())
            continue
        provider = getattr(obj, "provider", None)
        if provider is None:
            provider = getattr(obj, "_provider", None)
        if (
            not isinstance(provider, NonCallableMock)
            and getattr(provider, "name", None) == "google-cloud"
        ):
            client = getattr(provider, "client", None)
            if client is None:
                client = getattr(provider, "_client", None)
            api_client = getattr(client, "_api_client", None)
            if (
                api_client is not None
                and not isinstance(api_client, NonCallableMock)
                and id(api_client) not in seen_clients
            ):
                seen_clients.add(id(api_client))
                yield api_client
        # Walk FailoverModel, FallbackModel, and wrapped models.
        for attr in ("model", "wrapped", "models", "prebound_models"):
            child = getattr(obj, attr, None)
            if child is not None:
                queue.append((child, depth + 1))


def mark_google_cloud_adc_stamp(target, *, stamp=_UNSET) -> None:
    """Record the current ADC file stamp on every Google Cloud API client in `target`."""
    current = adc_file_stamp() if stamp is _UNSET else stamp
    for api_client in _iter_google_cloud_api_clients(target):
        api_client._pcode_adc_stamp = current  # type: ignore[attr-defined]


def reset_google_cloud_credentials(target, *, force_retry: bool = False) -> tuple[bool, bool]:
    """Clear cached in-memory Google Cloud credentials and report `(found, should_retry)`.

    Always clears `api_client._credentials = None` so subsequent turns and `/continue`
    reload fresh ADC from disk instead of reusing an expired in-memory object.
    `should_retry` is True when the ADC file changed on disk since the failing client
    was initialized/last checked (or when cached credentials existed without a recorded
    stamp), so an in-flight turn can retry immediately once without looping on unchanged
    expired credentials.
    """
    current = adc_file_stamp()
    found = False
    should_retry = False
    for api_client in _iter_google_cloud_api_clients(target):
        found = True
        had_cached = getattr(api_client, "_credentials", None) is not None
        if hasattr(api_client, "_credentials"):
            api_client._credentials = None  # type: ignore[attr-defined]
        if hasattr(api_client, "_authorized_session"):
            api_client._authorized_session = None  # type: ignore[attr-defined]
        prev = getattr(api_client, "_pcode_adc_stamp", _UNSET)
        api_client._pcode_adc_stamp = current  # type: ignore[attr-defined]
        if force_retry:
            should_retry = True
        elif prev is _UNSET:
            if had_cached:
                should_retry = True
        elif current is not None and current != prev:
            should_retry = True
    return found, should_retry


async def google_cloud_login(
    notify,
    executable: str | None = None,
    *,
    timeout: float = LOGIN_TIMEOUT_SECONDS,
) -> None:
    """Run `gcloud auth application-default login` so pcode never handles OAuth tokens."""
    if (override := explicit_adc_override()) is not None:
        raise LoginError(
            f"GOOGLE_APPLICATION_CREDENTIALS is set to {override}, which overrides "
            "`gcloud auth application-default login`. Unset GOOGLE_APPLICATION_CREDENTIALS "
            "or refresh that credentials file, then retry."
        )
    exe = executable or shutil.which("gcloud")
    if exe is None:
        raise LoginError(
            f"Google Cloud CLI (`gcloud`) was not found. Install it, then retry {RETRY}."
        )
    if remote_session():
        raise LoginError(
            "This looks like a remote session, so the browser cannot finish signing in here. "
            f"Run `{manual_login_command()} --no-launch-browser` in a terminal instead, then retry."
        )
    process = await asyncio.create_subprocess_exec(
        exe,
        "auth",
        "application-default",
        "login",
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    try:
        async with asyncio.timeout(timeout):
            assert process.stdout is not None
            async for raw in process.stdout:
                line = ESCAPES.sub("", raw.decode("utf-8", "replace")).strip()
                # Only the sign-in link is worth showing, for when no browser
                # opened, and gcloud's warnings (one that could not set the
                # quota project explains later quota errors). The rest ("Your
                # browser has been opened", where the credentials went) is
                # noise once it works.
                if line.startswith("https://"):
                    notify(f"If the browser didn't open, sign in at {line}")
                elif line.startswith("WARNING:"):
                    notify(line)
            code = await process.wait()
    except TimeoutError:
        raise LoginError(f"Google Cloud sign-in timed out. Run {RETRY} to try again.") from None
    finally:
        await _stop(process)
    if code != 0:
        raise LoginError(
            f"Google Cloud sign-in did not complete (exit {code}). "
            f"Run `{manual_login_command()}` in a terminal to see why."
        )


async def _stop(process: asyncio.subprocess.Process) -> None:
    if process.returncode is not None:
        return
    with suppress(ProcessLookupError):
        process.terminate()
    try:
        await asyncio.wait_for(process.wait(), timeout=2.0)
    except TimeoutError:
        with suppress(ProcessLookupError):
            process.kill()
        await process.wait()
    except asyncio.CancelledError:
        with suppress(ProcessLookupError):
            process.kill()
        raise
