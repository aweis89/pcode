"""Pcode's ChatGPT plan sessions, independent of the Codex CLI and API keys."""

from __future__ import annotations

import asyncio
import json
import math
import os
import tempfile
import time
import uuid
from dataclasses import asdict, dataclass
from pathlib import Path

from filelock import FileLock

from pcode.auth import LoginError
from pcode.preferences import config_dir

LOGIN_TIMEOUT_SECONDS = 300.0
_MAX_FILE_BYTES = 1024 * 1024
_NO_LOGIN = "No usable ChatGPT login. Run /login openai-codex to sign in."
_NO_PLAN = (
    "Signed in, but ChatGPT plan usage is disabled. Run /login openai-codex again to "
    "enable it, or choose an openai: model with your own API key."
)


@dataclass(frozen=True, repr=False)
class Credentials:
    client_id: str
    subject: str
    access_token: str
    refresh_token: str
    id_token: str
    scopes: list[str]
    expires_at: float
    email: str = ""
    ext_agent_host_id: str = ""

    def __post_init__(self) -> None:
        if (
            not all(
                isinstance(s, str) and s and s.isascii() and s.isprintable() and " " not in s
                for s in (self.client_id, self.subject, self.access_token, self.id_token)
            )
            or self.client_id == "dynamic_agent_client"
            or not isinstance(self.refresh_token, str)
            or not isinstance(self.scopes, list)
            or not all(isinstance(scope, str) for scope in self.scopes)
            or not math.isfinite(self.expires_at)
        ):
            raise ValueError("Invalid ChatGPT credential")


def credentials_path() -> Path:
    override = os.environ.get("PCODE_CODEX_CREDENTIALS_FILE", "").strip()
    return Path(override).expanduser() if override else config_dir() / "chatgpt-credentials.json"


def have_credentials(path: Path | None = None) -> bool:
    """Existence check only; the picker must never read a stored token."""
    try:
        return (path or credentials_path()).is_file()
    except OSError:
        return False


def _read(path: Path) -> dict:
    with path.open("rb") as source:
        raw = source.read(_MAX_FILE_BYTES + 1)
    if len(raw) > _MAX_FILE_BYTES:
        raise ValueError
    return json.loads(raw)


def read_credentials(path: Path) -> Credentials:
    try:
        return Credentials(**_read(path))
    except Exception:
        raise LoginError(_NO_LOGIN) from None


def _write(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    name = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
            name = file.name
            os.chmod(file.fileno(), 0o600)
            json.dump(data, file, indent=2)
            file.write("\n")
        os.replace(name, path)
        name = None
    finally:
        if name is not None:
            Path(name).unlink(missing_ok=True)


def write_credentials(path: Path, credentials: Credentials) -> None:
    _write(path, asdict(credentials))


def _lock(path: Path) -> FileLock:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    return FileLock(str(path) + ".lock", timeout=35)


def _host_id() -> str:
    path = config_dir() / "chatgpt-host.json"
    with _lock(path):
        if not path.exists():
            _write(path, {"ext_agent_host_id": uuid.uuid4().urn})
        host = _read(path)["ext_agent_host_id"]
        parsed = uuid.UUID(host)
        if parsed.version != 4 or parsed.urn != host:
            raise LoginError("Invalid ChatGPT host registration.")
        return host


def _clear(path: Path, current: Credentials) -> None:
    # Keep the workspace-bound registration, but not even an expired ID-token hint.
    _write(
        path.with_suffix(".registration.json"),
        {"client_id": current.client_id, "subject": current.subject},
    )
    path.unlink()


def delete_credentials(path: Path, *, warn=None) -> bool:
    from pcode.chatgpt_oauth import revoke

    if not path.exists():
        return False
    try:
        with _lock(path):
            if not path.exists():
                return False
            confirmed = False
            try:
                current = read_credentials(path)
            except LoginError:
                path.unlink()  # Still allow removing damaged or legacy credentials.
            else:
                try:
                    confirmed = not current.refresh_token or revoke(
                        current.client_id, current.refresh_token
                    )
                except Exception:
                    pass  # Local logout must work offline.
                _clear(path, current)
    except OSError:
        raise LoginError(f"Could not remove the stored ChatGPT login: {path}") from None
    if not confirmed:
        warning = (
            "Signed out locally. Remote revocation was not confirmed. "
            "Disconnect Pcode in ChatGPT Settings."
        )
        if warn is None:
            raise LoginError(warning)
        warn(warning)
    return True


def _credentials(
    data: dict,
    client_id: str,
    host_id: str,
    *,
    subject: str,
    nonce: str | None = None,
    previous: Credentials | None = None,
) -> Credentials:
    from pcode.chatgpt_oauth import identity

    if data["token_type"].lower() != "bearer" or data["expires_in"] <= 0:
        raise LoginError("Invalid ChatGPT token response.")
    if previous:
        # Refresh never changes the authenticated account. Keep its validated hint
        # (expiry is fine) rather than risk losing a rotated grant to a JWKS outage.
        token, email = previous.id_token, previous.email
    else:
        token = data["id_token"]
        claims = identity(token, client_id, nonce)
        if subject and claims["sub"] != subject:
            raise LoginError("ChatGPT sign-in returned a different account. Use a new profile.")
        subject, email = claims["sub"], claims.get("email", "")
    scopes = previous.scopes if previous and "scope" not in data else data["scope"].split()
    refresh = data.get("refresh_token", "")
    if not refresh and (previous or "offline_access" in scopes):
        raise LoginError("Missing ChatGPT refresh token. Sign in again.")
    return Credentials(
        client_id=client_id,
        subject=subject,
        email=email,
        ext_agent_host_id=host_id,
        access_token=data["access_token"],
        refresh_token=refresh,
        id_token=token,
        scopes=scopes,
        expires_at=time.time() + data["expires_in"],
    )


def _access_token(path: Path, rejected: str | None) -> str:
    from pcode.chatgpt_oauth import PLAN, InvalidGrant, exchange

    try:
        # Hold the cross-process lock through the rotating grant and atomic save.
        # A cancelled caller mustn't abandon a successful rotation halfway through.
        with _lock(path):
            current = read_credentials(path)
            if PLAN not in current.scopes:
                raise LoginError(_NO_PLAN)
            if current.access_token != rejected and current.expires_at > time.time() + 60:
                return current.access_token
            if not current.refresh_token:
                raise LoginError(_NO_LOGIN)
            try:
                data = exchange(
                    dict(
                        grant_type="refresh_token",
                        client_id=current.client_id,
                        refresh_token=current.refresh_token,
                    )
                )
            except InvalidGrant:
                _clear(path, current)
                raise
            updated = _credentials(
                data,
                current.client_id,
                current.ext_agent_host_id,
                subject=current.subject,
                previous=current,
            )
            write_credentials(path, updated)
            if PLAN not in updated.scopes:
                raise LoginError(_NO_PLAN)
            return updated.access_token
    except LoginError:
        raise
    except Exception:
        raise LoginError("Could not refresh ChatGPT access. Try again later.") from None


async def access_token(path: Path | None = None, *, rejected: str | None = None) -> str:
    """Use the newest token, renewing on expiry or a 401 for that same token."""
    return await asyncio.to_thread(_access_token, path or credentials_path(), rejected)


def _save_login(path: Path, credentials: Credentials, previous: Credentials | None) -> None:
    with _lock(path):
        current = read_credentials(path) if path.exists() else None
        if current != previous:
            raise LoginError("ChatGPT login changed during sign-in. Please try again.")
        write_credentials(path, credentials)


async def login(
    *,
    path: Path | None = None,
    notify=None,
    open_browser: bool = True,
    timeout: float = LOGIN_TIMEOUT_SECONDS,
) -> Credentials:
    from pcode.chatgpt_oauth import DYNAMIC, PLAN, InvalidGrant, authorize, exchange

    path = path or credentials_path()
    try:
        host_id = await asyncio.to_thread(_host_id)
        previous = read_credentials(path) if path.exists() else None
        client_id, subject = DYNAMIC, ""
        registration = path.with_suffix(".registration.json")
        if previous:
            client_id, subject = previous.client_id, previous.subject
        elif registration.exists():
            saved = _read(registration)
            client_id, subject = saved["client_id"], saved["subject"]
        async with asyncio.timeout(timeout):
            for attempt in range(2):
                form, nonce = await authorize(
                    host_id=host_id,
                    client_id=client_id,
                    hint=previous.id_token if previous else "",
                    reconsent=previous is not None and PLAN not in previous.scopes,
                    notify=notify,
                    open_browser=open_browser,
                )
                client_id = form["client_id"]
                try:
                    data = await asyncio.to_thread(exchange, form)
                    break
                except InvalidGrant:
                    if attempt:
                        raise
            credentials = await asyncio.to_thread(
                _credentials, data, client_id, host_id, subject=subject, nonce=nonce
            )
        await asyncio.to_thread(_save_login, path, credentials, previous)
        if PLAN not in credentials.scopes:
            raise LoginError(_NO_PLAN)
        return credentials
    except LoginError:
        raise
    except TimeoutError:
        raise LoginError("ChatGPT sign-in timed out. Run /login openai-codex again.") from None
    except Exception:
        raise LoginError("ChatGPT sign-in failed. Run /login openai-codex again.") from None
