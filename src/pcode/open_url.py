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
IN_FLIGHT_ENV = "PCODE_OPEN_SHIM_IN_FLIGHT"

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
    if raw:
        expanded = Path(raw).expanduser()
        if expanded.is_absolute():
            return expanded / "pcode"
    return Path.home() / ".local" / "state" / "pcode"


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


def _is_loop_target(
    exe: str,
    args: list[str],
    *,
    helper_path: str | None,
    shim_dir: str | None,
    path_env: str | None,
) -> bool:
    """True when invoking `exe` + `args` would recurse into Pcode's own shim/helper."""
    resolved = shutil.which(exe, path=path_env) if not os.path.isabs(exe) else exe
    candidates = [exe] + ([resolved] if resolved else [])
    helper_real = os.path.realpath(helper_path) if helper_path else None
    shim_real = os.path.realpath(shim_dir) if shim_dir else None

    # `pcode open-url ...` would re-enter this command.
    if os.path.basename(exe) == "pcode" and args[:1] == ["open-url"]:
        return True

    # Bare `open` / `/usr/bin/open` with no extra flags (or only `%s`) is redundant/recursive;
    # `open -a "Google Chrome" %s` or `/usr/bin/open -a Firefox` has flags and is allowed.
    non_placeholder_args = [a for a in args if a != "%s"]
    for item in candidates:
        try:
            real = os.path.realpath(item)
        except OSError:
            real = item
        if helper_real and real == helper_real:
            return True
        if shim_real and (real == shim_real or real.startswith(shim_real + os.sep)):
            return True
        is_bare_open = not non_placeholder_args and (
            os.path.basename(item) == "open" or item == "/usr/bin/open"
        )
        if is_bare_open:
            return True
    return False


def _has_custom_browser(env: Mapping[str, str] = os.environ) -> bool:
    raw = env.get("BROWSER", "").strip()
    if not raw:
        return False
    helper = env.get(BROWSER_HELPER_ENV, "").strip() or None
    return not (helper and raw == helper)


def dispatch_custom_browser(
    url: str,
    *,
    env: Mapping[str, str] = os.environ,
) -> bool:
    """Launch a user-configured `$BROWSER` (not Pcode's own helper).

    Supports Python `webbrowser`-style `:`-separated commands, unquoted executable
    paths containing spaces (e.g. `/Applications/Google Chrome.app/...`), optional
    `%s` substitution, and shell-quoted arguments. Returns True if a command ran.
    """
    raw = env.get("BROWSER", "").strip()
    if not raw:
        return False
    helper = env.get(BROWSER_HELPER_ENV, "").strip() or None
    shim_dir = env.get(OPEN_SHIM_DIR_ENV, "").strip() or None
    if helper and raw == helper:
        return False
    path_env = env.get("PATH")
    child_env = {**env, IN_FLIGHT_ENV: "1"}

    for entry in raw.split(os.pathsep):
        entry = entry.strip()
        if not entry:
            continue
        if helper and entry == helper:
            continue
        # Handle unquoted executable paths with spaces (common for macOS .app binaries).
        if os.path.isabs(entry) and os.path.isfile(entry) and os.access(entry, os.X_OK):
            parts = [entry]
        else:
            try:
                parts = shlex.split(entry)
            except ValueError:
                continue
        if not parts:
            continue
        exe, extra = parts[0], parts[1:]
        if _is_loop_target(exe, extra, helper_path=helper, shim_dir=shim_dir, path_env=path_env):
            continue
        resolved = exe if os.path.isabs(exe) else shutil.which(exe, path=path_env)
        if not resolved or not os.path.isfile(resolved) or not os.access(resolved, os.X_OK):
            continue
        if any("%s" in part for part in extra):
            cmd = [resolved] + [part.replace("%s", url) for part in extra]
        else:
            cmd = [resolved, *extra, url]
        try:
            subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                env=child_env,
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
    check_only: bool = False,
    timeout: float = TIMEOUT_SECONDS,
) -> dict:
    """Send an open-url request to Pcode.app and return its JSON response."""
    payload: dict[str, object] = {"url": url, "from_shim": from_shim}
    if check_only:
        payload["check_only"] = True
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

    sock_path = Path(socket_arg).expanduser() if socket_arg else default_socket_path(env)

    # When invoked by the `open` PATH shim with a user-configured custom $BROWSER,
    # check live routing status on the socket first so disabling the setting (or
    # quitting Pcode.app) immediately falls back to /usr/bin/open.
    if from_open_shim and _has_custom_browser(env):
        try:
            check = send_open_url(url, socket_path=sock_path, from_shim=True, check_only=True)
        except OSError:
            return FALLBACK_EXIT_CODE
        if check.get("ok") is not True:
            return FALLBACK_EXIT_CODE
        if dispatch_custom_browser(url, env=env):
            return 0

    explicit_override = bool(profile_arg or project_arg)
    try:
        cwd: str | None = os.getcwd()
    except OSError:
        cwd = None

    profile_id: str | None = None
    profile_name: str | None = None
    if profile_arg:
        profile_id, profile_name = _parse_profile_arg(profile_arg.strip())
    else:
        profile_id = env.get(PROFILE_ID_ENV, "").strip() or None
        profile_name = env.get(PROFILE_NAME_ENV, "").strip() or None

    if project_arg:
        project_path: str | None = project_arg.strip() or None
    elif profile_arg:
        # Explicit --profile without --project: do not inherit the current session's
        # project/cwd, which would override the requested profile's space.
        project_path = None
        cwd = None
    else:
        project_path = env.get(PROJECT_PATH_ENV, "").strip() or None

    # Explicit --profile or --project bypasses locking onto the current session pane.
    host_id = None if explicit_override else (env.get(HOST_ID_ENV, "").strip() or None)
    pane_id = None if explicit_override else (env.get(PANE_ID_ENV, "").strip() or None)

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
    if from_shim:
        return FALLBACK_EXIT_CODE
    err = resp.get("error") or "failed to open URL"
    print(f"pcode open-url: {err}", file=sys.stderr)
    return 1
