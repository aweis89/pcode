"""`pcode mobile status|on|off|link|remove|reset|relay`: phone access, as Settings show it.

Each prints one JSON line. `on` hands `pcode mobile` to launchd, which keeps it running and
starts it again at login. `link` prints what the QR code holds, for the iPhone app to open:
the address, this Mac's name and public key, and a code that lets in one phone.
"""

from __future__ import annotations

import json
import os
import plistlib
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import quote, urlencode

from pcode import mobile_access, mobile_network, mobile_relay
from pcode.mobile import DEFAULT_PORT, computer_name, seen_phones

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


def _log_path() -> Path:
    return mobile_access.state_dir() / "mobile.log"


def service() -> dict:
    """The launchd job. Through a login shell, so sessions it starts find what a terminal's do."""
    pcode = shutil.which("pcode") or str(Path(sys.argv[0]).resolve())
    shell = os.environ.get("SHELL") or "/bin/zsh"
    log = str(_log_path())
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


def _phones(running: bool) -> list[dict]:
    """The phones that may connect, in the order they were added."""
    seen = seen_phones()
    return [
        {
            "id": phone.id,
            "name": phone.name,
            "added": phone.added,
            "last_seen": seen["last_seen"].get(phone.id, 0.0),
            "connected": running and seen["connected"].get(phone.id, 0) > 0,
        }
        for phone in mobile_access.phones()
    ]


def _state(running: bool) -> dict:
    phones, codes, error = [], [], ""
    try:
        phones, codes = _phones(running), mobile_access.codes()
    except ValueError as problem:  # Reset Access has to stay in reach.
        error = str(problem)
    return {
        "enabled": _plist_path().exists(),
        "running": running,
        "network": mobile_network.current().name,
        "reach": mobile_network.Reach().as_dict(),
        "devices": phones,
        "codes": codes,
        "error": error,
    }


def status() -> dict:
    running = mobile_network.answers(_local())
    state = _state(running)
    if running:  # Else nothing answers through the network either.
        state["reach"] = mobile_network.current().check(DEFAULT_PORT).as_dict()
    return state


def turn_on() -> dict:
    mobile_access.public_key()  # Made here, so a problem with it is told and not only logged.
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
        turn_off()  # Or launchd goes on trying.
        return {**status(), "error": f"It did not start. See {_log_path()}"}
    return _connect()


def _connect() -> dict:
    """Open the network to it; why that failed is only known here."""
    reach = mobile_network.current().connect(DEFAULT_PORT)
    return {**_state(running=True), "reach": reach.as_dict()}


def turn_off() -> dict:
    _launchctl("bootout", f"{_domain()}/{LABEL}")
    _plist_path().unlink(missing_ok=True)
    return status()


def link(url: str | None = None, *, through_relay: bool = False) -> dict:
    """What connects one phone. `code` is in the status until it is used or expires."""
    if through_relay and not url:
        if not (now := relay())["reach"]:
            return {"link": "", "error": now["error"] or "The relay is off."}
        url = now["url"]
    if not url:
        reach = status()["reach"]
        if not reach["ready"]:
            return {"link": "", "error": reach["detail"] or "Phone access is off."}
        url = reach["url"]
    code = mobile_access.new_code()
    query = urlencode(
        {
            "name": computer_name(),
            "url": url,
            "key": mobile_access.public_key(),
            "code": code.secret,
        },
        quote_via=quote,
    )
    return {
        "link": f"pcode://connect?{query}",
        "code": code.id,
        "expires": code.expires,
        "error": "",
    }


def relay(change: str | None = None) -> dict:
    """The relay phones can come through, after `change`: its address, or "off"."""
    if change == "":  # An unset variable, say.
        raise ValueError("Say which relay, or off.")
    if change is not None:
        mobile_relay.save("" if change == "off" else change)
    if not (chosen := mobile_relay.saved()):
        return {"relay": "", "url": "", "reach": False, "error": ""}
    url = mobile_relay.phone_url(chosen)
    # The service sees the change within seconds, and then has to get there.
    deadline = time.monotonic() + (START_SECONDS if change else 0)
    while not (reach := mobile_network.answers(url)) and time.monotonic() < deadline:
        time.sleep(0.5)
    error = "" if reach else f"This Mac isn't there. Is Phone access on? See {_log_path()}"
    return {"relay": chosen, "url": url, "reach": reach, "error": error}


def remove(phone: str) -> dict:
    mobile_access.remove(phone)  # Whoever serves sees it, and drops the phone.
    return status()


def reset() -> dict:
    """No phone connected before gets in again until it scans a new code."""
    mobile_access.remove_all()
    return status()


def _wait_until_running() -> bool:
    deadline = time.monotonic() + START_SECONDS
    time.sleep(0.5)  # A moment for the one being replaced to stop answering.
    while time.monotonic() < deadline:
        if mobile_network.answers(_local()):
            return True
        time.sleep(0.25)
    return False


def run(
    action: str, *, target: str | None = None, url: str | None = None, through_relay: bool = False
) -> int:
    actions = {
        "status": status,
        "on": turn_on,
        "off": turn_off,
        "link": lambda: link(url, through_relay=through_relay),
        "remove": lambda: remove(target or ""),
        "relay": lambda: relay(target),
        "reset": reset,
    }
    try:
        result = actions[action]()
    except (OSError, ValueError) as error:
        result = {"error": str(error)}
    print(json.dumps(result), flush=True)
    return 1 if result.get("error") else 0
