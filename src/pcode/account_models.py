"""Account-specific model lists from ChatGPT and the Antigravity and Grok Build CLIs.

A session caches the list too, but before the first one the pickers would have
nothing to offer except the default, and nothing would correct a wrong list.
"""

from __future__ import annotations

import asyncio
import re
import shutil
import subprocess
import threading
import time
from collections.abc import Iterable

PROVIDERS = ("antigravity", "grok", "openai-codex")
FETCH_TIMEOUT = 10.0
FRESH_SECONDS = 24 * 60 * 60
RETRY_SECONDS = 60.0
# `  - grok-4.7`, or `  * claude-opus-5-6 (default)` for the account's default.
GROK_LINE = re.compile(r"^\s+[-*] (\S+)", re.MULTILINE)
GROK_SIGNED_OUT = "not authenticated"
# `gemini-4-neon-high<TAB>Gemini Neon (High)`: a line for each effort of a model.
AGY_LINE = re.compile(r"^(\S+)\t(.+)$", re.MULTILINE)
# What `agy --effort` takes.
AGY_EFFORTS = frozenset({"none", "low", "medium", "high", "xhigh", "max"})

_locks = {provider: threading.Lock() for provider in PROVIDERS}
_retry_at: dict[str, float] = {}


# Never persist the plan catalog or reuse it after switching profiles or signing in.
_plan_listing: tuple[object, float, tuple[str, ...]] | None = None


def _plan_key():
    from pcode.codex_login import credentials_path

    path = credentials_path()
    try:
        return path, path.stat().st_mtime_ns
    except OSError:
        return None


def plan_models() -> tuple[str, ...]:
    listing = _plan_listing
    return listing[2] if listing and listing[0] == _plan_key() else ()


async def _plan_models() -> tuple[str, ...]:
    import os
    from typing import Any

    from pcode.llm_proxy import ChatGPTProvider

    provider = ChatGPTProvider(os.environ.get("PCODE_LLM_PROXY", "").strip())
    async with provider, asyncio.timeout(FETCH_TIMEOUT):
        data = await provider.client.get(
            "/models", cast_to=dict[str, Any], options={"max_retries": 0}
        )
        return tuple(
            row["slug"]
            for row in data["models"]
            if row.get("visibility") == "list" and isinstance(row.get("slug"), str)
        )


def _refresh_plan(force: bool) -> None:
    global _plan_listing
    key = _plan_key()
    if key is None:
        _plan_listing = None
        return
    if (
        not force
        and _plan_listing
        and key == _plan_listing[0]
        and time.monotonic() < _plan_listing[1]
    ):
        return
    try:
        names = asyncio.run(_plan_models())
        # A token refresh atomically replaces the credential file. Fetch once
        # more against the new stamp rather than attributing an old response
        # to what could also be a different account.
        if key != (current := _plan_key()) and current is not None:
            key = current
            names = asyncio.run(_plan_models())
    except Exception:
        # A picker must still work offline or with an expired login.
        names = plan_models()
    _plan_listing = (key, time.monotonic() + (FRESH_SECONDS if names else RETRY_SECONDS), names)


def fetch(provider: str) -> list[str]:
    """Every model ID the provider's CLI lists; [] when signed out or it fails."""
    if provider == "grok":
        from pcode.grok import COMMAND, GROK

        listed = _run([COMMAND, "--no-auto-update", "models"], GROK.env())
        # Signed out it still lists a placeholder called `default`.
        return [] if GROK_SIGNED_OUT in listed else GROK_LINE.findall(listed)
    from pcode.antigravity import COMMAND, child_env

    listed = _run([COMMAND, "models"], child_env())
    names = (_without_effort(name, label) for name, label in AGY_LINE.findall(listed))
    return list(dict.fromkeys(names))


def _run(command: list[str], env: dict[str, str]) -> str:
    """What `command` printed; empty when it is missing or failed."""
    if shutil.which(command[0]) is None:
        return ""
    try:
        listed = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=FETCH_TIMEOUT,
            env=env,
        )
    except OSError, subprocess.SubprocessError:
        return ""
    return "" if listed.returncode else f"{listed.stdout}\n{listed.stderr}"


def _without_effort(name: str, label: str) -> str:
    """The ID a session takes: `gemini-4-neon` for `gemini-4-neon-high`, "Gemini Neon (High)".

    Not every such ending is an effort: `gemini-pro-orchestrator-neon` is an "Orchestrator (Neon)".
    """
    base, _, effort = name.rpartition("-")
    is_effort = effort in AGY_EFFORTS and label.strip().casefold().endswith(f"({effort})")
    return base if is_effort else name


def refresh(providers: Iterable[str], *, force: bool = False) -> None:
    """Update the cached lists of those of `providers` that have one, when missing, a day
    old, or contradicted by a session since. Blocks: call it off the event loop.

    A failure is retried after a minute, so signing in from a terminal is noticed
    without asking a signed-out CLI every time.
    `force` asks regardless, for a sign-in that may have changed the account.
    """
    # Daemon threads, unlike an executor's: quitting pcode must not wait for a slow CLI.
    asked = [
        threading.Thread(target=_refresh, args=(provider, force), daemon=True)
        for provider in PROVIDERS
        if provider in providers
    ]
    for thread in asked:
        thread.start()
    for thread in asked:
        thread.join()


def _refresh(provider: str, force: bool) -> None:
    from pcode.antigravity import forget_listing, models_listed_at, remember_model_names

    with _locks[provider]:
        if provider == "openai-codex":
            _refresh_plan(force)
            return
        if not force and (
            time.monotonic() < _retry_at.get(provider, float("-inf"))
            or 0 <= time.time() - models_listed_at(provider) < FRESH_SECONDS
        ):
            return
        names = fetch(provider)
        _retry_at[provider] = time.monotonic() + RETRY_SECONDS
        if names:
            remember_model_names(names, provider, listed=True)
        elif force:
            forget_listing(provider)  # It may be another account's.
