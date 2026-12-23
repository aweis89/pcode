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
# `  - grok-4.7`, or `  * claude-opus-5-6 (default)` for the account's default.
MODEL_LINE = re.compile(r"^\s+[-*] (\S+)", re.MULTILINE)
SIGNED_OUT = "not authenticated"

_lock = threading.Lock()
_tried = False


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

    A process tries once, so a signed-out CLI isn't asked again and again.
    `force` asks regardless, for a sign-in that may have changed the account.
    """
    from pcode.antigravity import models_cache, remember_model_names

    global _tried
    path = models_cache(SYSTEM)
    with _lock:
        if not force and (_tried or _fresh(path)):
            return
        _tried = True
        if names := fetch():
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
