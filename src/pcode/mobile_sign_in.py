"""Signing in to a relay with GitHub (`relay/accounts.js`), which then lets this Mac in.

`start` gives a code for the user to enter at GitHub, and `check` asks whether they did. The
relay talks to GitHub: this Mac never gets a token, only the login to show.
"""

from __future__ import annotations

import http.client
import json
import time
import urllib.error
import urllib.request
from http import HTTPStatus
from pathlib import Path

from pcode import mobile_access, mobile_relay

TIMEOUT_SECONDS = 20.0
# The only place to send the user to: a relay could name any other.
GITHUB = "https://github.com/"
MAX_REPLY = 10_000


class Refused(ValueError):
    """The relay said no, and why."""

    def __init__(self, message: str, status: int) -> None:
        super().__init__(message)
        self.status = status


def _pending_path() -> Path:
    return mobile_access.state_dir() / "mobile-sign-in"


def _pending() -> dict:
    try:
        pending = json.loads(_pending_path().read_text())
        return pending if pending["expires"] > time.time() else {}
    except OSError, ValueError, KeyError, TypeError:
        return {}


def pending() -> dict | None:
    """What the user has to do for the sign-in that is under way."""
    now = _pending()
    return {name: now[name] for name in ("code", "url", "expires")} if now else None


def _ask(relay: str, action: str, body: str = "") -> tuple[int, dict]:
    """The relay's answer. A ValueError has what to tell the user."""
    url = relay.replace("ws", "http", 1) + f"/account/{mobile_relay.room()}?do={action}"
    headers = mobile_relay.signed(relay, f"account {action}") | {"User-Agent": "pcode"}
    request = urllib.request.Request(url, data=body.encode(), headers=headers, method="POST")
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
            status, text = response.status, response.read(MAX_REPLY)
    except urllib.error.HTTPError as error:
        problem = error.read(200).decode(errors="replace").strip()
        raise Refused(problem or f"The relay answered {error.code}.", error.code) from None
    except (OSError, http.client.HTTPException) as error:
        raise ValueError(f"The relay can't be reached: {error}") from None
    try:
        reply = json.loads(text)
    except ValueError:
        reply = None
    if not isinstance(reply, dict):
        raise ValueError("The relay gave an answer that makes no sense.")
    return status, reply


def _pause(reply: dict) -> dict:
    """GitHub turns away whoever asks sooner, and then wants a longer pause still."""
    interval = float(reply.get("interval") or 5)
    return {"interval": interval, "next": time.time() + interval}


def start(relay: str = "") -> None:
    """Begin to sign in to `relay`, or else the chosen one, or else the public one."""
    relay = mobile_relay.checked(relay) if relay else mobile_relay.saved() or mobile_relay.PUBLIC
    _, reply = _ask(relay, "start")
    try:
        found = {name: str(reply[name]) for name in ("code", "url", "device")}
        found |= {"relay": relay, "expires": float(reply["expires"])}
        found |= _pause(reply)
    except KeyError, TypeError, ValueError:
        raise ValueError("The relay gave an answer that makes no sense.") from None
    if not found["url"].startswith(GITHUB):
        raise ValueError("The relay sends you somewhere other than GitHub to sign in.")
    mobile_access.write_private(_pending_path(), json.dumps(found))


def check() -> bool:
    """Whether the user has entered the code. Then the relay is used from now on."""
    now = _pending()
    if not now:
        _pending_path().unlink(missing_ok=True)
        raise ValueError("That code doesn't work any more. Sign in again.")
    if time.time() < now["next"]:
        return False
    try:
        status, reply = _ask(now["relay"], "finish", now["device"])
    except Refused as error:
        if error.status < HTTPStatus.TOO_MANY_REQUESTS:  # Else it may work in a moment.
            _pending_path().unlink(missing_ok=True)
        raise
    if status == HTTPStatus.ACCEPTED:
        waiting = now | _pause({"interval": now["interval"]} | reply)
        mobile_access.write_private(_pending_path(), json.dumps(waiting))
        return False
    mobile_relay.save_account(now["relay"], str(reply.get("login", "")))
    mobile_relay.save(now["relay"])
    _pending_path().unlink(missing_ok=True)
    return True


def cancel() -> None:
    _pending_path().unlink(missing_ok=True)


def leave(*, delete: bool = False) -> None:
    """Sign this Mac out, or `delete` the account with all its Macs. The relay is off then."""
    relay = mobile_relay.saved()
    if not relay:
        raise ValueError("This Mac uses no relay.")
    try:
        _ask(relay, "delete" if delete else "leave")
    except Refused as error:
        if error.status != HTTPStatus.FORBIDDEN:  # Else it was done before.
            raise
    mobile_relay.save("")
    mobile_relay.save_account("", "")
