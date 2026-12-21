"""`/login grok`: run `grok login`, which keeps the credential itself.

The CLI prints a sign-in link and waits for the browser to finish, so there is
no code to paste and nothing for pcode to store.
"""

from __future__ import annotations

import asyncio
import re
import shutil
import subprocess
from collections.abc import Callable

from pcode.antigravity_login import _open_browser, _remote_session
from pcode.auth import LoginError
from pcode.grok import COMMAND, GROK

LOGIN_TIMEOUT_SECONDS = 300.0
URL = re.compile(r"https://\S+")


async def grok_login(
    notify: Callable[[str], None],
    *,
    open_browser: bool = True,
    timeout: float = LOGIN_TIMEOUT_SECONDS,
) -> None:
    executable = shutil.which(COMMAND)
    if executable is None:
        raise LoginError(f"{GROK.install_hint} Then retry /login grok.")
    process = await asyncio.create_subprocess_exec(
        executable,
        "login",
        # Finishes from any device, so it works over SSH too.
        "--device-auth",
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=GROK.env(),
    )
    assert process.stdout is not None
    last = ""
    opened = False
    try:
        async with asyncio.timeout(timeout):
            async for raw in process.stdout:
                line = raw.decode(errors="replace").strip()
                if not line:
                    continue
                last = line
                notify(line)
                if not opened and open_browser and (url := URL.search(line)):
                    opened = True
                    if not _remote_session():
                        await asyncio.to_thread(_open_browser, url.group(0))
            await process.wait()
    except TimeoutError:
        raise LoginError("Grok Build sign-in timed out. Run /login grok to try again.") from None
    finally:
        if process.returncode is None:
            process.kill()
            await process.wait()
    if process.returncode:
        raise LoginError(f"Grok Build sign-in did not complete: {last}. Run /login grok to retry.")
