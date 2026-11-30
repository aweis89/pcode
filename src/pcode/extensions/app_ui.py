"""Let the model see, and optionally drive, the running Pcode.app.

Pcode.app's Settings > Model Access opens the app's debug socket at
`$XDG_STATE_HOME/pcode/app-debug.sock` (default `~/.local/state/pcode`): View
only answers snapshots and layout queries, Full control adds synthetic keys,
clicks and menu items. The app renders its own windows in-process, so none of
this needs macOS Screen Recording or Accessibility permission, and the model
sees Pcode's windows and nothing else on screen.

The tools are listed to the model only while that socket exists, so a session
outside Pcode.app, or with the setting off, pays nothing for them. The protocol
is the one `scripts/gdbg.py` speaks: one JSON object per line each way.
"""

from __future__ import annotations

import asyncio
import json
import os
import socket
import stat
from pathlib import Path
from typing import Any

TOOLS = ("pcode_app_snapshot", "pcode_app_command")
TIMEOUT_SECONDS = 30.0
MAX_REPLY_CHARS = 16_000
MAX_DUMP_CHARS = 4_000


def socket_path() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode" / "app-debug.sock"


def available() -> bool:
    """Whether Pcode.app has its socket open (cheap: no connection, no app round trip)."""
    try:
        return stat.S_ISSOCK(socket_path().lstat().st_mode)
    except OSError:
        return False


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
        return {"ok": False, "error": OFF_MESSAGE}
    except TimeoutError:
        return {"ok": False, "error": f"Pcode.app did not answer {cmd} within {timeout:.0f}s"}
    except OSError as error:
        return {"ok": False, "error": f"cannot reach Pcode.app: {error}"}
    try:
        reply = json.loads(data)
    except ValueError:
        return {"ok": False, "error": "Pcode.app sent a reply that was not JSON"}
    return reply if isinstance(reply, dict) else {"ok": False, "error": "unexpected reply"}


OFF_MESSAGE = (
    "Pcode.app's model access is off (or the app is not running). "
    "Ask the user to turn it on in Pcode Settings > Model Access."
)


def _head(text: str, limit: int) -> str:
    return text if len(text) <= limit else text[:limit] + f"\n... ({len(text) - limit} more chars)"


def setup(pcode) -> None:
    from pydantic_ai import BinaryContent, ToolReturn

    async def call(cmd: str, args: dict[str, Any] | None = None, timeout: float = TIMEOUT_SECONDS):
        return await asyncio.to_thread(request, cmd, args, timeout)

    @pcode.tool
    async def pcode_app_snapshot(
        window: int | None = None,
        surface: str = "",
        rect: list[float] | None = None,
        retina: bool = False,
    ) -> Any:
        """See the running Pcode.app as a PNG, with its window and terminal layout.

        Rendered in-process by the app, so it is exact for everything Pcode
        draws (transcript, composer, sidebar, inspector, sheets, terminals) and
        shows only Pcode's windows. Use it to check a UI change or to see what
        the user is looking at.

        Args:
            window: Window index from front to back (windows with a terminal
                first); default is the key window.
            surface: Terminal surface id (from the layout) to pick its window.
            rect: Crop to `[x, y, width, height]` in points from the window's top-left.
            retina: Render at the screen's pixel density instead of 1 px per point.
        """
        args: dict[str, Any] = {"retina": retina}
        if window is not None:
            args["window"] = window
        if surface:
            args["surface"] = surface
        if rect:
            args["rect"] = rect
        snap = await call("snap", args)
        if not snap.get("ok"):
            return f"Error: {snap.get('error', 'snapshot failed')}"
        path = Path(str(snap.get("path", "")))
        try:
            png = path.read_bytes()
        except OSError as error:
            return f"Error: cannot read the snapshot at {path}: {error}"
        finally:
            path.unlink(missing_ok=True)
        dump = await call("dump")
        layout = json.dumps(dump.get("windows", []), separators=(",", ":"))
        size = snap.get("size") or []
        note = (
            ""
            if snap.get("on_screen", True)
            else " The window is covered on screen; this is how it renders."
        )
        return ToolReturn(
            f"Pcode.app snapshot ({'x'.join(map(str, size))} px).{note}\n"
            f"Window layout (points, top-left origin):\n{_head(layout, MAX_DUMP_CHARS)}",
            content=[BinaryContent(data=png, media_type="image/png")],
        )

    @pcode.tool
    async def pcode_app_command(cmd: str, args: dict[str, Any] | None = None) -> str:
        """Run a Pcode.app debug-socket command and return its JSON reply.

        Looking (always allowed): `ping` (pid, `access`: "view" or "full"),
        `dump` (windows, terminal surfaces, geometry, focus), `text` (a
        terminal's text; `surface`, `scope`: "viewport", "screen" or
        "selection"), `wait` (`pattern` regex, `timeout` seconds, `absent`),
        `views` / `layers` (AppKit view and layer trees; `depth`), `hit`
        (`at`: which view a click there reaches), `menus` (the main menu).

        Driving (only when the user chose Full control): `key` (`keys`, e.g.
        "cmd+k" or a list), `type` (`text`), `click` / `move` (`at`,
        `button`: "right", `count`, `mods`), `drag` (`from`, `to`), `scroll`
        (`at`, `dy`), `menu` (`title` of a main-menu item), `press` (`title`
        of a dialog button), `focus` / `activate`, `settings`, `sidebar`,
        `peek`. These act on the user's live app: say what you are about to
        do, and never quit or restart it unless asked.

        Points (`at`, `from`, `to`) are `[x, y]` in points from the top-left
        of a window's content view, or use `cell` / `from_cell` / `to_cell`
        (`[col, row]` of `surface`). Most commands take `window` (index) or
        `surface` (id from `dump`). Use `pcode_app_snapshot` for images.

        Args:
            cmd: The command name.
            args: Its arguments, e.g. `{"surface": "a1b2", "scope": "screen"}`.
        """
        args = dict(args or {})
        if cmd in ("snap", "record"):
            return "Use pcode_app_snapshot for images."
        wait = args.get("timeout")
        timeout = TIMEOUT_SECONDS + (float(wait) if isinstance(wait, int | float) else 0)
        reply = await call(cmd, args, timeout)
        return _head(json.dumps(reply, indent=1, sort_keys=True), MAX_REPLY_CHARS)

    @pcode.hooks.on.prepare_tools
    async def only_while_open(ctx, tool_defs):
        if available():
            return tool_defs
        return [tool_def for tool_def in tool_defs if tool_def.name not in TOOLS]

    pcode.bridge_to_acp = True
