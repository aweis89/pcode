"""The models a Grok Build account offers, read from `grok models`.

A `grok:` session caches the list too, but before the first one the picker
would have nothing to offer except the default.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import threading
import time

from pcode.grok import COMMAND, GROK, SYSTEM

FETCH_TIMEOUT = 5.0
FRESH_SECONDS = 24 * 60 * 60
RETRY_SECONDS = 60.0
# `  - grok-4.7`, or `  * claude-opus-5-6 (default)` for the account's default.
MODEL_LINE = re.compile(r"^\s+[-*] (\S+)", re.MULTILINE)
SIGNED_OUT = "not authenticated"

_lock = threading.Lock()
_retry_at = float("-inf")


def fetch() -> list[str]:
    """Every model ID `grok models` lists; [] when signed out or it fails."""
    if shutil.which(COMMAND) is None:
        return []
    try:
        listed = subprocess.run(
            [COMMAND, "--no-auto-update", "models"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=FETCH_TIMEOUT,
            env=GROK.env(),
        )
    except OSError, subprocess.SubprocessError:
        return []
    # Signed out it still lists a placeholder called `default`.
    if listed.returncode or SIGNED_OUT in listed.stdout + listed.stderr:
        return []
    return MODEL_LINE.findall(listed.stdout)


def refresh(*, force: bool = False) -> None:
    """Update the cached list if it is missing or a day old. Blocks: call it off the event loop.

    A failure is retried after a minute, so signing in from a terminal is noticed
    without asking a signed-out CLI every time.
    `force` asks regardless, for a sign-in that may have changed the account.
    """
    from pcode.antigravity import models_cache, remember_model_names

    global _retry_at
    path = models_cache(SYSTEM)
    with _lock:
        if not force and (time.monotonic() < _retry_at or _fresh(path)):
            return
        names = fetch()
        _retry_at = time.monotonic() + RETRY_SECONDS
        if names:
            remember_model_names(names, SYSTEM)
            try:
                os.utime(path)  # An unchanged list isn't rewritten, but is fresh again.
            except OSError:
                pass


def _fresh(path) -> bool:
    try:
        return time.time() - path.stat().st_mtime < FRESH_SECONDS
    except OSError:
        return False
