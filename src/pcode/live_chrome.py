"""Starting a hidden Chrome on a profile of ours."""

import asyncio
import getpass
import json
import os
import plistlib
import re
import shlex
import subprocess
import time
from collections.abc import Callable
from pathlib import Path
from xml.parsers.expat import ExpatError

from pcode.browser import CHROME_START_SECONDS, _free_port, chrome_executable

# Chrome's own output, in its profile. It says there where it listens.
LOG = "chrome.log"
_LISTENING = re.compile(r"^DevTools listening on (ws://127\.0\.0\.1:\d+/\S+)\s*$", re.MULTILINE)
# Taken on 127.0.0.1, it settles for IPv6, and then for not listening at all.
_PORT_TAKEN = re.compile(r"DevTools listening on ws://\[|Cannot start http server for devtools")


def browser_app() -> str:
    """The browser to use in place of Chrome, as its app's path, or "" for Chrome.

    The user's choice (`live_browser_app`), else Edge where Chrome isn't installed. An
    employer-managed Chrome stays the choice: leaving it is the user's to decide.
    `PCODE_BROWSER_CHROME` overrides both, as it does for every browser pcode starts.
    """
    if os.environ.get("PCODE_BROWSER_CHROME", "").strip():
        return ""
    from pcode.preferences import read_preferences

    # Not `load_preferences`, which skips what it can't read, and so would pick Chrome.
    chosen = read_preferences().get("live_browser_app")
    if chosen is None:
        found = chrome_executable() or ""
        if _bundle_id(found) == "com.microsoft.edgemac":
            return str(_bundle(found))
        return found if Path(found).name.startswith("microsoft-edge") else ""
    if not isinstance(chosen, str) or not chosen.strip():
        raise ValueError("`live_browser_app` must be the path of a browser app.")
    return os.path.normpath(Path(chosen.strip()).expanduser())


def kept_for(app: str) -> str:
    """Whose logins `browser_app`'s choice uses: "" for Chrome, whether chosen or found."""
    return "" if app and _bundle_id(app) == "com.google.Chrome" else app


def executable(chosen: str) -> str:
    """The browser to run. One the user chose is never swapped for Chrome: an employer may
    manage that one, which is a reason to choose."""
    path = Path(chosen or chrome_executable() or "")
    if not path.name:
        raise RuntimeError("Install Google Chrome or Microsoft Edge to use the browser.")
    if path.suffix == ".app":
        name = _plist(path / "Contents" / "Info.plist").get("CFBundleExecutable")
        if isinstance(name, str) and name:
            path = path / "Contents" / "MacOS" / name
    if chosen and not (path.is_file() and os.access(path, os.X_OK)):
        raise RuntimeError(
            f"{chosen} isn't a browser pcode can run. Choose another in Settings > Browser."
        )
    if _bundle_id(path).startswith("com.vivaldi."):
        raise RuntimeError(
            "Vivaldi draws pages at the wrong size, so clicks would miss. Use another browser, "
            "such as Chrome or Edge."
        )
    return str(path)


def _bundle(executable: str | Path) -> Path | None:
    """The `.app` a program is in."""
    path = Path(executable).resolve()
    return next((p for p in (path, *path.parents) if p.suffix == ".app"), None)


def _bundle_id(executable: str | Path) -> str:
    if not executable or (app := _bundle(executable)) is None:
        return ""
    info = _plist(app / "Contents" / "Info.plist")
    return str(info.get("CFBundleIdentifier") or "")


def _plist(path: Path) -> dict:
    try:
        found = plistlib.loads(path.read_bytes())
    except OSError, ValueError, ExpatError:
        return {}
    return found if isinstance(found, dict) else {}


# Where macOS keeps what an organization's device management sets, for the Mac and per user.
MANAGED_PREFERENCES = Path("/Library/Managed Preferences")
# Browsers to offer in place of a managed one, those that update themselves first.
_UNMANAGED = ("Google Chrome", "Microsoft Edge", "Chromium", "Brave Browser")
APPLICATIONS = Path("/Applications")


def _forces_extensions(bundle_id: str) -> bool:
    """Whether an organization can put extensions in this browser, whatever its profile.

    An enrollment token counts: the policies then come from its servers, not from this Mac.
    """
    if not bundle_id:
        return False
    for folder in (MANAGED_PREFERENCES, MANAGED_PREFERENCES / getpass.getuser()):
        policy = _plist(folder / f"{bundle_id}.plist")
        if policy.get("CloudManagementEnrollmentToken") or policy.get("ExtensionInstallForcelist"):
            return True
        settings = policy.get("ExtensionSettings")
        if isinstance(settings, dict) and any(
            isinstance(rule, dict)
            and rule.get("installation_mode") in ("force_installed", "normal_installed")
            for rule in settings.values()
        ):
            return True
    return False


def managed(executable: str) -> dict[str, str] | None:
    """The browser's name when an organization manages it, and another to use `instead`."""
    if not _forces_extensions(_bundle_id(executable)):
        return None
    instead = ""
    # With that set, choosing another in the settings would change nothing.
    fixed = os.environ.get("PCODE_BROWSER_CHROME", "").strip()
    for name in () if fixed else _UNMANAGED:
        app = APPLICATIONS / f"{name}.app"
        bundle_id = str(_plist(app / "Contents" / "Info.plist").get("CFBundleIdentifier") or "")
        if not bundle_id or _forces_extensions(bundle_id):
            continue
        # One macOS won't open, damaged or quarantined, can't say its version either.
        if user_agent(str(app / "Contents" / "MacOS" / name), seconds=5):
            instead = str(app)
            break
    app = _bundle(executable)
    return {"browser": app.stem if app else "", "instead": instead}


def user_agent(executable: str, seconds: float = CHROME_START_SECONDS) -> str | None:
    """What this Chrome calls itself with a window; hidden, it says HeadlessChrome.

    Sites turn that name away. A flag rather than a command per page, so popups, workers
    and first requests carry it too. Chrome itself reports only its major version.
    A cold start on a busy machine can take over 5 seconds to say its version, and giving
    up means sites see HeadlessChrome.
    """
    try:
        version = subprocess.run(
            [executable, "--version"], capture_output=True, text=True, timeout=seconds
        ).stdout
    except OSError, subprocess.SubprocessError:
        return None
    if not (found := re.search(r"\b(\d+)(?:\.\d+){3}\b", version)):
        return None
    return (
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        f"(KHTML, like Gecko) Chrome/{found[1]}.0.0.0 Safari/537.36"
    ) + (f" Edg/{found[1]}.0.0.0" if "Edge" in version else "")


def start(executable: str, profile: Path, agent: str | None) -> subprocess.Popen:
    """Start Chrome, and name it in the profile so it can be found if this host dies."""
    command = [
        executable,
        "--headless=new",
        # Not 0: Chrome takes that for automation and says so to pages, and Google
        # then refuses to sign the user in.
        f"--remote-debugging-port={_free_port()}",
        f"--user-data-dir={profile}",
        "--no-first-run",
        "--no-default-browser-check",
        # Playwright never sees a page come back from it, and waits a minute for one.
        "--disable-back-forward-cache",
        "--log-level=3",  # Hidden, it repeats display errors for as long as it runs.
        "--window-size=1280,900",
        # Frames stream at the scale Chrome starts with, not a page's own setting.
        "--force-device-scale-factor=2",
        *([f"--user-agent={agent}"] if agent else []),
        *shlex.split(os.environ.get("PCODE_LIVE_BROWSER_ARGS", "")),
        "about:blank",
    ]
    with open(profile / LOG, "wb") as log:
        process = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=log,
            start_new_session=True,
        )
    try:
        owner = {"host": os.getpid(), "chrome": process.pid}
        (profile / "owner.json").write_text(json.dumps(owner))
    except BaseException:
        process.kill()  # Nobody else knows of it yet.
        process.wait()
        raise
    return process


async def ready(
    process: subprocess.Popen, profile: Path, closed: Callable[[], bool] = lambda: False
) -> str:
    """The address of its debugging socket, once it listens."""
    deadline = time.monotonic() + CHROME_START_SECONDS
    while time.monotonic() < deadline and not closed():
        if process.poll() is not None:
            raise RuntimeError(f"The browser exited at startup (code {process.returncode}).")
        # From this Chrome itself: asking the port could reach whatever else took it.
        said = (profile / LOG).read_text(errors="replace")
        if found := _LISTENING.search(said):
            return found[1]
        if _PORT_TAKEN.search(said):
            raise RuntimeError("Another program took Chrome's port. Try again.")
        await asyncio.sleep(0.05)
    raise RuntimeError(
        "The live browser was closed."
        if closed()
        else f"The browser did not start within {CHROME_START_SECONDS}s."
    )
