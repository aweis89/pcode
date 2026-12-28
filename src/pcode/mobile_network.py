"""How a phone reaches `pcode mobile`, which itself listens on loopback only.

A network answers two questions, and nothing else knows which one it is: `check` says
whether a phone can get here now, at which address, or what is missing; `connect` sets up
what pcode can by itself. Today it is Tailscale. A relay takes its place by providing the
same two functions and being named in `current`.
"""

from __future__ import annotations

import json
import os
import secrets
import shutil
import subprocess
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Protocol

from pcode.mobile_access import is_signed_check, old_proof, old_token

# As apps from before phones had keys know it.
REFUSAL = "Wrong or missing token."
# A request with this header has it signed with this Mac's key.
CHALLENGE = "X-Pcode-Identity"
# The same for those older apps, with the token they shared.
OLD_CHALLENGE = "X-Pcode-Challenge"


@dataclass(frozen=True)
class Reach:
    """Whether a phone can get here, and what the user can do when it can't."""

    ready: bool = False
    # Where a phone connects (`ws://` or `wss://`), once known.
    url: str = ""
    # What it is like now, in a sentence.
    detail: str = ""
    # What to open to fix it: an app's path or a web page. "" when `connect` is the fix,
    # or nothing is wrong.
    fix_title: str = ""
    fix_target: str = ""

    def as_dict(self) -> dict:
        return asdict(self)


class Network(Protocol):
    name: str

    def check(self, port: int) -> Reach: ...

    def connect(self, port: int) -> Reach: ...


def answers(url: str, timeout: float = 3.0) -> bool:
    """Whether this Mac's `pcode mobile` is behind `url`, which its key proves."""
    challenge = secrets.token_hex(16)
    http = "http" + url.removeprefix("ws")
    # Not through a proxy the environment names: this is where the phone goes directly.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        # The service may still be the one from before phones had keys, until it isn't busy.
        headers = {CHALLENGE: challenge, OLD_CHALLENGE: challenge}
        request = urllib.request.Request(http, headers=headers)
        opener.open(request, timeout=timeout).close()
    except urllib.error.HTTPError as error:
        with error:
            given = error.read(200).decode(errors="replace").strip()
            proof = given.removeprefix(REFUSAL).strip()
            if error.code != 401:
                return False
            is_older = bool(old_token()) and proof == old_proof(challenge)
            return is_older or is_signed_check(proof, challenge)
    except OSError, ValueError:
        pass
    return False


class Tailscale:
    """The user's own Tailscale network, which `tailscale serve` lets reach the port."""

    name = "Tailscale"
    APP = Path("/Applications/Tailscale.app")

    def _command(self) -> str | None:
        app = self.APP / "Contents" / "MacOS" / "Tailscale"
        return shutil.which("tailscale") or (str(app) if app.exists() else None)

    def _run(self, *arguments: str) -> tuple[int, str]:
        try:
            result = subprocess.run(
                [self._command() or "tailscale", *arguments],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=8,
                text=True,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            return 1, type(error).__name__
        # Its warnings go to stderr, beside an answer that is fine.
        parts = [result.stdout] if result.returncode == 0 else [result.stdout, result.stderr]
        return result.returncode, "\n".join(parts).strip()

    def check(self, port: int) -> Reach:
        # Its command line can refuse (it wants an administrator) while all of it works,
        # so an address that answered before is tried first.
        known = _known_url()
        if known and answers(known):
            return Reach(True, known, f"Connected as {_host(known)}.")
        if self._command() is None:
            return Reach(
                detail="Tailscale isn't installed. It connects your phone to this Mac.",
                fix_title="Get Tailscale",
                fix_target="https://tailscale.com/download/mac",
            )
        _, output = self._run("status", "--json")
        try:
            status = json.loads(output)
        except ValueError:
            if "admin" in output:
                return Reach(
                    detail="Setting this up needs an administrator, once. "
                    "Get admin rights on this Mac, then try again."
                )
            return Reach(detail="Tailscale did not answer.", **self._open())
        if status.get("BackendState") != "Running":
            return Reach(
                detail="Tailscale is off. Turn it on, on the account your phone uses.",
                **self._open(),
            )
        network = (status.get("CurrentTailnet") or {}).get("Name") or "your network"
        url = f"ws://{status['Self']['DNSName'].rstrip('.')}:{port}"
        if answers(url):
            _remember_url(url)
            return Reach(True, url, f"Connected as {_host(url)}, on {network}.")
        return Reach(url=url, detail=f"On {network}, but not open to your phone yet.")

    def connect(self, port: int) -> Reach:
        reach = self.check(port)
        if reach.ready or not reach.url:
            return reach
        code, output = self._run("serve", "--bg", f"--tcp={port}", f"tcp://127.0.0.1:{port}")
        if code:
            return Reach(
                url=reach.url, detail=f"Tailscale could not open the port: {output[-300:]}"
            )
        return self.check(port)

    def _open(self) -> dict:
        return {"fix_title": "Open Tailscale", "fix_target": str(self.APP)}


def current() -> Network:
    """The network phones come through."""
    return Tailscale()


def _host(url: str) -> str:
    return url.split("://", 1)[-1].rsplit(":", 1)[0].split(".")[0]


def _url_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "mobile-url"


def _known_url() -> str:
    try:
        return _url_path().read_text().strip()
    except OSError:
        return ""


def _remember_url(url: str) -> None:
    path = _url_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.write_text(url)
