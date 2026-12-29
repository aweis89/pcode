"""Profile-aware plan usage for `pcode mobile`.

`pcode mobile --service` starts under launchd without direnv, so reading usage
in-process misses `~/.envrc` (for example `CLAUDE_CONFIG_DIR`) and would also
have to mutate the daemon's environment to read another profile. Cached reads
stay cheap and in-process per profile cache file; refreshes run one short-lived
child process per profile with `~`'s direnv environment and explicit
`--profile=<id>` isolation, shared across connected phones.
"""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import logging
import os
import signal
import sys
from collections.abc import Awaitable, Callable
from pathlib import Path

from pcode import profile_secrets
from pcode.antigravity import _state_dir
from pcode.auto_model import plan_usage
from pcode.preferences import config_dir
from pcode.profiles import (
    CREDENTIAL_ENV_VARS,
    DEFAULT_PROFILE_ID,
    PROFILE_ID_ENV,
    PROFILE_NAME_ENV,
    ProfileNotFoundError,
    _points_into_profiles_dir,
    apply_profile_env,
    is_valid_profile_id,
    load_profiles,
)

logger = logging.getLogger(__name__)

# Providers run in parallel (Claude 30s, Grok 25s); leave headroom for startup.
REFRESH_SECONDS = 60.0
UNKNOWN_PROFILE_ERROR = "That profile no longer exists on your Mac."
# Distinct from argparse / Python's exit code 2.
_PROFILE_NOT_FOUND_EXIT = 65


def list_profiles() -> list[dict[str, str]]:
    """Configured profiles (id and name only), Default first."""
    return [{"id": profile.id, "name": profile.name} for profile in load_profiles().profiles]


def resolve_profile(requested: object) -> tuple[str | None, list[dict[str, str]], str]:
    """Resolve `requested` (or Default when omitted) to its canonical ID and current list."""
    config = load_profiles()
    profiles = [{"id": profile.id, "name": profile.name} for profile in config.profiles]
    if requested is None:
        return config.default.id, profiles, ""
    if not isinstance(requested, str):
        return None, profiles, UNKNOWN_PROFILE_ERROR
    if not requested.strip():
        return config.default.id, profiles, ""
    found = config.profile(requested)
    if found is None or not is_valid_profile_id(found.id):
        return None, profiles, UNKNOWN_PROFILE_ERROR
    return found.id, profiles, ""


def _read_cached(profile_id: str) -> list[dict]:
    return plan_usage(refresh=False, profile_id=profile_id)


def _clean_base_env(environ: dict[str, str] | None = None) -> dict[str, str]:
    """Copy `environ` with any inherited pcode profile state scrubbed before `direnv exec ~`.

    Without this, an inherited non-default `PCODE_PROFILE_ID` would cause the child's
    `apply_profile_env(Default)` to treat itself as switching off a named profile and
    delete the `CLAUDE_CONFIG_DIR` / `CODEX_HOME` that `~/.envrc` just exported.
    """
    env = dict(os.environ if environ is None else environ)
    previous_id = env.pop(PROFILE_ID_ENV, "").strip().upper()
    env.pop(PROFILE_NAME_ENV, None)
    from_non_default = bool(previous_id and previous_id != DEFAULT_PROFILE_ID)
    for key in CREDENTIAL_ENV_VARS:
        if from_non_default or _points_into_profiles_dir(env.get(key, "")):
            env.pop(key, None)
    profile_secrets.withdraw(env)
    return env


async def _terminate(process: asyncio.subprocess.Process) -> None:
    if process.returncode is None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError, PermissionError, OSError:
            with contextlib.suppress(ProcessLookupError):
                process.kill()
        await process.wait()


async def _run_refresh_child(profile_id: str, *, max_age: float = 60.0) -> tuple[list[dict], str]:
    """Refresh `profile_id`'s usage in a child process with `~`'s direnv applied."""
    from pcode.remote import workspace_env

    folder = Path.home()
    base_env = _clean_base_env()
    env, problem = await asyncio.to_thread(workspace_env, folder, base_env)
    if problem:
        logger.warning("Could not load home environment for usage refresh: %s", problem)
        return [], f"Your Mac's environment did not load: {problem}"
    child_env = dict(base_env if env is None else env)
    # Keep daemon and child on the same config and state directories even if `~/.envrc` sets them.
    child_env["PCODE_CONFIG_DIR"] = str(config_dir())
    child_env["XDG_STATE_HOME"] = str(_state_dir().parent)
    process = await asyncio.create_subprocess_exec(
        sys.executable,
        "-P",
        "-m",
        "pcode.mobile_usage",
        f"--profile={profile_id}",
        f"--max-age={max_age}",
        cwd=folder,
        env=child_env,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
        start_new_session=True,
    )
    try:
        output, stderr = await asyncio.wait_for(process.communicate(), REFRESH_SECONDS)
    except TimeoutError:
        await _terminate(process)
        return [], "Your Mac took too long to read your usage."
    except asyncio.CancelledError:
        await _terminate(process)
        raise
    if process.returncode == _PROFILE_NOT_FOUND_EXIT:
        return [], UNKNOWN_PROFILE_ERROR
    if process.returncode != 0:
        first_err = next(
            (
                line.strip()[:200]
                for line in stderr.decode(errors="replace").splitlines()
                if line.strip()
            ),
            "",
        )
        logger.warning(
            "Usage refresh child for profile %s exited %s%s",
            profile_id,
            process.returncode,
            f": {first_err}" if first_err else "",
        )
        return [], "Your Mac could not read your usage."
    lines = [line for line in output.decode(errors="replace").splitlines() if line.strip()]
    try:
        reply = json.loads(lines[-1])
    except ValueError, IndexError:
        logger.warning("Usage refresh child for profile %s returned invalid output", profile_id)
        return [], "Your Mac could not read your usage."
    plans = reply.get("plans") if isinstance(reply, dict) else None
    if not isinstance(plans, list):
        return [], "Your Mac could not read your usage."
    return plans, ""


class UsageReader:
    """Reads and refreshes plan usage per profile, sharing one in-flight refresh per profile."""

    def __init__(
        self,
        *,
        refresher: Callable[[str], Awaitable[tuple[list[dict], str]]] | None = None,
    ) -> None:
        self._refresher = refresher or _run_refresh_child
        self._inflight: dict[str, asyncio.Task[tuple[list[dict], str]]] = {}

    async def read(self, profile: object = None, *, refresh: bool = False) -> dict:
        canonical_id, profiles, error = await asyncio.to_thread(resolve_profile, profile)
        if error or canonical_id is None:
            return {"error": error, "profile": "", "profiles": profiles, "plans": []}
        if not refresh:
            plans = await asyncio.to_thread(_read_cached, canonical_id)
            return {"error": "", "profile": canonical_id, "profiles": profiles, "plans": plans}
        plans, error = await self._refresh(canonical_id)
        if error == UNKNOWN_PROFILE_ERROR:
            profiles = await asyncio.to_thread(list_profiles)
            return {"error": error, "profile": "", "profiles": profiles, "plans": []}
        return {"error": error, "profile": canonical_id, "profiles": profiles, "plans": plans}

    async def _run_refresh(self, profile_id: str) -> tuple[list[dict], str]:
        try:
            return await self._refresher(profile_id)
        except asyncio.CancelledError:
            raise
        except Exception:
            logger.exception("Could not read plan usage for profile %s", profile_id)
            return [], "Your Mac could not read your usage."

    async def _refresh(self, profile_id: str) -> tuple[list[dict], str]:
        task = self._inflight.get(profile_id)
        if task is None or task.done():
            task = asyncio.create_task(self._run_refresh(profile_id))
            self._inflight[profile_id] = task
            task.add_done_callback(
                lambda done, pid=profile_id: (
                    self._inflight.pop(pid, None) if self._inflight.get(pid) is done else None
                )
            )
        return await asyncio.shield(task)

    async def close(self) -> None:
        tasks = list(self._inflight.values())
        self._inflight.clear()
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python -m pcode.mobile_usage")
    parser.add_argument("--profile", required=True)
    parser.add_argument("--max-age", type=float, default=60.0)
    args = parser.parse_args(argv)
    try:
        apply_profile_env(profile_id=args.profile, strict=True)
    except ProfileNotFoundError:
        return _PROFILE_NOT_FOUND_EXIT
    plans = plan_usage(refresh=True, max_age=args.max_age)
    print(json.dumps({"plans": plans}, ensure_ascii=False), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
