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
# Commands that play out over time in the app (typing, gaps, drag steps, a
# recording) or queue behind other agents' input (every driving command): give
# them the longest wait. The app drops a queued command whose client has gone.
SLOW_COMMANDS = frozenset(
    {"record", "key", "type", "click", "drag", "move", "scroll", "activate", "focus"}
    | {"menu", "press", "choose", "settings", "sidebar", "peek"}
)
OFF_EXIT = 3  # argparse already exits 2 for a usage error.

OFF_MESSAGE = (
    "Pcode.app's model access is off (or the app is not running). "
    "Ask the user to turn it on in Pcode Settings > Model Access."
)
SANDBOX_MESSAGE = (
    "A sandbox refused the connection to Pcode.app's socket. Run this command "
    'outside your sandbox, or set "allow_app_ui": true in sandbox.json to allow '
    "it in local sandboxed sessions."
)

GUIDE = """\
Requires Pcode Settings > Model Access: "View Only" answers the looking
commands, "Full Control" also the driving ones. Every reply is JSON on stdout.
Exit status: 0 done; 1 the app refused or failed (the reason is in "error");
2 a usage error (bad JSON, quoting); 3 access is off or the app isn't running.
A sandboxed shell may be refused the connection: run it outside the sandbox.

Start here:
  pcode app-ui ping            access ("view" or "full"), pid
  pcode app-ui snap            PNG of the key window; open "path" with your
                               image viewer/reader to look at it
  pcode app-ui dump            windows, terminal surfaces, geometry, focus

Looking (View Only):
  snap    {"window": 1}, {"surface": "a1b2", "crop": true} (just that
          terminal), or {"rect": [x, y, w, h]}; add "retina": true or
          "scale": 2 for sharper. "path" in the reply is an absolute PNG in
          the app's private temp dir; delete it when done, unless your answer
          shows it. The app draws it itself, so blur and translucency are
          missing: look at it before you show it, and use "rect" to frame
          what matters.
  record  {"seconds": 2, "fps": 30}        PNG frames plus a flicker report
  dump    no arguments
  text    {"surface": "a1b2", "scope": "viewport" | "screen" | "selection"}
  wait    {"pattern": "regex", "timeout": 10, "absent": false,
           "surface": "a1b2", "scope": "viewport"}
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
  scroll  {"at": [x, y], "dy": 3}           positive scrolls up (back)
  menu    {"title": "New Session"}         a main-menu item
  press   {"title": "Cancel"}              a button in a dialog or sheet
  choose  {"item": "Nord", "current": "Ghostty Config (default)"}
          pick a pop-up menu item; "current" (the shown title) says which pop-up
  focus / activate  {"surface": "a1b2"} / {"window": 0}
  settings {"action": "show" | "hide", "tab": "appearance"}  (tab: a pane id,
          e.g. general, profiles, agents, languageServers)
  sidebar {"width": 260, "auto_hide": true, "revealed": true, "reset": true}
  peek    {"session": "id prefix", "open": true, "dismiss": true}

Other agents may be using the app at the same time. Looking is safe in
parallel. Pass "window" or "surface" (ids from dump) rather than relying on
the key window and focused terminal, which another agent can change. Driving
commands run one at a time in arrival order, so one command's input is never
mixed with another's, but another agent's command can still land between two
of yours: after a click-then-type, check the result with text or snap. A
driving command may wait behind others; if you stop waiting, the app drops it.
Snapshots in parallel are fine; never pass two of them the same "path".

Points are [x, y] in points from the top-left of a window's content view.
Instead of "at"/"from"/"to", "cell"/"from_cell"/"to_cell" take [col, row] of
"surface". Most commands take "window" (index from dump) or "surface" (id from
dump); without them they act on the key window and focused terminal.

Examples:
  pcode app-ui snap '{"window": 0}'
  pcode app-ui text '{"scope": "screen"}'
  pcode app-ui click '{"at": [240, 418]}'
"""


DEFAULT_STATE = Path.home() / ".local" / "state"


def _state_dir() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or DEFAULT_STATE).expanduser()
    return state if state.is_absolute() else DEFAULT_STATE


def socket_path() -> Path:
    """Where the app listens, by the same rule as its Swift side: an absolute
    `$XDG_STATE_HOME` (`~` expanded), else `~/.local/state`."""
    return _state_dir() / "pcode" / "app-debug.sock"


def socket_paths() -> set[Path]:
    """Every path the app might listen on: a launchd-started app usually has no
    `XDG_STATE_HOME`, whatever this shell has, so a guard denies both. Pcode
    Dev.app (`make app DEV=1`) listens on its own `app-debug-dev.sock`."""
    return {
        state / "pcode" / name
        for state in (_state_dir(), DEFAULT_STATE)
        for name in ("app-debug.sock", "app-debug-dev.sock")
    }


def ghostty_socket_paths() -> set[Path]:
    """Every path Ghostty's debug socket might live at."""
    paths = {
        _state_dir() / "pcode" / "ghostty-debug.sock",
        DEFAULT_STATE / "pcode" / "ghostty-debug.sock",
    }
    if raw := os.environ.get("GHOSTTY_DEBUG_SOCKET", "").strip():
        candidate = Path(raw).expanduser()
        if candidate.is_absolute():
            paths.add(candidate)
    return paths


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
        return {
            "ok": False,
            "error": f"Pcode.app did not answer {cmd} within {timeout:.0f}s. It may still be "
            "acting: check with text or snap before trying again.",
        }
    except PermissionError:
        return {"ok": False, "error": SANDBOX_MESSAGE}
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
    wait = MAX_WAIT_SECONDS if options.command in SLOW_COMMANDS else 0.0
    value = args.get("timeout")
    if isinstance(value, int | float) and not isinstance(value, bool):
        args["timeout"] = min(max(float(value), 0.0), MAX_WAIT_SECONDS)
        wait = max(wait, args["timeout"])
    reply = request(options.command, args, TIMEOUT_SECONDS + wait)
    print(json.dumps(reply, indent=1, sort_keys=True))
    if reply.get("ok"):
        return 0
    return OFF_EXIT if reply.get("off") else 1
