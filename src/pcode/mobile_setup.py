"""`pcode mobile status|on|off|link|reset`: phone access, as Pcode.app's Settings show it.

Each prints one JSON line. `on` hands `pcode mobile` to launchd, which keeps it running and
starts it again at login. `link` prints what the QR code holds: the address, this Mac's
name and the token, for the iPhone app to open.
"""

from __future__ import annotations

import json
import os
import plistlib
import secrets
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import quote, urlencode

from pcode import mobile_network
from pcode.mobile import DEFAULT_PORT, computer_name, load_token, phones, token_path

LABEL = "com.pcode.mobile"
# How long `on` waits for the service to answer.
START_SECONDS = 15.0


def _plist_path() -> Path:
    return Path.home() / "Library" / "LaunchAgents" / f"{LABEL}.plist"


def _launchctl(*arguments: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["/bin/launchctl", *arguments], capture_output=True, text=True, check=False
    )


def _domain() -> str:
    return f"gui/{os.getuid()}"


def service() -> dict:
    """The launchd job. Through a login shell, so sessions it starts find what a terminal's do."""
    pcode = shutil.which("pcode") or str(Path(sys.argv[0]).resolve())
    shell = os.environ.get("SHELL") or "/bin/zsh"
    log = str(token_path().with_name("mobile.log"))
    return {
        "Label": LABEL,
        "ProgramArguments": [shell, "-l", "-c", f"exec {shlex.quote(pcode)} mobile --service"],
        "WorkingDirectory": str(Path.home()),
        "RunAtLoad": True,
        "KeepAlive": True,
        # The sessions it starts are the user's work, and outlive it.
        "ProcessType": "Interactive",
        "AbandonProcessGroup": True,
        "StandardOutPath": log,
        "StandardErrorPath": log,
    }


def _local() -> str:
    return f"ws://127.0.0.1:{DEFAULT_PORT}"


def _state(running: bool) -> dict:
    seen = phones()
    return {
        "enabled": _plist_path().exists(),
        "running": running,
        "network": mobile_network.current().name,
        "reach": mobile_network.Reach().as_dict(),
        "phones": seen["connected"] if running else 0,
        "phone_last_seen": seen["last_seen"],
        "error": "",
    }


def status() -> dict:
    running = mobile_network.answers(_local())
    state = _state(running)
    if running:  # Else nothing answers through the network either.
        state["reach"] = mobile_network.current().check(DEFAULT_PORT).as_dict()
    return state


def turn_on() -> dict:
    load_token()  # Made here, so a problem with it is told and not only logged.
    path, wanted = _plist_path(), plistlib.dumps(service())
    running = mobile_network.answers(_local())
    if running and path.exists() and path.read_bytes() == wanted:
        return _connect()  # Restarting it would drop what phones are doing.
    path.parent.mkdir(parents=True, exist_ok=True)
    _launchctl("bootout", f"{_domain()}/{LABEL}")
    time.sleep(0.5)  # A moment for it to stop answering.
    if mobile_network.answers(_local()):
        path.unlink(missing_ok=True)
        message = "`pcode mobile` is already running in a terminal. Stop it there first."
        return {**status(), "error": message}
    path.write_bytes(wanted)
    # launchd refuses for a moment while the old one goes.
    for _ in range(20):
        result = _launchctl("bootstrap", _domain(), str(path))
        if result.returncode == 0:
            break
        time.sleep(0.25)
    else:
        path.unlink(missing_ok=True)
        return {**status(), "error": f"macOS could not start it: {result.stderr.strip()}"}
    if not _wait_until_running():
        log = token_path().with_name("mobile.log")
        turn_off()  # Or launchd goes on trying.
        return {**status(), "error": f"It did not start. See {log}"}
    return _connect()


def _connect() -> dict:
    """Open the network to it; why that failed is only known here."""
    reach = mobile_network.current().connect(DEFAULT_PORT)
    return {**_state(running=True), "reach": reach.as_dict()}


def turn_off() -> dict:
    _launchctl("bootout", f"{_domain()}/{LABEL}")
    _plist_path().unlink(missing_ok=True)
    return status()


def link() -> dict:
    now = status()
    if not now["reach"]["ready"]:
        return {"link": "", "error": now["reach"]["detail"] or "Phone access is off."}
    query = urlencode(
        {"name": computer_name(), "url": now["reach"]["url"], "token": load_token()},
        quote_via=quote,
    )
    return {"link": f"pcode://connect?{query}", "error": ""}


def reset() -> dict:
    """A new token: no phone connected before gets in again until it scans the new code."""
    was_running = mobile_network.answers(_local())
    path = token_path()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    # Replaced whole: the server may read it at any moment.
    new = path.with_name(f"{path.name}.new")
    new.unlink(missing_ok=True)
    descriptor = os.open(new, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w") as file:
        file.write(secrets.token_urlsafe(32))
    new.replace(path)
    # Whoever serves reads the new token by itself, and drops the phones that had the old one.
    if was_running and not _wait_until_running():
        message = "The new code is not in use yet. Stop every `pcode mobile` and turn it on again."
        return {**status(), "error": message}
    return status()


def _wait_until_running() -> bool:
    deadline = time.monotonic() + START_SECONDS
    time.sleep(0.5)  # A moment for the one being replaced to stop answering.
    while time.monotonic() < deadline:
        if mobile_network.answers(_local()):
            return True
        time.sleep(0.25)
    return False


def run(action: str) -> int:
    actions = {"status": status, "on": turn_on, "off": turn_off, "link": link, "reset": reset}
    try:
        result = actions[action]()
    except (OSError, ValueError) as error:
        result = {"error": str(error)}
    print(json.dumps(result), flush=True)
    return 1 if result.get("error") else 0
