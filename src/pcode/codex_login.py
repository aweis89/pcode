"""Pcode's ChatGPT plan sessions, independent of the Codex CLI and API keys."""

from __future__ import annotations

import asyncio
import json
import math
import os
import tempfile
import time
import uuid
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import NamedTuple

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

_UNCONFIRMED = (
    "Remote revocation was not confirmed. Disconnect Pcode in ChatGPT Settings if you no "
    "longer use it."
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


class Registration(NamedTuple):
    """Pcode's client at OpenAI for one account and workspace, kept across sign-outs."""

    client_id: str
    subject: str
    email: str = ""
    # Whether it last let pcode use the plan. If not, signing in again asks for that.
    plan: bool = True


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


def _stored(path: Path) -> Credentials | None:
    """The saved login, or None without a usable one, which a new sign-in replaces."""
    try:
        return read_credentials(path)
    except LoginError:
        return None


def stored_email(path: Path | None = None) -> str | None:
    """The saved login's email, or None without a usable login or email."""
    login = _stored(path or credentials_path())
    return login.email.strip() or None if login else None


def _registration_path(path: Path) -> Path:
    return path.with_suffix(".registration.json")


def _registered(login: Credentials) -> Registration:
    from pcode.chatgpt_oauth import PLAN

    return Registration(login.client_id, login.subject, login.email, PLAN in login.scopes)


def _registration(path: Path) -> Registration | None:
    if stored := _stored(path):
        return _registered(stored)
    try:
        saved = _read(_registration_path(path))
        known = Registration(
            saved["client_id"],
            saved["subject"],
            saved.get("email", ""),
            saved.get("plan") is not False,
        )
    except OSError, ValueError, KeyError, TypeError, AttributeError:
        return None
    return known if all(isinstance(value, str) for value in known[:3]) else None


def _save_registration(path: Path, login: Credentials) -> None:
    # Not even an expired ID-token hint: these identify, and authorize nothing.
    _write(_registration_path(path), _registered(login)._asdict())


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
    _save_registration(path, current)
    path.unlink()


def _revoked(login: Credentials) -> bool:
    from pcode.chatgpt_oauth import revoke

    try:
        return not login.refresh_token or revoke(login.client_id, login.refresh_token)
    except Exception:
        return False  # Signing out must work offline.


def delete_credentials(path: Path, *, warn=None) -> bool:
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
                confirmed = _revoked(current)
                _clear(path, current)
    except OSError:
        raise LoginError(f"Could not remove the stored ChatGPT login: {path}") from None
    if not confirmed:
        warning = f"Signed out locally. {_UNCONFIRMED}"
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
            raise LoginError(
                "ChatGPT sign-in returned a different account. Run /login "
                "openai-codex again and choose Use a different account."
            )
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
    from pcode.auto_model import clear_limited

    with _lock(path):
        current = _stored(path)
        if current != previous:
            raise LoginError("ChatGPT login changed during sign-in. Please try again.")
        write_credentials(path, credentials)
    clear_limited("openai-codex")


async def _sign_in(
    known: Registration | None,
    previous: Credentials | None,
    *,
    notify,
    open_browser: bool,
    timeout: float,
) -> Credentials:
    from pcode.chatgpt_oauth import DYNAMIC, InvalidGrant, authorize, exchange

    known = known or Registration(DYNAMIC, "")
    try:
        host_id = await asyncio.to_thread(_host_id)
        async with asyncio.timeout(timeout):
            for attempt in range(2):
                form, nonce = await authorize(
                    host_id=host_id,
                    client_id=known.client_id,
                    email=known.email,
                    hint=previous.id_token if previous else "",
                    reconsent=not known.plan,
                    notify=notify,
                    open_browser=open_browser,
                )
                if form["client_id"] != known.client_id:
                    # A new registration: nobody has signed in with it yet.
                    known, previous = Registration(form["client_id"], ""), None
                try:
                    data = await asyncio.to_thread(exchange, form)
                    break
                except InvalidGrant:
                    if attempt:
                        raise
            return await asyncio.to_thread(
                _credentials, data, known.client_id, host_id, subject=known.subject, nonce=nonce
            )
    except LoginError:
        raise
    except TimeoutError:
        raise LoginError("ChatGPT sign-in timed out. Run /login openai-codex again.") from None
    except Exception:
        raise LoginError("ChatGPT sign-in failed. Run /login openai-codex again.") from None


def _require_plan(credentials: Credentials) -> None:
    from pcode.chatgpt_oauth import PLAN

    if PLAN not in credentials.scopes:
        raise LoginError(_NO_PLAN)


async def login(
    *,
    path: Path | None = None,
    notify=None,
    open_browser: bool = True,
    timeout: float = LOGIN_TIMEOUT_SECONDS,
) -> Credentials:
    path = path or credentials_path()
    previous = await asyncio.to_thread(_stored, path)
    credentials = await _sign_in(
        await asyncio.to_thread(_registration, path),
        previous,
        notify=notify,
        open_browser=open_browser,
        timeout=timeout,
    )
    try:
        await asyncio.to_thread(_save_login, path, credentials, previous)
    except LoginError:
        raise
    except Exception:
        raise LoginError("Could not save the ChatGPT login. Try again.") from None
    if previous and previous.client_id != credentials.client_id:
        # Another account took this one's place; don't leave its session behind.
        if not await asyncio.to_thread(_revoked, previous) and notify:
            notify(f"The previous account is signed out here. {_UNCONFIRMED}")
    _require_plan(credentials)
    return credentials


# A login for another machine the user controls, whose browser can't reach its callback:
# https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms


async def login_for_transfer(
    *, notify=None, open_browser: bool = True, timeout: float = LOGIN_TIMEOUT_SECONDS
) -> Credentials:
    """Sign in here for another machine, without saving a login here.

    It is a session of its own, so the two machines never refresh the same token.
    """
    path = credentials_path()
    previous = await asyncio.to_thread(_stored, path)
    credentials = await _sign_in(
        await asyncio.to_thread(_registration, path),
        previous,
        notify=notify,
        open_browser=open_browser,
        timeout=timeout,
    )
    try:
        if previous is None:
            # Signing in here later is the same client on another host.
            await asyncio.to_thread(_save_registration, path, credentials)
        if not _registered(credentials).plan:
            raise LoginError(
                "Signed in, but without permission to use the ChatGPT plan. Run the command "
                "again to allow it."
            )
    except BaseException:
        await discard_transfer(credentials)
        raise
    return credentials


def transfer_payload(credentials: Credentials) -> bytes:
    return json.dumps(asdict(credentials)).encode()


def receive_transfer(raw: bytes) -> bool:
    """Save a login made elsewhere for this machine, under this machine's own host ID.

    False when it replaced another account whose session could not be ended.
    """
    credentials = replace(Credentials(**json.loads(raw)), ext_agent_host_id=_host_id())
    path = credentials_path()
    with _lock(path):
        previous = _stored(path)
        write_credentials(path, credentials)
    if previous is None or previous.client_id == credentials.client_id:
        return True
    return _revoked(previous)


async def discard_transfer(credentials: Credentials) -> bool:
    """End a session that never reached its machine; whether OpenAI confirmed it."""
    return await asyncio.to_thread(_revoked, credentials)
