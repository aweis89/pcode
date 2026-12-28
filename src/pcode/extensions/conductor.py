"""Inspect, query, and coordinate other pcode session hosts.

Lets a session act as a conductor over other open `/attach` hosts and saved
historical sessions:
- `list_hosts` / `inspect_host` (read-only, also available to workers) for
  discovering open/stopped hosts and reading live plan, job, and busy state.
- `ask_host` (headless `/btw`) for asking a session a side question against
  its full context without mutating its main thread or waiting behind a turn.
- `send_to_host` / `wait_for_hosts` / `stop_host` / `start_session` for
  actively driving, spawning, or closing other sessions.

`ask_host` and `send_to_host` accept either a running host ID or a saved
session ID, resuming a stopped or historical session in its original workspace
automatically. Disabled inside unattended remote-profile hosts.
"""

from __future__ import annotations

import asyncio
import os
import subprocess
import threading
import time
from pathlib import Path
from typing import Literal

from pydantic_ai import ModelRetry, RunContext, Tool
from pydantic_ai.capabilities import Capability
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.tools import ToolDefinition

from pcode import remote, remote_profile
from pcode.aside import ASIDE_TIMEOUT_SECONDS
from pcode.conversation_ids import base_conversation
from pcode.gateway import send_nowait, wait_for_session_id
from pcode.host_protocol import HostEntry, host_dir, list_stopped
from pcode.host_protocol import list_hosts as discover_hosts
from pcode.notifications import publish_traffic
from pcode.prompt_source import linked_source
from pcode.remote import HostError
from pcode.rpc import RemoteError
from pcode.session_paths import workspace_present
from pcode.steering import WaitEnded, steering_mark, wait_unless_steered
from pcode.worker_channel import current_worker

PARENT_DESCRIPTION = (
    "Inspect, query, start, steer, or stop other pcode sessions/hosts, and coordinate "
    "shared project resources or outcome requests with Conductor."
)
WORKER_DESCRIPTION = "Inspect live state of other pcode session hosts (list_hosts, inspect_host)."

PARENT_INSTRUCTIONS = (
    "You can inspect, query, and manage other pcode sessions. "
    "For triaging many open or historical sessions, start with list_hosts (or search_sessions) "
    "and delegate parallel read-only workers using inspect_host and read_session so this "
    "conversation stays concise. Use ask_host for a side question against a session's full "
    "context without mutating its main thread (ask it to inspect/report only if you want no "
    "workspace edits, as side questions still have normal workspace tools), send_to_host "
    "(with wait=False + wait_for_hosts for parallel fan-out) to send work or steer a session "
    "mid-turn, start_session to spin up a new session (in this or another project), "
    "and stop_host to close finished idle sessions."
)

WORKER_INSTRUCTIONS = (
    "Use list_hosts and inspect_host to check live session host state (plan, running jobs, "
    "activity, busy reason) alongside read_session for saved turns."
)

PARENT_ONLY_TOOLS = frozenset(
    {
        "ask_host",
        "send_to_host",
        "wait_for_hosts",
        "stop_host",
        "start_session",
        "project_resources",
        "request_conductor",
        "my_requests",
        "cancel_request",
    }
)

StateFilter = Literal["all", "working", "idle", "stopped"]
WaitMode = Literal["all", "any"]

# Serialize concurrent auto-resumes for the same saved session ID so parallel
# tool calls (e.g. ask_host + send_to_host) spawn at most one host.
_resume_locks: dict[str, asyncio.Lock] = {}


def _resume_lock(session_id: str) -> asyncio.Lock:
    lock = _resume_locks.get(session_id)
    if lock is None:
        lock = asyncio.Lock()
        _resume_locks[session_id] = lock
    return lock


def _reap(process) -> None:
    """Reap a long-lived resumed host when it exits without blocking asyncio shutdown."""
    if not isinstance(process, subprocess.Popen):
        return  # Forked from a spare, which reaps it.
    threading.Thread(target=process.wait, name="conductor-reap", daemon=True).start()


def _current_pid() -> int:
    return os.getpid()


def _self_session(ctx: RunContext) -> str:
    return base_conversation(getattr(ctx, "conversation_id", None)) or ""


def _in_worker(ctx: RunContext) -> bool:
    return (
        current_worker() is not None
        or getattr(getattr(ctx, "agent", None), "name", None) == "worker"
    )


def _is_self(entry: HostEntry, my_session: str) -> bool:
    return entry.pid == _current_pid() or (bool(my_session) and entry.session_id == my_session)


def _entry_summary(entry: HostEntry, my_session: str) -> dict:
    return {
        "host_id": entry.id,
        "session_id": entry.session_id,
        "workspace": entry.workspace,
        "model": entry.model,
        "state": entry.state,
        "outcome": entry.outcome,
        "turns": entry.turns,
        "unseen": entry.unseen,
        "attached": entry.attached,
        "held": entry.held,
        "title": entry.title,
        "last_prompt": entry.last_prompt,
        "forked_from": entry.forked_from,
        "updated": entry.updated,
        "is_self": _is_self(entry, my_session),
    }


def _match_entries(entries: list[HostEntry], selector: str) -> list[HostEntry]:
    exact = [
        entry
        for entry in entries
        if entry.id == selector or (entry.session_id and entry.session_id == selector)
    ]
    if exact:
        return exact
    return [
        entry
        for entry in entries
        if entry.id.startswith(selector)
        or (entry.session_id and entry.session_id.startswith(selector))
    ]


def _find_running(selector: str, directory: Path | None = None) -> HostEntry | None:
    entries = [e for e in discover_hosts(directory) if not e.conductor]
    matches = _match_entries(entries, selector)
    if len(matches) > 1:
        ids = ", ".join(f"{e.id} ({e.session_id or 'unsaved'})" for e in matches[:6])
        raise ModelRetry(f"Selector {selector!r} matches multiple running hosts: {ids}.")
    return matches[0] if matches else None


def _find_self_host(my_session: str, directory: Path | None = None) -> HostEntry | None:
    entries = [e for e in discover_hosts(directory) if not e.conductor]
    matches = [e for e in entries if _is_self(e, my_session)]
    return matches[0] if matches else None


def _find_stopped(
    selector: str, directory: Path | None = None, *, session_dir: Path | None = None
) -> HostEntry | None:
    entries = [e for e in list_stopped(directory, session_dir=session_dir) if not e.conductor]
    matches = _match_entries(entries, selector)
    if len(matches) > 1:
        ids = ", ".join(e.session_id or e.id for e in matches[:6])
        raise ModelRetry(f"Selector {selector!r} matches multiple stopped sessions: {ids}.")
    return matches[0] if matches else None


def _older_host_message(entry: HostEntry, action: str) -> str:
    return (
        f"Host {entry.id} is running older pcode that does not support `{action}`; "
        "restart it with `/restart` in its terminal or `pcode --restart-hosts`."
    )


def _stopped_note(session_id: str) -> str:
    if session_id:
        return (
            f"Host stopped; use read_session(session_id={session_id!r}, scope='all') "
            "to read its saved turns."
        )
    return "Host stopped before saving a session."


def _different_workspace(target_workspace: str, own_workspace: Path) -> bool:
    try:
        return Path(target_workspace).resolve() != own_workspace.resolve()
    except OSError:
        return True


# Why an auto-resumed host could not load its workspace's direnv, by host id,
# for the reply's `env_note` (`_env_note`).
_ENV_PROBLEMS: dict[str, str] = {}


def _env_note(entry: HostEntry, own_workspace) -> str:
    """What a resumed host's environment is, when that is worth saying."""
    problem = _ENV_PROBLEMS.pop(entry.id, "")
    if problem:
        return (
            f"Resumed, but {problem} The host inherited this conductor's environment "
            "instead, so variables its .envrc exports may be missing."
        )
    if not _different_workspace(entry.workspace, own_workspace):
        return ""
    return (
        "Resumed in another workspace; the host runs with that workspace's direnv "
        "environment where an .envrc applies."
    )


async def _resume_session_host(
    selector: str,
    *,
    session_dir: Path | None,
    my_session: str,
    directory: Path | None = None,
    timeout: float = 60.0,
    self_hint: str = "",
) -> tuple[HostEntry, bool]:
    """Start a headless host for a stopped or historical session in its original workspace."""
    from pcode.host_protocol import find_host, socket_path
    from pcode.preferences import load_preferences
    from pcode.sessions import SessionError, is_open, read_info, resolve_session

    stopped = _find_stopped(selector, directory, session_dir=session_dir)
    session_selector = stopped.session_id if stopped and stopped.session_id else selector

    try:
        session_path = resolve_session(session_selector, session_dir)
        info = read_info(session_path)
    except (SessionError, OSError, ValueError) as error:
        raise ModelRetry(
            f"No running host or saved session matching {selector!r}: {error}"
        ) from None

    if my_session and info.id == my_session:
        raise ModelRetry(self_hint or "Cannot target the current session.")

    from pcode.conductor_tools import conductor_state_dir

    try:
        cond_dir = conductor_state_dir(create=False).resolve()
        sess_ws = Path(info.workspace).resolve()
        if sess_ws == cond_dir or cond_dir in sess_ws.parents:
            raise ModelRetry("Cannot target the global Conductor session.")
    except OSError:
        pass

    async with _resume_lock(info.id):
        # Re-check running hosts under the per-session lock so concurrent calls
        # for the same session share one spawned host instead of racing.
        if running := _find_running(info.id, directory):
            if _is_self(running, my_session):
                raise ModelRetry(self_hint or "Cannot target the current session.")
            return running, False

        if is_open(session_path):
            raise ToolFailed(
                f"Session {info.id} is currently open in an interactive terminal without a host; "
                "cannot resume it from here."
            )

        workspace = Path(info.workspace)
        if not workspace_present(workspace):
            from pcode.worktree import WorktreeBusy
            from pcode.worktree_recovery import restore

            # A session worktree deleted from elsewhere comes back at its path.
            try:
                await asyncio.to_thread(restore, workspace, (info.id, info.forked_from or ""))
            except WorktreeBusy as error:
                raise ToolFailed(str(error)) from error
        if not workspace_present(workspace):
            raise ToolFailed(
                f"Session {info.id}'s workspace ({workspace}) no longer exists; "
                f"use read_session(session_id={info.id!r}, scope='all') to inspect its "
                "saved history."
            )

        model = info.model or load_preferences(workspace=workspace).get("model")
        if not model:
            raise ToolFailed(
                f"Session {info.id} has no model recorded and no default model is set."
            )

        # The session's project's own direnv, not this conductor's.
        env, env_problem = await asyncio.to_thread(remote.workspace_env, workspace)
        identity, process, log = remote.spawn_host(
            env=env,
            model=model,
            workspace=workspace,
            resume=info.id,
            session_dir=session_dir,
            directory=directory,
            no_worktree=True,
        )
        _reap(process)
        if env_problem:
            _ENV_PROBLEMS[identity] = env_problem
        sock = socket_path(identity, directory)
        deadline = time.monotonic() + timeout
        while not sock.exists():
            if process.poll() is not None:
                raise ToolFailed(
                    f"Failed to resume session {info.id}. {remote.exit_message(process, log)}"
                )
            if time.monotonic() > deadline:
                try:
                    process.terminate()
                except OSError:
                    pass
                raise ToolFailed(
                    f"Session {info.id} host ({identity}) did not finish starting within "
                    f"{timeout:g}s and was terminated; see {log}."
                )
            await asyncio.sleep(0.05)

        try:
            entry = find_host(identity, directory)
        except LookupError as error:
            raise ToolFailed(f"Resumed host {identity} disappeared: {error}") from None
        if entry.session_id and entry.session_id != info.id:
            try:
                await remote.stop_entry(entry, keep_worktree=True)
            except HostError, RemoteError, OSError:
                pass
            raise ToolFailed(
                f"Resumed host {identity} opened forked session {entry.session_id} "
                f"instead of {info.id} and was stopped."
            )
        return entry, True


def _interactive_aside_guard(ctx: RunContext):
    from pcode.aside_guard import AsideGuard

    capabilities = getattr(ctx, "capabilities", None) or {}
    for cap in capabilities.values():
        if isinstance(cap, AsideGuard) and not cap.headless and cap.allow_conductor:
            return cap
    return None


def _in_interactive_aside(ctx: RunContext) -> bool:
    return _interactive_aside_guard(ctx) is not None


async def _ensure_host(
    target: str,
    *,
    session_dir: Path | None,
    my_session: str,
    directory: Path | None = None,
    self_hint: str = "",
    allow_self: bool = False,
    no_self_host_hint: str = "",
) -> tuple[HostEntry, bool]:
    """Return `(entry, resumed)` for a running host ID or saved session ID."""
    selector = target.strip()
    if not selector:
        raise ModelRetry("Provide a host_id or session_id.")
    if selector.lower() == "self":
        if not allow_self:
            raise ModelRetry(self_hint or "Cannot target the current session.")
        entry = _find_self_host(my_session, directory)
        if entry is None:
            raise ModelRetry(
                no_self_host_hint
                or "This session has no running host (unhosted or Conductor). "
                "Use read_session(session_id='self', scope='session') to read saved turns."
            )
        return entry, False
    if entry := _find_running(selector, directory):
        if _is_self(entry, my_session):
            if allow_self:
                return entry, False
            raise ModelRetry(self_hint or "Cannot target the current session.")
        return entry, False
    return await _resume_session_host(
        selector,
        session_dir=session_dir,
        my_session=my_session,
        directory=directory,
        self_hint=no_self_host_hint if allow_self and no_self_host_hint else self_hint,
    )


def _host_is_busy(snapshot: dict) -> bool:
    activity = snapshot.get("activity") or {}
    return bool(
        snapshot.get("startup_pending")
        or activity.get("busy")
        or (activity.get("queued") or 0) > 0
        or snapshot.get("state") in ("starting", "working")
    )


class _ConductorCapability(Capability):
    """Hides parent-only conductor tools when shared with a delegated worker."""

    async def prepare_tools(
        self, ctx: RunContext, tool_defs: list[ToolDefinition]
    ) -> list[ToolDefinition]:
        if _in_worker(ctx):
            return [td for td in tool_defs if td.name not in PARENT_ONLY_TOOLS]
        return tool_defs


def setup(pcode) -> None:
    if remote_profile.active() is not None:
        return

    session_dir = pcode.session_dir
    own_workspace = pcode.workspace

    async def list_hosts(
        ctx: RunContext,
        workspace: str = "",
        state: StateFilter = "all",
        include_stopped: bool = True,
    ) -> dict:
        """List open and recently stopped `/attach` session hosts.

        Args:
            workspace: Optional case-insensitive substring filter on workspace path.
            state: Filter by host state: all, working, idle, or stopped.
            include_stopped: Include stopped sessions that still appear in `/attach`.
        """
        my_session = _self_session(ctx)
        directory = host_dir()
        entries = list(discover_hosts(directory))
        if include_stopped and state in ("all", "stopped"):
            entries.extend(list_stopped(directory, session_dir=session_dir))
        needle = workspace.strip().lower()
        items = []
        for entry in entries:
            if entry.conductor:
                continue
            if state != "all" and entry.state != state:
                continue
            if needle and needle not in entry.workspace.lower():
                continue
            items.append(_entry_summary(entry, my_session))
        return {"count": len(items), "hosts": items}

    async def inspect_host(ctx: RunContext, host_id: str) -> dict:
        """Read a live host's in-memory state (plan, running jobs, asides, activity).

        Args:
            host_id: Running host ID, session ID prefix, or `'self'` for the current session.
        """
        selector = host_id.strip()
        if not selector:
            raise ModelRetry("Provide a host_id or session_id prefix.")
        my_session = _self_session(ctx)
        directory = host_dir()
        if selector.lower() == "self":
            entry = _find_self_host(my_session, directory)
            if entry is None:
                raise ModelRetry(
                    "This session has no running host (unhosted or Conductor). "
                    "Use read_session(session_id='self', scope='session') to read saved turns."
                )
        else:
            entry = _find_running(selector, directory)
        if entry is None:
            stopped = _find_stopped(selector, directory, session_dir=session_dir)
            if stopped is not None:
                sid = stopped.session_id or stopped.id
                return {
                    "host_id": stopped.id,
                    "session_id": sid,
                    "state": "stopped",
                    "workspace": stopped.workspace,
                    "title": stopped.title,
                    "outcome": stopped.outcome,
                    "turns": stopped.turns,
                    "note": (
                        "This session's host is stopped. Use read_session to inspect its saved "
                        "history, or ask_host / send_to_host to resume it."
                    ),
                }
            raise ModelRetry(
                f"No running host matching {selector!r}. Use list_hosts to see open hosts, "
                "or search_sessions / read_session for historical sessions."
            )
        try:
            snapshot = await remote.request_host(entry, "peek", timeout=10.0)
        except RemoteError as error:
            if error.type_name == "PermissionError":
                raise ToolFailed(_older_host_message(entry, "peek")) from None
            raise ToolFailed(f"Host {entry.id} error: {error}") from None
        except (HostError, OSError) as error:
            raise ToolFailed(f"Could not inspect host {entry.id}: {error}") from None
        snapshot["is_self"] = _is_self(entry, my_session)
        return snapshot

    async def ask_host(
        ctx: RunContext,
        target: str,
        question: str,
        model: str = "",
    ) -> dict:
        """Ask a session a side question (`/btw`) against its full context.

        Does not append to the target's main conversation or wait behind an active turn.
        Note that the target's side question still has access to its workspace tools, so
        ask for inspection/reporting only if you do not want workspace edits.
        Accepts a running host ID or a saved session ID (auto-resuming in its workspace;
        auto-resumed hosts load that workspace's direnv, else inherit this conductor's
        environment).

        Args:
            target: Running host ID, saved session ID (or unique prefix), or `'self'` from an
                interactive side thread to query the latest main-thread context.
            question: The question to ask the session.
            model: Optional model override (e.g. `anthropic:claude-sonnet-4-6+low`); a
                bare name resolves against the target session's provider first.
        """
        if _in_worker(ctx):
            raise ToolFailed("ask_host is only available to the parent session, not workers.")
        cleaned = question.strip()
        if not cleaned:
            raise ModelRetry("Provide a non-empty question.")
        my_session = _self_session(ctx)
        guard = _interactive_aside_guard(ctx)
        entry, resumed = await _ensure_host(
            target,
            session_dir=session_dir,
            my_session=my_session,
            allow_self=guard is not None,
            no_self_host_hint=(
                "This session has no running host (unhosted or Conductor), so ask_host "
                "cannot query self; use read_session(session_id='self', scope='session') instead."
            ),
        )
        is_self = _is_self(entry, my_session)
        round_trip: tuple[int, int] | None = None
        if is_self:
            assert guard is not None
            round_trip = guard.consume_self_round_trip()
        try:
            reply = await remote.request_host(
                entry,
                "ask_aside",
                cleaned,
                model.strip(),
                timeout=ASIDE_TIMEOUT_SECONDS + 15.0,
            )
        except RemoteError as error:
            if error.type_name == "PermissionError":
                raise ToolFailed(_older_host_message(entry, "ask_aside")) from None
            if error.type_name == "ValueError":
                if round_trip is not None and guard is not None:
                    guard.self_round_trips = max(0, guard.self_round_trips - 1)
                raise ModelRetry(f"Host {entry.id} rejected request: {error}") from None
            raise ToolFailed(f"Host {entry.id} failed to answer: {error}") from None
        except (HostError, OSError) as error:
            raise ToolFailed(f"Could not reach host {entry.id}: {error}") from None
        # Unlike send, ask_aside has no separate queue acknowledgement.
        publish_traffic(my_session, entry.session_id, "ask_host")
        reply["resumed"] = resumed
        if round_trip is not None:
            reply["is_self"] = True
            reply["self_round_trip"], reply["max_self_round_trips"] = round_trip
        if resumed and (note := _env_note(entry, own_workspace)):
            reply["env_note"] = note
        return reply

    async def send_to_host(
        ctx: RunContext,
        target: str,
        prompt: str,
        wait: bool = False,
        timeout: float = 120.0,
    ) -> dict:
        """Send a prompt to another session host's main conversation.

        If the host is mid-turn, the prompt steers that turn: it joins at the turn's
        next model request, after any tools in flight. Otherwise it starts a turn.
        Accepts a running host ID or a saved session ID (auto-resuming in its workspace;
        auto-resumed hosts load that workspace's direnv, else inherit this conductor's
        environment).
        Use `wait=False` (default) to kick off work in parallel, then `wait_for_hosts`.

        Args:
            target: Running host ID, saved session ID (or unique prefix), or `'self'` from an
                interactive side thread (`wait=False` delivers after your reply; `wait=True`
                sends immediately and returns the main session's reply).
            prompt: The prompt to send to the target session.
            wait: Wait for the turn it lands in to finish and return its reply
                (default False).
            timeout: Seconds to wait when `wait=True`, 1-1800.
        """
        if _in_worker(ctx):
            raise ToolFailed("send_to_host is only available to the parent session, not workers.")
        steered_since = steering_mark(ctx)
        cleaned = prompt.strip()
        if not cleaned:
            raise ModelRetry("Provide a non-empty prompt.")
        if not 1 <= timeout <= 1800:
            raise ModelRetry("Provide timeout between 1 and 1800 seconds.")
        my_session = _self_session(ctx)
        guard = _interactive_aside_guard(ctx)
        self_hint = (
            "Cannot target the current session directly with wait=False; inside a side thread, "
            "call send_to_host(target='self', prompt=..., wait=False) to deliver a message after "
            "your reply, or wait=True to send immediately and receive the main session's reply."
            if guard is not None
            else ""
        )
        no_self_host_hint = (
            "This session has no running host (unhosted or Conductor), so wait=True cannot "
            "round-trip with the main session. Call send_to_host(target='self', prompt=..., "
            "wait=False) to deliver a message after your reply instead."
        )
        entry, resumed = await _ensure_host(
            target,
            session_dir=session_dir,
            my_session=my_session,
            self_hint=self_hint,
            allow_self=guard is not None and wait,
            no_self_host_hint=no_self_host_hint,
        )
        is_self = _is_self(entry, my_session)
        round_trip: tuple[int, int] | None = None
        if is_self:
            assert guard is not None
            round_trip = guard.consume_self_round_trip()
            prompt_source = linked_source("side", guard.thread)
        else:
            prompt_source = linked_source("conductor", my_session)
        env_note = _env_note(entry, own_workspace) if resumed else ""

        target_id = entry.session_id

        async def announce_send(*, wait_seconds: float = 0.5) -> None:
            nonlocal target_id
            target_id = await wait_for_session_id(entry, wait_seconds=wait_seconds)
            if target_id:
                publish_traffic(my_session, target_id, "send_to_host")

        if not wait:
            try:
                status = await send_nowait(
                    entry, cleaned, mode="steering", source=prompt_source, timeout=15.0
                )
            except RemoteError as error:
                if error.type_name == "PermissionError":
                    raise ToolFailed(_older_host_message(entry, "send")) from None
                raise ToolFailed(f"Host {entry.id} rejected prompt: {error}") from None
            except (HostError, OSError) as error:
                raise ToolFailed(f"Could not send to host {entry.id}: {error}") from None
            await announce_send()
            result = {
                "status": status,
                "host_id": entry.id,
                "session_id": target_id,
                "workspace": entry.workspace,
                "attached": entry.attached,
                "resumed": resumed,
                "turns_before": entry.turns,
            }
            if env_note:
                result["env_note"] = env_note
            return result

        from pcode.gateway import send as gateway_send

        announcement: asyncio.Task[None] | None = None

        def mark_queued() -> None:
            nonlocal announcement
            # Publish while the turn runs, even if it outlasts our wait.
            announcement = asyncio.create_task(announce_send())

        try:
            try:
                async with asyncio.timeout(timeout):
                    turn = await wait_unless_steered(
                        ctx,
                        gateway_send(
                            entry,
                            cleaned,
                            on_queued=mark_queued,
                            mode="steering",
                            source=prompt_source,
                        ),
                        since=steered_since,
                        # The prompt is always delivered; only its reply can wait.
                        may_end=lambda: announcement is not None,
                    )
            finally:
                if announcement is not None:
                    await announcement
                    # A slow first turn may have registered after the initial poll.
                    if not target_id:
                        await announce_send(wait_seconds=0)
        except (TimeoutError, WaitEnded) as ended:
            queued = announcement is not None
            status = "still_running" if queued else "timed_out_before_queue"
            note = (
                f"{ended} The host's turn was not stopped; "
                "use wait_for_hosts to check on it and read_session for its reply."
                if isinstance(ended, WaitEnded)
                else f"Turn is still running after {timeout:g}s; "
                "use wait_for_hosts or inspect_host to check on it."
                if queued
                else f"Timed out after {timeout:g}s before the prompt was queued on host "
                f"{entry.id}; use inspect_host to check its state before retrying."
            )
            result = {
                "status": status,
                "host_id": entry.id,
                "session_id": target_id,
                "workspace": entry.workspace,
                "attached": entry.attached,
                "resumed": resumed,
                "note": note,
            }
            if round_trip is not None:
                result["is_self"] = True
                result["self_round_trip"], result["max_self_round_trips"] = round_trip
            if env_note:
                result["env_note"] = env_note
            return result
        except (HostError, RemoteError, OSError) as error:
            raise ToolFailed(f"Failed while running turn on host {entry.id}: {error}") from None
        result = {
            "status": turn.outcome,
            "host_id": entry.id,
            "session_id": target_id,
            "workspace": entry.workspace,
            "attached": entry.attached,
            "resumed": resumed,
            "reply": turn.reply,
            "notes": turn.notes,
        }
        if round_trip is not None:
            result["is_self"] = True
            result["self_round_trip"], result["max_self_round_trips"] = round_trip
        if env_note:
            result["env_note"] = env_note
        return result

    async def wait_for_hosts(
        ctx: RunContext,
        host_ids: list[str],
        mode: WaitMode = "all",
        timeout: float = 120.0,
    ) -> dict:
        """Wait for one or more running hosts to finish their active and queued turns.

        Args:
            host_ids: Running host IDs, session ID prefixes, or `'self'` (from an interactive
                side thread) to wait on.
            mode: `all` waits for every host; `any` returns as soon as one finishes.
            timeout: Maximum seconds to wait, 1-1800.
        """
        if _in_worker(ctx):
            raise ToolFailed("wait_for_hosts is only available to the parent session, not workers.")
        steered_since = steering_mark(ctx)
        if not host_ids:
            raise ModelRetry("Provide at least one host_id.")
        if not 1 <= timeout <= 1800:
            raise ModelRetry("Provide timeout between 1 and 1800 seconds.")
        my_session = _self_session(ctx)
        guard = _interactive_aside_guard(ctx)
        directory = host_dir()

        targets: list[HostEntry] = []
        completed: list[dict] = []
        seen_ids: set[str] = set()
        for raw in host_ids:
            selector = raw.strip()
            if not selector:
                continue
            if selector.lower() == "self":
                if guard is None:
                    raise ModelRetry("Cannot wait on the current session.")
                entry = _find_self_host(my_session, directory)
                if entry is None:
                    raise ModelRetry(
                        "This session has no running host (unhosted or Conductor) to wait on."
                    )
            else:
                entry = _find_running(selector, directory)
                if entry is None:
                    stopped = _find_stopped(selector, directory, session_dir=session_dir)
                    if stopped is not None:
                        sid = stopped.session_id or stopped.id
                        completed.append(
                            {
                                "host_id": stopped.id,
                                "session_id": sid,
                                "state": "stopped",
                                "outcome": stopped.outcome,
                                "turns": stopped.turns,
                                "note": _stopped_note(sid),
                            }
                        )
                        continue
                    raise ModelRetry(
                        f"No running or recently stopped host matching {selector!r}; "
                        "check list_hosts for valid IDs."
                    )
                if _is_self(entry, my_session) and guard is None:
                    raise ModelRetry("Cannot wait on the current session.")
            if entry.id not in seen_ids:
                seen_ids.add(entry.id)
                targets.append(entry)

        pending = {entry.id: entry for entry in targets}
        deadline = time.monotonic() + timeout
        ended_early = ""

        while pending:
            if mode == "any" and completed:
                break
            for identity, entry in list(pending.items()):
                current = await asyncio.to_thread(_find_running, identity, directory)
                if current is None:
                    completed.append(
                        {
                            "host_id": identity,
                            "session_id": entry.session_id,
                            "state": "stopped",
                            "note": _stopped_note(entry.session_id),
                        }
                    )
                    pending.pop(identity, None)
                    continue
                try:
                    snap = await remote.request_host(current, "peek", timeout=5.0)
                except HostError, RemoteError, OSError:
                    # Fall back to the on-disk HostEntry if peek fails or host is older.
                    if current.state == "idle":
                        completed.append(
                            {
                                "host_id": current.id,
                                "session_id": current.session_id,
                                "state": current.state,
                                "outcome": current.outcome,
                                "turns": current.turns,
                                "last_prompt": current.last_prompt,
                            }
                        )
                        pending.pop(identity, None)
                    continue
                if snap.get("startup_error"):
                    completed.append(
                        {
                            "host_id": snap["id"],
                            "session_id": snap["session_id"],
                            "state": "error",
                            "outcome": "failed",
                            "startup_error": snap["startup_error"],
                            "turns": snap["turns"],
                            "last_prompt": snap["last_prompt"],
                            "busy_with": snap["busy_with"],
                        }
                    )
                    pending.pop(identity, None)
                    continue
                if not _host_is_busy(snap):
                    completed.append(
                        {
                            "host_id": snap["id"],
                            "session_id": snap["session_id"],
                            "state": snap["state"],
                            "outcome": snap["outcome"],
                            "turns": snap["turns"],
                            "last_prompt": snap["last_prompt"],
                            "busy_with": snap["busy_with"],
                        }
                    )
                    pending.pop(identity, None)

            if not pending or (mode == "any" and completed):
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                await wait_unless_steered(
                    ctx, asyncio.sleep(min(0.5, remaining)), since=steered_since
                )
            except WaitEnded as ended:
                ended_early = f"{ended} The hosts were not stopped."
                break

        still_running = [
            {
                "host_id": entry.id,
                "session_id": entry.session_id,
                "state": entry.state,
                "last_prompt": entry.last_prompt,
            }
            for entry in pending.values()
        ]
        result = {
            "completed": completed,
            "still_running": still_running,
            "timed_out": bool(pending) and not ended_early and not (mode == "any" and completed),
        }
        if ended_early:
            result["note"] = ended_early
        return result

    async def stop_host(
        ctx: RunContext,
        host_id: str,
        force: bool = False,
    ) -> dict:
        """Stop another running session host.

        When `force=False` (default), refuses atomically on the host if it is busy
        or has an attached human terminal. Never deletes the session's worktree.

        Args:
            host_id: Running host ID or session ID prefix.
            force: Stop even if busy or a terminal is attached (default False).
        """
        if _in_worker(ctx):
            raise ToolFailed("stop_host is only available to the parent session, not workers.")
        selector = host_id.strip()
        if not selector:
            raise ModelRetry("Provide a host_id or session_id prefix.")
        if selector.lower() == "self":
            raise ModelRetry("Cannot stop the current session.")
        my_session = _self_session(ctx)
        directory = host_dir()
        entry = _find_running(selector, directory)
        if entry is None:
            stopped = _find_stopped(selector, directory, session_dir=session_dir)
            if stopped is not None:
                return {
                    "status": "already_stopped",
                    "host_id": stopped.id,
                    "session_id": stopped.session_id,
                }
            raise ModelRetry(
                f"No running or recently stopped host matching {selector!r}; "
                "check list_hosts for valid IDs."
            )
        if _is_self(entry, my_session):
            raise ModelRetry("Cannot stop the current session.")

        if not force:
            try:
                reason = await remote.stop_if_idle(entry, require_detached=True, keep_worktree=True)
            except (HostError, RemoteError, OSError) as error:
                raise ToolFailed(f"Could not stop host {entry.id}: {error}") from None
            if reason:
                if "terminal(s) attached" in reason:
                    return {
                        "status": "refused",
                        "host_id": entry.id,
                        "session_id": entry.session_id,
                        "reason": (f"{reason}; ask the user or pass force=True to stop anyway."),
                    }
                return {
                    "status": "busy",
                    "host_id": entry.id,
                    "session_id": entry.session_id,
                    "reason": reason,
                }
            return {"status": "stopped", "host_id": entry.id, "session_id": entry.session_id}

        try:
            stopped = await remote.stop_entry(entry, keep_worktree=True)
        except (HostError, RemoteError, OSError) as error:
            raise ToolFailed(f"Could not stop host {entry.id}: {error}") from None
        return {
            "status": "stopped" if stopped else "stopping",
            "host_id": entry.id,
            "session_id": entry.session_id,
        }

    if pcode.is_worker:
        tools = [Tool(list_hosts, takes_ctx=True), Tool(inspect_host, takes_ctx=True)]
        pcode.add_capability(
            Capability(
                id=pcode.id,
                tools=tools,
                instructions=WORKER_INSTRUCTIONS,
                description=WORKER_DESCRIPTION,
                defer_loading=not pcode.is_conductor,
            )
        )
        return

    from pcode.conductor_tools import build_start_session_tool, conductor_state_dir

    cond_dir = conductor_state_dir(create=False).resolve()
    resolved_own = own_workspace.resolve()
    in_conductor = pcode.is_conductor or (
        resolved_own == cond_dir or cond_dir in resolved_own.parents
    )
    default_workspace = None if in_conductor else resolved_own
    start_session_tool = build_start_session_tool(
        workspace_action=getattr(getattr(pcode, "ui", None), "_workspace_action", None),
        session_dir=session_dir,
        default_workspace=default_workspace,
    )

    tools = [
        Tool(list_hosts, takes_ctx=True),
        Tool(inspect_host, takes_ctx=True),
        Tool(ask_host, takes_ctx=True),
        Tool(send_to_host, takes_ctx=True),
        Tool(wait_for_hosts, takes_ctx=True),
        Tool(stop_host, takes_ctx=True),
        start_session_tool,
    ]

    guidance = PARENT_INSTRUCTIONS
    if default_workspace is not None:
        from pcode.coordination_tools import REQUEST_GUIDANCE, requester_tools

        tools.extend(requester_tools(default_workspace))
        guidance += REQUEST_GUIDANCE

    def _instructions(ctx: RunContext) -> str:
        return WORKER_INSTRUCTIONS if _in_worker(ctx) else guidance

    pcode.add_capability(
        _ConductorCapability(
            id=pcode.id,
            tools=tools,
            instructions=_instructions,
            description=PARENT_DESCRIPTION,
            defer_loading=not in_conductor,
        )
    )
