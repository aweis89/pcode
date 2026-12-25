"""Starting a hidden Chrome on a profile of ours."""

import asyncio
import json
import os
import re
import shlex
import subprocess
import time
from collections.abc import Callable
from pathlib import Path

from pcode.browser import CHROME_START_SECONDS, _read_port_file


def user_agent(executable: str) -> str | None:
    """What this Chrome calls itself with a window; hidden, it says HeadlessChrome.

    Sites turn that name away. A flag rather than a command per page, so popups, workers
    and first requests carry it too. Chrome itself reports only its major version.
    """
    try:
        version = subprocess.run(
            [executable, "--version"], capture_output=True, text=True, timeout=5
        ).stdout
    except OSError, subprocess.SubprocessError:
        return None
    if not (found := re.search(r"\b(\d+)(?:\.\d+){3}\b", version)):
        return None
    return (
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        f"(KHTML, like Gecko) Chrome/{found[1]}.0.0.0 Safari/537.36"
    )


def start(executable: str, profile: Path, agent: str | None) -> subprocess.Popen:
    """Start Chrome, and name it in the profile so it can be found if this host dies."""
    (profile / "DevToolsActivePort").unlink(missing_ok=True)
    process = subprocess.Popen(
        [
            executable,
            "--headless=new",
            "--remote-debugging-port=0",
            f"--user-data-dir={profile}",
            "--no-first-run",
            "--no-default-browser-check",
            "--window-size=1280,900",
            # Frames stream at the scale Chrome starts with, not a page's own setting.
            "--force-device-scale-factor=2",
            *([f"--user-agent={agent}"] if agent else []),
            *shlex.split(os.environ.get("PCODE_LIVE_BROWSER_ARGS", "")),
            "about:blank",
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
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
            raise RuntimeError(f"Chrome exited at startup (code {process.returncode}).")
        if found := _read_port_file(profile / "DevToolsActivePort"):
            return f"ws://127.0.0.1:{found[0]}{found[1]}"
        await asyncio.sleep(0.05)
    raise RuntimeError(
        "The live browser was closed."
        if closed()
        else f"Chrome did not start within {CHROME_START_SECONDS}s."
    )
