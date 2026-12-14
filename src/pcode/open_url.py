"""Open an http(s):// URL in Pcode.app's built-in browser (`pcode open-url`).

Used directly (`pcode open-url https://...`) or behind Pcode.app's `$BROWSER`
helper and `open` PATH shim so terminal CLIs such as `gcloud auth login` and
`gh auth login` land in the calling session's profile and matching space.
"""

from __future__ import annotations

import json
import os
import shlex
import shutil
import socket
import subprocess
import sys
import uuid
from collections.abc import Mapping
from pathlib import Path
from urllib.parse import urlparse

SOCKET_ENV = "PCODE_OPEN_URL_SOCKET"
BROWSER_HELPER_ENV = "PCODE_BROWSER_HELPER"
OPEN_SHIM_DIR_ENV = "PCODE_OPEN_SHIM_DIR"
PROJECT_PATH_ENV = "PCODE_PROJECT_PATH"
PROFILE_ID_ENV = "PCODE_PROFILE_ID"
PROFILE_NAME_ENV = "PCODE_PROFILE_NAME"
HOST_ID_ENV = "PCODE_HOST_ID"
PANE_ID_ENV = "PCODE_PANE_ID"

TIMEOUT_SECONDS = 2.0
FALLBACK_EXIT_CODE = 2

USAGE = """\
Usage: pcode open-url [options] <url>

Open an http:// or https:// URL in Pcode.app's built-in browser using the
current session's profile and matching space.

Options:
  --profile <id|name>  Profile UUID or name (defaults to session/folder profile)
  --project <path>     Project directory used for profile/space lookup
  --socket <path>      Override Pcode.app open-url socket path
  --from-shim          Respect Settings > Browser terminal routing (exit 2 to fall back)
  --from-open-shim     Like --from-shim, also honoring a user-set custom $BROWSER
  -h, --help           Show this help
"""


def _state_dir(env: Mapping[str, str] = os.environ) -> Path:
    raw = env.get("XDG_STATE_HOME", "").strip()
    base = Path(raw).expanduser() if raw else Path.home() / ".local" / "state"
    return base / "pcode"


def default_socket_path(env: Mapping[str, str] = os.environ) -> Path:
    explicit = env.get(SOCKET_ENV, "").strip()
    if explicit:
        return Path(explicit).expanduser()
    return _state_dir(env) / "open-url.sock"


def socket_paths(env: Mapping[str, str] = os.environ) -> set[Path]:
    """Every path Pcode.app's open-url socket can live at (for sandbox rules)."""
    return {
        default_socket_path(env),
        _state_dir(env) / "open-url.sock",
        Path.home() / ".local" / "state" / "pcode" / "open-url.sock",
    }


def is_web_url(url: str) -> bool:
    parsed = urlparse(url.strip())
    return parsed.scheme.lower() in ("http", "https") and bool(parsed.netloc)


def _is_loop_target(exe: str, *, helper_path: str | None, shim_dir: str | None) -> bool:
    """True when `exe` would recurse back into macOS `open` or Pcode's own shim/helper."""
    resolved = shutil.which(exe) if not os.path.isabs(exe) else exe
    candidates = [exe] + ([resolved] if resolved else [])
    helper_real = os.path.realpath(helper_path) if helper_path else None
    shim_real = os.path.realpath(shim_dir) if shim_dir else None
    for item in candidates:
        base = os.path.basename(item)
        if base == "open" or item == "/usr/bin/open":
            return True
        try:
            real = os.path.realpath(item)
        except OSError:
            real = item
        if helper_real and real == helper_real:
            return True
        if shim_real and (real == shim_real or real.startswith(shim_real + os.sep)):
            return True
    return False


def dispatch_custom_browser(
    url: str,
    *,
    env: Mapping[str, str] = os.environ,
) -> bool:
    """Launch a user-configured `$BROWSER` (not Pcode's own helper).

    Supports Python `webbrowser`-style `:`-separated commands, optional `%s`
    substitution, and shell-quoted arguments. Returns True if a command ran.
    """
    raw = env.get("BROWSER", "").strip()
    if not raw:
        return False
    helper = env.get(BROWSER_HELPER_ENV, "").strip() or None
    shim_dir = env.get(OPEN_SHIM_DIR_ENV, "").strip() or None
    if helper and raw == helper:
        return False

    for entry in raw.split(os.pathsep):
        entry = entry.strip()
        if not entry:
            continue
        if helper and entry == helper:
            continue
        try:
            parts = shlex.split(entry)
        except ValueError:
            continue
        if not parts:
            continue
        exe = parts[0]
        if _is_loop_target(exe, helper_path=helper, shim_dir=shim_dir):
            continue
        resolved = exe if os.path.isabs(exe) else shutil.which(exe)
        if not resolved or not os.access(resolved, os.X_OK):
            continue
        if any("%s" in part for part in parts[1:]):
            cmd = [resolved] + [part.replace("%s", url) for part in parts[1:]]
        else:
            cmd = [resolved, *parts[1:], url]
        try:
            subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
                close_fds=True,
            )
            return True
        except OSError:
            continue
    return False


def send_open_url(
    url: str,
    *,
    socket_path: Path,
    cwd: str | None = None,
    project_path: str | None = None,
    profile_id: str | None = None,
    profile_name: str | None = None,
    host_id: str | None = None,
    pane_id: str | None = None,
    from_shim: bool = False,
    timeout: float = TIMEOUT_SECONDS,
) -> dict:
    """Send an open-url request to Pcode.app and return its JSON response."""
    payload: dict[str, object] = {"url": url, "from_shim": from_shim}
    if cwd:
        payload["cwd"] = cwd
    if project_path:
        payload["project_path"] = project_path
    if profile_id:
        payload["profile_id"] = profile_id
    if profile_name:
        payload["profile_name"] = profile_name
    if host_id:
        payload["host_id"] = host_id
    if pane_id:
        payload["pane_id"] = pane_id

    line = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(timeout)
        sock.connect(str(socket_path))
        sock.sendall(line)
        chunks: list[bytes] = []
        while True:
            data = sock.recv(4096)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
    raw = b"".join(chunks).split(b"\n", 1)[0]
    if not raw:
        return {"ok": False, "fallback": True, "error": "empty response"}
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except ValueError as exc:
        return {"ok": False, "fallback": True, "error": f"invalid response: {exc}"}
    if isinstance(parsed, dict):
        return parsed
    return {"ok": False, "fallback": True, "error": "invalid response"}


def _parse_profile_arg(value: str) -> tuple[str | None, str | None]:
    try:
        parsed = uuid.UUID(value)
        return str(parsed), None
    except ValueError:
        return None, value


def main(argv: list[str], *, env: Mapping[str, str] = os.environ) -> int:
    from_shim = False
    from_open_shim = False
    profile_arg: str | None = None
    project_arg: str | None = None
    socket_arg: str | None = None
    positional: list[str] = []

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("-h", "--help"):
            print(USAGE, end="")
            return 0
        if arg == "--":
            positional.extend(argv[i + 1 :])
            break
        if arg == "--from-shim":
            from_shim = True
        elif arg == "--from-open-shim":
            from_shim = True
            from_open_shim = True
        elif arg == "--profile" and i + 1 < len(argv):
            i += 1
            profile_arg = argv[i]
        elif arg.startswith("--profile="):
            profile_arg = arg.split("=", 1)[1]
        elif arg == "--project" and i + 1 < len(argv):
            i += 1
            project_arg = argv[i]
        elif arg.startswith("--project="):
            project_arg = arg.split("=", 1)[1]
        elif arg == "--socket" and i + 1 < len(argv):
            i += 1
            socket_arg = argv[i]
        elif arg.startswith("--socket="):
            socket_arg = arg.split("=", 1)[1]
        elif arg.startswith("-"):
            if not from_shim:
                print(f"pcode open-url: unknown option: {arg}", file=sys.stderr)
            return FALLBACK_EXIT_CODE if from_shim else 1
        else:
            positional.append(arg)
        i += 1

    if len(positional) != 1:
        if not from_shim:
            print(USAGE, file=sys.stderr, end="")
        return FALLBACK_EXIT_CODE if from_shim else 1

    url = positional[0].strip()
    if not is_web_url(url):
        if not from_shim:
            print(
                f"pcode open-url: only http:// and https:// URLs are supported: {url}",
                file=sys.stderr,
            )
        return FALLBACK_EXIT_CODE if from_shim else 1

    if from_open_shim and dispatch_custom_browser(url, env=env):
        return 0

    sock_path = Path(socket_arg).expanduser() if socket_arg else default_socket_path(env)
    try:
        cwd = os.getcwd()
    except OSError:
        cwd = None

    profile_id: str | None = None
    profile_name: str | None = None
    if profile_arg:
        profile_id, profile_name = _parse_profile_arg(profile_arg.strip())
    else:
        profile_id = env.get(PROFILE_ID_ENV, "").strip() or None
        profile_name = env.get(PROFILE_NAME_ENV, "").strip() or None

    project_path = (project_arg or env.get(PROJECT_PATH_ENV, "")).strip() or None
    host_id = env.get(HOST_ID_ENV, "").strip() or None
    pane_id = env.get(PANE_ID_ENV, "").strip() or None

    try:
        resp = send_open_url(
            url,
            socket_path=sock_path,
            cwd=cwd,
            project_path=project_path,
            profile_id=profile_id,
            profile_name=profile_name,
            host_id=host_id,
            pane_id=pane_id,
            from_shim=from_shim,
        )
    except OSError as exc:
        if from_shim:
            return FALLBACK_EXIT_CODE
        print(f"pcode open-url: could not reach Pcode.app ({sock_path}): {exc}", file=sys.stderr)
        return 1

    if resp.get("ok") is True:
        return 0
    if from_shim or resp.get("fallback") is True:
        return FALLBACK_EXIT_CODE
    err = resp.get("error") or "failed to open URL"
    print(f"pcode open-url: {err}", file=sys.stderr)
    return 1
