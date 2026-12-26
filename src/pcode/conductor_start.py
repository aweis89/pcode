"""One per-profile Conductor launch path for the app and agent requests."""

import argparse
import asyncio
import json
import math
import os
import subprocess
import tempfile
import threading
from contextlib import suppress
from dataclasses import asdict, replace
from pathlib import Path

from filelock import FileLock

from pcode import profiles, remote, sessions
from pcode.conductor_tools import conductor_state_dir
from pcode.host_protocol import HostEntry, host_dir, list_hosts, remove_entry
from pcode.preferences import load_preferences
from pcode.profiles import DEFAULT_PROFILE_ID
from pcode.remote import HostError
from pcode.rpc import RemoteError
from pcode.spare_host import AdoptedProcess

# An agent runs inside a project. Never pass its direnv, proxy, credentials or
# Python environment into a global session. Apply the profile to a copy below.
_BASE_ENV = frozenset(
    "HOME USER LOGNAME SHELL TMPDIR TERM LANG LANGUAGE TZ __CFBundleIdentifier "
    "SSL_CERT_FILE SSL_CERT_DIR REQUESTS_CA_BUNDLE XDG_CONFIG_HOME XDG_CACHE_HOME "
    "XDG_STATE_HOME XDG_DATA_HOME PCODE_CONFIG_DIR PCODE_SESSION_DIR PCODE_HOST_DIR "
    "PCODE_TASK_DIR PCODE_MEMORY_DIR PCODE_SPARE_HOST PCODE_NO_UPDATE_CHECK PCODE_WORKTREE_SWEEP "
    "PCODE_TEST_RUN PYDANTIC_AI_NO_BANNER".split()
)
_POINTER = "current-session.json"
_Process = subprocess.Popen | AdoptedProcess


def record_conductor_session(
    profile_id: str, session_id: str, *, workspace: Path | None = None
) -> None:
    """An empty ID is an explicit reset, distinct from no pointer on older installs."""
    with suppress(OSError):
        target = (workspace or conductor_state_dir(profile_id)) / _POINTER
        with tempfile.NamedTemporaryFile(mode="w", dir=target.parent, delete_on_close=False) as f:
            json.dump({"session_id": session_id}, f)
            f.close()
            os.replace(f.name, target)


def record_conductor_reset(profile_id: str, *, workspace: Path | None = None) -> None:
    record_conductor_session(profile_id, "", workspace=workspace)


def _resume(workspace: Path, app: argparse.Namespace | None) -> tuple[str | None, str | None]:
    """Resolve the UI selection, or the last saved conversation for an agent request."""
    root = app.session_dir if app else sessions.session_root()
    if app:
        selector = app.resume
    else:
        try:
            selector = json.loads((workspace / _POINTER).read_text())["session_id"]
        except FileNotFoundError:
            for info in sessions.list_sessions(root):
                if Path(info.workspace).resolve() == workspace and not sessions.is_open(
                    root / info.id
                ):
                    return info.id, info.model
            return None, None
        except OSError, ValueError, KeyError, TypeError:
            return None, None
    if isinstance(selector, str) and selector:
        with suppress(sessions.SessionError, OSError, ValueError):
            path = sessions.resolve_session(selector, root, workspace)
            info = sessions.read_info(path)
            if Path(info.workspace).resolve() == workspace and (
                app or not (info.archived_at or sessions.is_open(path))
            ):
                return path.name, info.model
    return None, None


def _publish(entry: HostEntry) -> None:
    # Make the reservation visible before releasing the lock, but never replace
    # the child's own entry if it already registered while spawn_host returned.
    directory = host_dir()
    with tempfile.NamedTemporaryFile(mode="w", dir=directory) as f:
        json.dump(asdict(entry), f)
        f.flush()
        with suppress(FileExistsError):
            os.link(f.name, directory / f"{entry.id}.json")


def _start(
    profile_id: str, *, app: argparse.Namespace | None = None, timeout: float = 30
) -> tuple[HostEntry, _Process | None]:
    """Discover or reserve one host. Never hold the cross-process lock during readiness."""
    # Either caller may win the race. Use the same profile credentials and tool
    # search path regardless of which process starts this shared host.
    env = {k: v for k, v in os.environ.items() if k in _BASE_ENV or k.startswith("LC_")}
    env["PATH"] = os.pathsep.join(
        (str(Path.home() / ".local/bin"), "/opt/homebrew/bin", "/usr/local/bin", os.defpath)
    )
    resolved = profiles.apply_profile_env(profile_id=profile_id, strict=app is None, env=env)
    if resolved:
        profile_id = resolved.profile.id
    workspace = ((app and app.workspace) or conductor_state_dir(profile_id)).resolve()
    workspace.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = host_dir()
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock = directory / f"conductor-{profile_id.lower()}.lock"
    with FileLock(lock, timeout=timeout):
        hosts = [h for h in list_hosts(include_conductor=True) if h.conductor]
        for host in hosts:
            if host.profile_id.upper() == profile_id.upper():
                return host, None

        resume, saved_model = _resume(workspace, app)
        if app and resume and not app.fork:
            # Only the app can replace a stale host holding its selected conversation.
            for host in hosts:
                if host.session_id == resume and Path(host.workspace).resolve() == workspace:
                    with suppress(HostError, RemoteError, OSError):
                        asyncio.run(remote.stop_entry(host, keep_worktree=True))

        prefs = load_preferences(profile_id=profile_id, workspace=workspace)
        model = (
            saved_model or (app and app.model) or prefs.get("conductor_model") or prefs.get("model")
        )
        sandbox = None
        if app:
            sandbox = True if app.sandbox else (False if app.no_sandbox else None)
        identity, process, log = remote.spawn_host(
            identity=remote.app_host_id() if app else None,
            model=model or None,
            workspace=workspace,
            resume=resume,
            session_dir=app.session_dir if app else None,
            no_save=app.no_save if app else False,
            no_worktree=True,
            sandbox=sandbox,
            fork=app.fork if app else False,
            fork_turn=app.fork_turn if app else None,
            fork_keep_turn=getattr(app, "fork_keep_turn", False),
            conductor=True,
            conductor_profile=profile_id,
            env=env,
        )
        if isinstance(process, subprocess.Popen):
            threading.Thread(target=process.wait, daemon=True).start()
        entry = HostEntry(
            id=identity,
            pid=process.pid,
            model=model or "",
            workspace=str(workspace),
            session_id="" if app and app.fork else resume or "",
            log=str(log),
            conductor=True,
            profile_id=profile_id,
        )
        try:
            _publish(entry)
        except OSError:
            process.terminate()
            raise
        if app and not app.fork:
            record_conductor_session(profile_id, resume or "", workspace=workspace)
        return entry, process


def spawn_conductor_for_app(args: argparse.Namespace) -> dict:
    profile_id = (load_preferences().get("conductor_profile") or "").strip()
    entry, process = _start(profile_id or DEFAULT_PROFILE_ID, app=args)
    return {
        "id": entry.id,
        "socket": str(entry.socket),
        "log": entry.log or "",
        "pid": entry.pid,
        "existing": process is None,
    }


async def _ready(entry: HostEntry, process: _Process | None) -> HostEntry:
    while True:
        if process is not None:
            if process.poll() is not None:
                raise HostError("Conductor exited before becoming ready.")
        elif not remote._running(entry.pid):
            raise HostError("Existing Conductor exited before becoming ready.")
        try:
            snapshot = await remote.request_host(entry, "peek", timeout=2)
        except HostError, OSError, RemoteError:
            pass  # The socket may not be listening yet.
        else:
            if snapshot.get("startup_error"):
                raise HostError("Conductor startup failed.")
            if not snapshot.get("startup_pending"):
                # The reservation predates registration and may still say "starting".
                return replace(
                    entry,
                    state=snapshot.get("state", entry.state),
                    session_id=snapshot.get("session_id", entry.session_id),
                    model=snapshot.get("model", entry.model),
                )
        await asyncio.sleep(0.05)


async def ensure_conductor(profile_id: str, *, timeout: float = 30) -> HostEntry:
    """Wait for a usable detached host without attaching or exposing host logs."""
    if not isinstance(profile_id, str) or not profile_id.strip():
        raise HostError("A Conductor profile_id is required.")
    if not math.isfinite(timeout) or timeout <= 0:
        raise HostError("Conductor readiness timeout must be positive.")
    deadline = asyncio.get_running_loop().time() + timeout
    for attempt in range(2):
        try:
            remaining = max(0, deadline - asyncio.get_running_loop().time())
            entry, process = await asyncio.to_thread(_start, profile_id.strip(), timeout=remaining)
        except TimeoutError as error:
            raise HostError("Timed out acquiring the Conductor launch lock.") from error
        except (OSError, ValueError, RuntimeError) as error:
            raise HostError(str(error)) from error
        try:
            async with asyncio.timeout_at(deadline):
                return await _ready(entry, process)
        except (HostError, TimeoutError) as error:
            # Publication made this a shared host. Even its launcher must not kill
            # a slow boot or remove the reservation while another client attaches.
            if process is not None and process.poll() is not None:
                remove_entry(entry.id)
            elif process is None and not attempt and not remote._running(entry.pid):
                continue  # A concurrent launcher lost its host. Re-check under the lock.
            if isinstance(error, TimeoutError):
                raise HostError("Conductor did not become ready in time.") from error
            raise
    raise HostError("Conductor failed to start.")
