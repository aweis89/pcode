"""`pcode app-ui`: see, and optionally drive, the running Pcode.app from any agent.

Pcode Settings > Model Access opens the app's debug socket at
`$XDG_STATE_HOME/pcode/app-debug.sock` (default `~/.local/state/pcode`). The
app renders its own windows, so nothing here needs macOS Screen Recording or
Accessibility permission. The protocol is the one `scripts/gdbg.py` speaks:
one JSON object per line each way. A CLI rather than model tools, so every
harness with a shell uses it the same way; `--help` is the whole guide.
"""

from __future__ import annotations

import argparse
import json
import os
import socket
from pathlib import Path
from typing import Any

TIMEOUT_SECONDS = 30.0
MAX_WAIT_SECONDS = 120.0  # The app caps `wait` there too.

OFF_MESSAGE = (
    "Pcode.app's model access is off (or the app is not running). "
    "Ask the user to turn it on in Pcode Settings > Model Access."
)

GUIDE = """\
Requires Pcode Settings > Model Access: "View Only" answers the looking
commands, "Full Control" also the driving ones. Every reply is JSON on stdout;
exit status 1 means the app refused or failed (the reason is in "error"), 2
that access is off or the app isn't running.

Start here:
  pcode app-ui ping            access ("view" or "full"), pid
  pcode app-ui snap            PNG of the key window; open "path" with your
                               image viewer/reader to look at it
  pcode app-ui dump            windows, terminal surfaces, geometry, focus

Looking (View Only):
  snap    {"window": 1} | {"surface": "a1b2"} | {"rect": [x, y, w, h]} |
          {"retina": true}. Written to your private temp dir; delete it after.
  dump    no arguments
  text    {"surface": "a1b2", "scope": "viewport" | "screen" | "selection"}
  wait    {"pattern": "regex", "timeout": 10, "absent": false}
  views   {"window": 0, "depth": 40}       AppKit view tree
  layers  {"window": 0, "depth": 40}       layer tree
  hit     {"at": [x, y]}                   which view a click there reaches
  menus   no arguments                     the main menu

Driving (Full Control only; this is the user's live app, so say what you are
about to do, and never quit or restart it unless asked):
  key     {"keys": "cmd+k"} or {"keys": ["esc", "enter"], "gap": 0.05}
  type    {"text": "hello"}
  click   {"at": [x, y], "button": "right", "count": 2, "mods": "cmd+shift"}
  move    {"at": [x, y]}
  drag    {"from": [x, y], "to": [x, y]}
  scroll  {"at": [x, y], "dy": -3}
  menu    {"title": "New Session"}         a main-menu item
  press   {"title": "Cancel"}              a button in a dialog or sheet
  focus / activate  {"surface": "a1b2"} / {"window": 0}
  settings {"action": "show" | "hide"}, sidebar, peek

Points are [x, y] in points from the top-left of a window's content view.
Instead of "at"/"from"/"to", "cell"/"from_cell"/"to_cell" take [col, row] of
"surface". Most commands take "window" (index from dump) or "surface" (id from
dump); without them they act on the key window and focused terminal.

Examples:
  pcode app-ui snap '{"window": 0}'
  pcode app-ui text '{"scope": "screen"}'
  pcode app-ui click '{"at": [240, 418]}'
"""


def socket_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "app-debug.sock"


def request(cmd: str, args: dict[str, Any] | None = None, timeout: float = TIMEOUT_SECONDS) -> dict:
    """Send one command and return the app's reply (`{"ok": false, ...}` on failure)."""
    body = {**(args or {}), "cmd": cmd}
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(timeout)
            conn.connect(str(socket_path()))
            conn.sendall(json.dumps(body).encode() + b"\n")
            data = b""
            while not data.endswith(b"\n"):
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
    except FileNotFoundError, ConnectionRefusedError:
        return {"ok": False, "off": True, "error": OFF_MESSAGE}
    except TimeoutError:
        return {"ok": False, "error": f"Pcode.app did not answer {cmd} within {timeout:.0f}s"}
    except OSError as error:
        return {"ok": False, "error": f"cannot reach Pcode.app: {error}"}
    if not data:
        return {"ok": False, "off": True, "error": OFF_MESSAGE}
    try:
        reply = json.loads(data)
    except ValueError:
        return {"ok": False, "error": "Pcode.app sent a reply that was not JSON"}
    return reply if isinstance(reply, dict) else {"ok": False, "error": "unexpected reply"}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="pcode app-ui",
        description="See, and with Full Control drive, the running Pcode.app.",
        epilog=GUIDE,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("command", help="a command from the list below, e.g. snap")
    parser.add_argument("arguments", nargs="?", default="{}", help="its arguments as JSON")
    options = parser.parse_args(argv)
    try:
        args = json.loads(options.arguments)
    except ValueError as error:
        parser.error(f"arguments must be a JSON object: {error}")
    if not isinstance(args, dict):
        parser.error("arguments must be a JSON object")
    wait = 0.0
    if isinstance(args.get("timeout"), int | float):
        wait = min(max(float(args["timeout"]), 0.0), MAX_WAIT_SECONDS)
        args["timeout"] = wait
    reply = request(options.command, args, TIMEOUT_SECONDS + wait)
    print(json.dumps(reply, indent=1, sort_keys=True))
    if reply.get("ok"):
        return 0
    return 2 if reply.get("off") else 1
