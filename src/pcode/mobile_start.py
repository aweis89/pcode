"""Starts, resumes and forks sessions for `pcode mobile`, each in a host of its own."""

from __future__ import annotations

import asyncio
import contextlib
import json
import sys
import time
from collections.abc import Callable
from pathlib import Path

from pcode import mac_privacy
from pcode.host_protocol import HostEntry, list_hosts
from pcode.host_protocol import _alive as alive
from pcode.mobile_sessions import Found

# Making a worktree and running its setup script can take minutes.
START_SECONDS = 300.0


class StartError(Exception):
    """Why a session could not be started, for the phone to show."""


async def _check_readable(folder: Path) -> None:
    """Refuse a project macOS keeps this service from reading, which would hang unexplained.

    The permission is the service's own: Pcode.app may read the same folder. Trying
    raises the prompt on the Mac, so the next try works once it is allowed.
    """
    if (name := await asyncio.to_thread(mac_privacy.guarded, folder)) is None:
        return
    found = await asyncio.to_thread(mac_privacy.access, folder)
    if found == mac_privacy.WAITING:
        raise StartError(
            f"Your Mac is asking whether to let pcode's phone service read your {name} folder. "
            "The prompt may call it Python. Click Allow there, then try again."
        )
    if found == mac_privacy.DENIED:
        raise StartError(
            f"macOS doesn't let pcode's phone service read your {name} folder. On your Mac, open "
            "System Settings > Privacy & Security > Files & Folders, allow it for Python, then "
            "try again."
        )


async def _spawn_host(folder: Path, *options: str) -> dict:
    """Start a host from `folder` as a pane in Pcode.app would; what it printed.

    In a process of its own: a project's profile and settings are applied to the
    whole process, and this one serves every project.
    """
    from pcode.remote import workspace_env

    await _check_readable(folder)
    env, problem = await asyncio.to_thread(workspace_env, folder)
    if problem:
        # Without it the session would run on this process's keys and tokens.
        raise StartError(f"This project's environment did not load: {problem}")
    process = await asyncio.create_subprocess_exec(
        *(
            sys.executable,
            "-P",
            "-m",
            "pcode.cli",
            "--host",
            "--spawn-only",
            *options,
        ),
        cwd=folder,
        env=env,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        output, _ = await asyncio.wait_for(process.communicate(), START_SECONDS)
    except TimeoutError:
        process.kill()
        await process.wait()
        raise StartError("pcode took too long to start a session.") from None
    try:
        reply = json.loads(output.decode().strip().splitlines()[-1])
    except ValueError, IndexError:
        raise StartError("pcode could not start a session.") from None
    if "trust" in reply:
        raise StartError(
            "This project runs its own code when a session starts, and you have not trusted "
            "it yet. Open a session in it on your Mac and answer the question there first."
        )
    if missing := reply.get("missing_project"):
        raise StartError(f"This session's project folder {missing} is no longer on your Mac.")
    if error := reply.get("error"):
        raise StartError(error)
    return reply


async def start_session(
    project: str, model: str = "", *, spawned: Callable[[str], None]
) -> HostEntry:
    """A new session in `project`, once it has finished starting. `spawned` hears its host's
    ID before that."""
    from pcode.remote import HostError, stop_entry
    from pcode.rpc import RemoteError

    options = ("--model", model) if model else ()
    host = await _spawn_host(Path(project), "--workspace", project, *options)
    spawned(host["id"])
    entry, error = await _started(host)
    if error:
        with contextlib.suppress(HostError, RemoteError, OSError):
            await stop_entry(entry)
        raise StartError(f"This session could not start: {error}")
    return entry


async def resume_session(found: Found) -> HostEntry:
    """A saved session running again, once it has finished starting.

    One whose model does not work is returned too: another model is what starts it.
    `_Keeper.resume` makes sure there is only one at a time.
    """
    from pcode.remote import HostError, stop_entry
    from pcode.rpc import RemoteError
    from pcode.sessions import is_open

    if await asyncio.to_thread(is_open, found.directory):
        raise StartError("This session is open in a terminal on your Mac. Continue it there.")
    folders = Path(found.info.workspace), Path(found.info.project or found.info.workspace)
    folder = next((folder for folder in folders if folder.is_dir()), Path.home())
    entry, _ = await _started(await _spawn_host(folder, "--continue", found.info.id))
    if entry.session_id not in ("", found.info.id):
        # Something else opened it first, so this host went on with a copy.
        with contextlib.suppress(HostError, RemoteError, OSError):
            await stop_entry(entry)
        raise StartError("This session was just opened on your Mac. Try again.")
    return entry


async def fork_session(
    found: Found,
    *,
    turn: str = "",
    keep_turn: bool = False,
    allows_startup_error: bool = False,
    spawned: Callable[[str], None],
) -> tuple[HostEntry, str]:
    """A new session forked from `found`, and any running-turn prompt handed back as a draft.

    Copies lock-free via `pcode --fork`, so `found` can be running a turn right now.
    `spawned` hears its host's ID before it has finished starting.
    """
    from pcode.remote import HostError, stop_entry
    from pcode.rpc import RemoteError

    folders = Path(found.info.workspace), Path(found.info.project or found.info.workspace)
    folder = next((folder for folder in folders if folder.is_dir()), Path.home())
    options = ["-c", found.info.id, "--fork", "--worktree"]
    if turn:
        options += ["--fork-turn", turn]
    if keep_turn:
        options.append("--fork-keep-turn")
    host = await _spawn_host(folder, *options)
    spawned(host["id"])
    entry, state = await _started_state(host)
    error = state.get("startup_error") or ""
    if error and not allows_startup_error:
        with contextlib.suppress(HostError, RemoteError, OSError):
            await stop_entry(entry)
        raise StartError(f"This session could not start: {error}")
    return entry, str(state.get("fork_draft") or "")


async def _started_state(spawned: dict) -> tuple[HostEntry, dict]:
    """The host `_spawn_host` started, once it has finished, and its `peek` state."""
    from pcode.remote import HostError, request_host
    from pcode.rpc import RemoteError

    deadline = time.monotonic() + START_SECONDS
    listed = False
    while time.monotonic() < deadline:
        entries = await asyncio.to_thread(list_hosts)
        entry = next((entry for entry in entries if entry.id == spawned["id"]), None)
        if entry is not None:
            listed = True
            try:
                state = await request_host(entry, "peek")
            except HostError, RemoteError, OSError:
                state = {"startup_pending": True}  # Its socket comes after its entry.
            if not state.get("startup_pending"):
                return entry, state
        elif listed or not alive(spawned["pid"]):
            raise StartError(f"The session stopped while starting. See {spawned['log']}")
        await asyncio.sleep(0.1)
    raise StartError(f"The session is taking too long to start. See {spawned['log']}")


async def _started(spawned: dict) -> tuple[HostEntry, str]:
    """The host `_spawn_host` started, once it has finished, and why it can't answer if so."""
    entry, state = await _started_state(spawned)
    return entry, state.get("startup_error") or ""


async def until_taken(entry: HostEntry) -> None:
    """Wait until the first message of a new session has begun a turn, or needs none."""
    from pcode.remote import HostError, request_host
    from pcode.rpc import RemoteError

    deadline = time.monotonic() + START_SECONDS
    while time.monotonic() < deadline:
        try:
            state = await request_host(entry, "peek")
        except HostError, RemoteError, OSError:
            if not alive(entry.pid):
                return
            await asyncio.sleep(0.2)  # Only slow to answer.
            continue
        activity = state["activity"]
        # It can wait for MCP servers, say, before a turn begins.
        if state["state"] == "working" or not (activity["busy"] or activity["queued"]):
            return
        await asyncio.sleep(0.2)
