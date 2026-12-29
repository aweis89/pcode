"""A headless process that owns one conversation, for terminals to attach to.

The host runs a `SessionController` exactly as a terminal would in-process,
but renders nothing: its view, `HostView`, sends every call to the attached
terminals over `pcode.rpc`, and keeps the calls since the running turn began
so a terminal attaching mid-turn can catch up. Terminals come and go; the host
stops when told to, when the session ends itself, or after an idle timeout.

Started by `pcode.remote.spawn_host`, which runs `python -P -m pcode.host` from the
terminal that asked for it, so the host inherits that terminal's environment
(direnv credentials, `PATH`) the way a local session would.

The connection starts with one plain line each way (`hello`, then `ready` or
`error`), so a host and terminal on different protocol versions refuse each
other with a message instead of hanging. Then both ends are `rpc.Peer`s: the
terminal calls `attach` for its `welcome`, sends intents (`INTENTS`) and
queries, and receives view calls.
"""

# ruff: noqa: E402 - the imports below must follow the lazy-import filter.
from pcode import lazy_sdks

# Before anything below can import a provider SDK (see `pcode.lazy_sdks`).
lazy_sdks.install()

import argparse
import asyncio
import contextlib
import itertools
import json
import os
import re
import secrets
import signal
import sys
import time
from dataclasses import replace
from datetime import datetime
from pathlib import Path

from pcode import remote_profile, stale_retry
from pcode.activity import NOTICE_SECONDS
from pcode.activity import ActivityState as Activity
from pcode.context_limit import ContextLimitCalls
from pcode.controller import INTENTS, SESSION_FIELDS, SessionController
from pcode.error_report import error_message
from pcode.event_loop import new_event_loop
from pcode.host_mirror import FLUSH_SECONDS as MIRROR_FLUSH_SECONDS
from pcode.host_mirror import MAX_DELTAS as MIRROR_MAX_DELTAS
from pcode.host_mirror import MirrorSource, mirror_first
from pcode.host_protocol import (
    LINE_LIMIT,
    NOTHING_TO_RESUME,
    PROTOCOL,
    HostEntry,
    client_kwargs,
    code_fingerprint,
    confirm_args,
    dumps,
    forget_stopped,
    host_dir,
    new_host_id,
    read_message,
    remember_stopped,
    remove_entry,
    socket_path,
    write_entry,
)
from pcode.jobs import registry as job_registry
from pcode.message_queue import COMMAND_MODE
from pcode.queue_holds import HoldKind
from pcode.quiet_watch import QuietWatch, quiet_after
from pcode.rpc import Peer, broadcast
from pcode.runtime import (
    ChildPlan,
    ChildText,
    CommandOutput,
    EditPreview,
    PlanUpdated,
    PreviewRuntime,
    RunStatus,
    TextDelta,
    ThinkingDelta,
)
from pcode.session_naming import prompt_title
from pcode.stream_coalesce import WatchState
from pcode.stream_coalesce import current as current_watch

# Consecutive events of these kinds merge in the catch-up buffer: deltas join,
# and a newer snapshot of the same call replaces the older one.
DELTA_EVENTS = (TextDelta, ThinkingDelta)

# How long a host with nothing to do waits for a terminal before stopping, when
# `session_host_idle_minutes` is 0: long enough to /attach away and back.
IDLE_GRACE_SECONDS = 15.0
# A crashed controller loop restarts after this, doubling up to the max while
# it keeps dying straight away (`SessionHost._run_loop`).
LOOP_RESTART_SECONDS = 1.0
LOOP_RESTART_MAX_SECONDS = 60.0
# How often drawers watching the side questions hear of changes (`pcode.drawer`).
OBSERVER_INTERVAL = 0.08
SNAPSHOT_EVENTS = (CommandOutput, EditPreview, ChildPlan)

# Read-only transcript observer handshake version and the data-only view calls
# forwarded to it (terminal-only calls like `redraw`, `flash`, pickers are excluded).
TRANSCRIPT_OBSERVER_VERSION = 1
TRANSCRIPT_OBSERVER_CALLS = frozenset(
    {
        "turn_started",
        "turn_event",
        "cancelled",
        "after_turn",
        "user",
        "shell_result",
        "drop_output",
        "note",
        "retained_note",
        "warning",
        "error",
        "conversation_reset",
        "replay_conversation",
        "show_branch",
        "session_changed",
        "state",
        "plan_changed",
    }
)

# View calls never kept for a terminal attaching later: its welcome carries the
# current value instead (`plan`), so replaying old ones would only repeat it.
# A banner is over by then.
UNBUFFERED = frozenset({"plan_changed", "flash"})

# View calls that change what the conversation is, so a terminal attaching
# later reads it from the journal instead of from the buffer.
RESETS = {"conversation_reset", "replay_conversation", "show_branch"}
# Of those, the ones that redraw the conversation from the journal. A transcript
# observer has no journal reader of its own, so it gets the records instead, as
# a `history` call (`SessionHost.emit`).
REPLAYS = {"replay_conversation", "show_branch"}

# Journal records a transcript observer never draws: streaming deltas (the
# settled Message and Thinking follow them), status ticks, plan snapshots,
# response boundaries, and model traffic. A long session's journal is mostly
# these, and its whole history goes to an observer in one message.
OBSERVER_SKIPPED_KINDS = frozenset(
    {
        "TextDelta",
        "ThinkingDelta",
        "RunStatus",
        "ResponseEnd",
        "PlanUpdated",
        "PlanPreview",
        "ChildText",
        "ChildPlan",
        "CacheBust",
        "compaction_checkpoint",
        "request",
        "response",
    }
)
# Fields an observer never reads; a tool's arguments can be most of a journal.
# File-edit tools keep full `arguments` so observers can synthesize diffs when a
# backend records ToolStarted/ToolSummary without emitting EditCompleted,
# `delegate_task` keeps full `arguments` for model/isolation/prompt, and
# allowlisted non-shell Activity tools (MCP, web, workflow, user extensions)
# keep a bounded `arguments` slice so the Inspector shows inputs without
# bloating replay frames.
OBSERVER_DROPPED_FIELDS = {"ToolStarted": ("arguments",)}
OBSERVER_EDIT_ARGUMENT_TOOLS = frozenset({"edit_file", "write_file", "edit", "write"})
OBSERVER_KEPT_ARGUMENT_TOOLS = OBSERVER_EDIT_ARGUMENT_TOOLS | {
    "delegate_task",
    "delegate",
    "invoke_subagent",
    # Transcript worker prompts need valid JSON, even beyond the Activity cap.
    "ask_parent",
    "manage_worker",
}
OBSERVER_ACTIVITY_ARGUMENT_KINDS = frozenset({"mcp", "other"})
OBSERVER_ACTIVITY_ARGUMENT_LIMIT = 8 * 1024
_OBSERVER_ARGUMENT_TRUNCATION_NOTE = "\n… [arguments truncated at 8 KiB]"


def _observer_argument_mode(obj: dict) -> str:
    """Return `"full"`, `"capped"`, or `"drop"` for a `ToolStarted` record's `arguments`."""
    name = obj.get("name")
    if not isinstance(name, str) or not name.strip():
        return "drop"
    if name.strip().lower() in OBSERVER_KEPT_ARGUMENT_TOOLS:
        return "full"
    tool_kind = obj.get("tool_kind")
    if isinstance(tool_kind, str) and tool_kind:
        return "capped" if tool_kind in OBSERVER_ACTIVITY_ARGUMENT_KINDS else "drop"
    # Legacy journal without `tool_kind`: derive from the single Python allowlist.
    from pcode.tool_display import classify_activity_tool, unwrap_antigravity_bridge_name

    command = obj.get("command") if isinstance(obj.get("command"), str) else ""
    parsed_args = None
    inner, _ = unwrap_antigravity_bridge_name(name)
    if inner.lower() in {"read_resource", "list_resources"}:
        raw_args = obj.get("arguments")
        if isinstance(raw_args, dict):
            parsed_args = raw_args
        elif isinstance(raw_args, str) and raw_args.strip():
            try:
                candidate = json.loads(raw_args)
                if isinstance(candidate, dict):
                    parsed_args = candidate
            except ValueError:
                pass
    inferred_kind, _, _ = classify_activity_tool(name, parsed_args, command=command)
    return "capped" if inferred_kind in OBSERVER_ACTIVITY_ARGUMENT_KINDS else "drop"


def _hello_notifications(hello: dict) -> frozenset[str] | None:
    """The view calls a `hello` asks to be sent, or None (no list) for all of them."""
    wanted = hello.get("notifications")
    if not isinstance(wanted, list):
        return None
    return frozenset(name for name in wanted if isinstance(name, str))


# Where a journal line names its kind: right after its version and time.
_JOURNAL_KIND = re.compile(rb'"kind": "([^"]+)"')


def _known_history_matches(known: object, stamp: dict | None) -> bool:
    """Whether a client's `known_history` strictly matches the host's settled journal stamp."""
    if stamp is None or not isinstance(known, dict):
        return False
    session_id = known.get("session_id")
    active_node = known.get("active_node")
    if not isinstance(session_id, str) or not session_id or session_id != stamp["session_id"]:
        return False
    if not isinstance(active_node, str) or active_node != stamp["active_node"]:
        return False
    for key in ("inode", "size", "mtime_sec", "mtime_nsec"):
        value = known.get(key)
        if type(value) is not int or value != stamp[key]:
            return False
    return True


def _stamp_matches_stat(stamp: dict, st: os.stat_result, bytes_read: int) -> bool:
    """Whether `fstat` and byte count after reading still match a pre-read stamp."""
    mtime_sec, mtime_nsec = divmod(st.st_mtime_ns, 1_000_000_000)
    return (
        st.st_ino == stamp["inode"]
        and st.st_size == stamp["size"]
        and mtime_sec == stamp["mtime_sec"]
        and mtime_nsec == stamp["mtime_nsec"]
        and bytes_read == stamp["size"]
    )


def _read_observer_history(
    journal, limit: int | None = None
) -> tuple[list[dict], os.stat_result, int]:
    """Read the selected branch of `journal` up to byte `limit`, raising `OSError` on I/O failure.

    Returns `(records, fstat_result, bytes_read)` so callers can verify the file did not
    change between a prior `stat()` and the read.
    """
    from pcode.sessions import side_record

    tree = journal.tree
    selected = set(tree.path(tree.active)) if tree.nodes else None
    recording = None
    records: list[dict] = []
    with (journal.directory / "transcript.jsonl").open("rb") as fh:
        # Bound each read, not just the returned records: a live turn may be
        # appending past the settled byte offset while an observer attaches.
        def lines():
            remaining = limit
            while remaining is None or remaining > 0:
                line = fh.readline(-1 if remaining is None else remaining)
                if not line:
                    break
                if remaining is not None:
                    remaining -= len(line)
                # Preserve bytes.splitlines()'s support for bare CR as well as LF.
                if b"\r" in line:
                    yield from line.splitlines()
                else:
                    yield line

        for line in lines():
            if not line:
                continue
            # Skip the bulk without parsing it; anything unexpected is parsed and checked.
            sniffed = _JOURNAL_KIND.search(line, 0, 200)
            if (
                sniffed is not None
                and sniffed[1].decode(errors="replace") in OBSERVER_SKIPPED_KINDS
            ):
                continue
            try:
                obj = json.loads(line.removesuffix(b"\n"))
            except ValueError:
                continue
            if not isinstance(obj, dict) or obj.get("kind") in OBSERVER_SKIPPED_KINDS:
                continue
            if obj.get("kind") == "turn_started" and not side_record(obj):
                recording = obj.get("run_id")
            if selected is not None and (obj.get("run_id") or recording) not in selected:
                continue
            kind = obj.get("kind")
            arg_mode = _observer_argument_mode(obj) if kind == "ToolStarted" else "drop"
            for name in OBSERVER_DROPPED_FIELDS.get(kind, ()):
                if name == "arguments" and arg_mode == "full":
                    continue
                if name == "arguments" and arg_mode == "capped":
                    value = obj.get("arguments")
                    if isinstance(value, str) and len(value) > OBSERVER_ACTIVITY_ARGUMENT_LIMIT:
                        obj["arguments"] = (
                            value[:OBSERVER_ACTIVITY_ARGUMENT_LIMIT]
                            + _OBSERVER_ARGUMENT_TRUNCATION_NOTE
                        )
                    continue
                obj.pop(name, None)
            records.append(obj)
        st = os.fstat(fh.fileno())
        return records, st, fh.tell()


def observer_history(journal, limit: int | None = None) -> list[dict]:
    """The selected branch of `journal` up to byte `limit`, as a transcript observer draws it.

    Filters branches as `SessionJournal.active_records` does, so `/tree` changes it.
    """
    try:
        records, _, _ = _read_observer_history(journal, limit)
    except OSError:
        return []
    return records


# What a terminal may call besides the controller's intents.
HOST_CALLS = frozenset(
    {
        "attach",
        "peek",
        "ask_aside",
        "query",
        "send",
        "work_check",
        "run",
        "stop",
        "stop_if_idle",
        "release",
        "restart",
        "asides_read",
        "continue_interrupted",
        "manage_worker",
        "navigate_tree",
        "edit_prompt",
        "take_back",
        "mirror_reset",
        "viewing",
    }
)

_MISSING = object()


class MirroredActivity(Activity):
    """The host's live-panel state; each change to a session field goes to the terminals."""

    def __init__(self, send) -> None:
        object.__setattr__(self, "_send", None)
        object.__setattr__(self, "_sent", {})
        super().__init__()
        object.__setattr__(self, "_send", send)

    def __setattr__(self, name: str, value) -> None:
        object.__setattr__(self, name, value)
        if name in SESSION_FIELDS and self._send is not None:
            self.push()

    def flash(self, text: str, seconds: float = NOTICE_SECONDS) -> None:
        # Text and expiry in one push: a terminal that drew the new text with
        # the old expiry would show it twice (as a toast, `drawer.toast`).
        send = self._send
        object.__setattr__(self, "_send", None)
        try:
            super().flash(text, seconds)
        finally:
            object.__setattr__(self, "_send", send)
        if send is not None:
            self.push()

    def push(self) -> None:
        """Send the session fields that changed since the last push; lists compare by value."""
        changes = {}
        for name in SESSION_FIELDS:
            value = getattr(self, name)
            if isinstance(value, list):
                value = list(value)
            if self._sent.get(name, _MISSING) != value:
                self._sent[name] = value
                changes[name] = value
        if changes:
            self._send(changes)

    def session_fields(self) -> dict:
        return {name: getattr(self, name) for name in SESSION_FIELDS}


class _Run:
    """A command sent with `run`, until it has run."""

    def __init__(self) -> None:
        self.done = asyncio.get_running_loop().create_future()
        # The background tasks (compaction, MCP) as it began; None until it does.
        self.work: tuple | None = None


class _Owner:
    """A headless caller's queued message: when it starts, or that it never will.

    Told to that caller alone, in order with the view calls, so everything
    between `message_started` and `after_turn` is its turn.
    """

    def __init__(self, client: "_Client") -> None:
        self.client = client

    def started(self) -> None:
        self.client.peer.notify("message_started")

    def dropped(self) -> None:
        self.client.peer.notify("message_dropped")


class _WorkCheck:
    """A single guarded, headless turn; its result never includes a later user turn."""

    def __init__(self, host: SessionHost, session_id: str, id: str, token: str, sandbox: bool):
        self.host = host
        self.session_id = session_id
        self.id = id
        self.token = token
        self.sandbox = sandbox
        self.done = asyncio.get_running_loop().create_future()

    def can_start(self) -> bool:
        from pcode import project_trust, sandbox
        from pcode.work_items import WorkStore

        controller = self.host.controller
        session = getattr(controller.runtime, "session", None)
        workspace = controller.workspace
        if (
            self.done.done()
            or session is None
            or self.session_id != session.info.id
            or self.session_id != self.host.entry.session_id
            or remote_profile.active() is not None
            or (self.sandbox and not sandbox.is_enabled())
        ):
            return False
        try:
            if project_trust.project_code(workspace) and not project_trust.is_trusted(workspace):
                return False
            item = WorkStore(workspace).get(self.session_id, self.id)
            return bool(self.token and item.wake_claim == self.token and item.status == "active")
        except OSError, ValueError:
            return False

    def started(self) -> None:
        pass

    def dropped(self) -> None:
        self.finished("cancelled")

    def finished(self, outcome: str) -> None:
        if not self.done.done():
            self.done.set_result(outcome)


class _Client(ContextLimitCalls):
    """One attached terminal, and the calls it may make."""

    def __init__(self, host: "SessionHost", number: int) -> None:
        self.host = host
        self.number = number
        self.peer: Peer | None = None
        # A caller with no editor (`--attach --print`): popups and side-answer
        # notices meant for "the terminal last used" skip it, and it does not
        # count as a terminal watching the session.
        self.headless = False
        # What attaching took from the terminals, given back if it turns out headless.
        self.displaced: _Client | None = None
        self.unseen_before = False
        # Advertised in `hello` once the terminal's `user`/`turn_started` accept `source`.
        self.prompt_source = False
        # Advertised in `hello` once the client's `confirm` takes `code` (the command) as
        # its sixth argument; older clients get the command as the message instead.
        self.confirm_code = False
        # Whether it ran this session's GUI Sandbox apps when last asked (`gui_app_first`).
        self.has_gui_apps = False
        # The view calls this client wants broadcast (`hello`'s `notifications`); None is
        # all of them. Pcode.app's composer draws no transcript (its observer connection
        # does), so it skips the per-delta encode and send of every streamed event.
        self.notifications: frozenset[str] | None = None
        # Set when the terminal cannot read this host's disk (`hello`'s `mirror`):
        # what of the journal and job state it has been sent (`pcode.host_mirror`).
        self.mirror: MirrorSource | None = None
        # Whether this terminal shows the session right now. Pcode.app reports its
        # pane's visibility (`viewing`); others never do and count as watching.
        self.visible = True

    def wants(self, method: str) -> bool:
        return self.notifications is None or method in self.notifications

    def flush_mirror(self, *, whole: bool = True) -> None:
        """Send what changed on disk, so the view call sent next reads a current copy.

        `whole` sends delta after delta until the copy is current (bounded, so a
        log that never stops growing cannot hold the loop); otherwise one, and
        none while the connection is still sending earlier ones (a slow link).
        """
        if self.mirror is None or self.peer is None:
            return
        if not whole and self.peer.congested():
            return
        state = self.host._state
        directories = (state.get("session_directory") or "", state.get("jobs_directory") or "")
        for _ in range(MIRROR_MAX_DELTAS if whole else 1):
            delta = self.mirror.delta(*directories)
            if delta is None:
                return
            self.peer.notify("mirror", delta)

    def mirror_reset(self) -> None:
        """The terminal lost its copy (it could not write it): send it all again."""
        if self.mirror is not None:
            self.mirror.reset()
            self.flush_mirror()

    # Intents: the controller's, with commands tagged by who sent them.

    def submit(self, text: str, mode: str) -> None:
        if mode == "shell" and remote_profile.active() is not None:
            # A `!command` runs outside the sandbox; an unattended host takes none,
            # whoever connects (its own model's commands cannot connect at all).
            # Said here, as nobody waits for the error; and the state, unchanged so
            # not sent by itself, or the terminal would go on reading as busy.
            refusal = "Shell mode is off in a remote session."
            self.peer.notify("warning", f"Not run: {refusal}")
            self.peer.notify("state", {"busy": self.host.activity.busy})
            raise PermissionError(refusal)
        self.host.touch(self)
        self.host.controller.submit(text, mode)

    def command(self, text: str, tag=None) -> None:
        self.host.touch(self)
        self.host.controller.command(text, (self.number, tag))

    # Host calls for a caller with no editor to watch

    def send(self, text: str, mode: str = "queue", source: str = "") -> None:
        """Send `text`; the caller hears when its turn starts (see `_Owner`).

        `queue` waits for the running turn to end; `steering` joins it at its
        next model request, and the rest of that turn is the caller's (or
        starts one, when the session is idle).
        """
        if mode not in ("queue", "steering"):
            raise ValueError(f"mode must be 'queue' or 'steering', not {mode!r}")
        self.become_headless()
        self.host.active_at = time.monotonic()
        self.host.controller.submit(text, mode, owner=_Owner(self), source=source)

    async def work_check(self, session_id: str, id: str, token: str, sandbox: bool) -> str:
        from pcode.work_wake import _prompt

        check = _WorkCheck(self.host, session_id, id, token, sandbox)
        if not check.can_start():
            raise PermissionError("The work session, check-in or permissions changed.")
        self.become_headless()
        self.host.active_at = time.monotonic()
        self.host.controller.submit(_prompt(id), "queue", owner=check, source="schedule")
        return await check.done

    async def run(self, text: str) -> bool:
        """`command`, returning once it has run, and whether it did.

        A command dropped from the queue (a Ctrl+C elsewhere cleared it) or
        refused (one that waits for an idle session) did not. Background work
        the command started (compaction, MCP sign-in) is waited for, as its
        outcome is the point of sending, say, `/compact`.
        """
        self.become_headless()
        self.host.active_at = time.monotonic()
        tag = (self.number, f"run-{next(self.host.run_ids)}")
        run = self.host.runs[tag] = _Run()
        try:
            self.host.controller.command(text, tag)
            await run.done
        finally:
            self.host.runs.pop(tag, None)
        if run.work is None:
            return False
        controller = self.host.controller
        compaction, mcp = run.work
        if controller.compact_task not in (None, compaction):
            await controller.holds.until_free(HoldKind.HISTORY)
        if controller.mcp_servers.task not in (None, mcp):
            await controller.holds.until_free(HoldKind.MCP)
        return True

    def become_headless(self) -> None:
        """This caller has no editor: give the terminals back what attaching took."""
        if self.headless:
            return
        self.headless = True
        host = self.host
        host.sync_watched()
        if host._latest is self:
            host._latest = self.displaced
        host.update(
            attached=len(host.terminals()),
            unseen=host.entry.unseen or self.unseen_before,
            touch=False,
        )

    def cancel(self) -> None:
        self.host.drop_carried()
        self.host.controller.cancel()

    def set_thinking(self, mode: str) -> None:
        self.host.controller.set_thinking(mode)
        self.host.update(show_thinking=self.host.activity.thinking_mode, touch=False)
        self.host.push_state()
        # Pcode.app's transcript shows or hides thinking rows to match.
        for peer in list(self.host.transcript_observers):
            peer.notify("thinking_mode", self.host.activity.thinking_mode)

    def set_sandbox(self, enabled: bool) -> None:
        from pcode import sandbox

        if not enabled and sandbox.is_locked():
            raise PermissionError("Sandbox is locked on in a remote session.")
        self.host.controller.set_sandbox(bool(enabled))
        self.host.push_state()

    def set_sandbox_default(self, enabled: bool) -> None:
        self.host.controller.set_sandbox_default(bool(enabled))
        self.host.push_state()

    def set_mcp_enabled(self, name: str, enabled: bool) -> None:
        profile = remote_profile.active()
        if enabled and profile is not None and not profile.mcp:
            raise PermissionError("MCP is disabled in a remote session.")
        self.host.controller.mcp_servers.set_enabled(str(name), bool(enabled))
        self.host.push_state()

    def set_mcp_default(self, name: str, enabled: bool) -> None:
        if remote_profile.active() is not None:
            raise PermissionError("MCP defaults cannot be changed in a remote session.")
        self.host.controller.mcp_servers.set_default(str(name), bool(enabled))
        self.host.push_state()

    def mcp_logout(self, name: str) -> None:
        if remote_profile.active() is not None:
            raise PermissionError("MCP sign-ins cannot be changed in a remote session.")
        self.host.controller.mcp_servers.logout_ui(str(name))
        self.host.push_state()

    def enable_all_mcp(self) -> None:
        profile = remote_profile.active()
        if profile is not None and not profile.mcp:
            raise PermissionError("MCP is disabled in a remote session.")
        self.host.controller.mcp_servers.enable_all_ui()
        self.host.push_state()

    def cancel_mcp(self) -> None:
        self.host.controller.mcp_servers.cancel()
        self.host.push_state()

    async def set_live_browser(self, enabled: bool, window: str | None = None) -> dict[str, object]:
        result = await self.host.controller.set_live_browser(bool(enabled), window)
        self.host.push_state()
        return result

    def gui_control(self, event: str) -> None:
        self.host.controller.gui_control(event)

    def adjust_effort(self, direction: int) -> None:
        self.host.controller.effort.adjust(direction)
        self.host.controller.view.session_changed()

    def stop_jobs(self, job_ids) -> None:
        self.host.controller.stop_jobs(job_ids)

    def manage_worker(self, action: str, worker_id: str, text: str = "") -> dict[str, object]:
        return self.host.controller.manage_worker(action, worker_id, text)

    async def navigate_tree(
        self, identity: str | None = None, edit: bool = False
    ) -> dict[str, object]:
        runtime = getattr(self.host.controller, "runtime", None)
        if runtime is None or not hasattr(runtime, "navigate"):
            return {"ok": False, "message": "Session is still starting."}
        try:
            draft = await self.host.controller.navigate_tree(identity, edit=bool(edit))
        except ValueError as exc:
            return {"ok": False, "message": str(exc)}
        self.host.push_state()
        return {"ok": True, "draft": draft}

    async def edit_prompt(self, identity: str, text: str, mode: str = "queue") -> dict[str, object]:
        """Send `text` in place of the prompt of turn `identity`, whatever is running."""
        if mode == "shell" and remote_profile.active() is not None:
            return {"ok": False, "message": "Shell mode is off in a remote session."}
        controller = self.host.controller
        if getattr(controller, "runtime", None) is None:
            return {"ok": False, "message": "Session is still starting."}
        self.host.touch(self)
        try:
            await controller.edit_prompt(identity, text, mode, tag=(self.number, None))
        except ValueError as exc:
            return {"ok": False, "message": str(exc)}
        self.host.push_state()
        return {"ok": True}

    def take_back(self, text: str) -> str | None:
        return self.host.controller.take_back(text)

    def cancel_asides(self) -> None:
        self.host.controller.side_questions.cancel()

    def dismiss_auth_retry(self) -> None:
        self.host.controller.auth_retry.stop_watching()

    def watch_job(self, job_id) -> None:
        self.host.controller.watch_job(job_id)

    def bind_task(self, task_id: str) -> None:
        self.host.controller.bind_task(task_id)

    def set_conductor_context(self, context: dict | None = None) -> None:
        if not self.host.controller.conductor_mode:
            return
        self.host.controller.set_conductor_context(context)

    # Host calls

    def attach(self) -> dict:
        """Everything needed to show the session now; later changes follow as view calls.

        Built and registered with no await in between, so every change arrives
        exactly once: in this welcome or after it.
        """
        return self.host.attach(self)

    async def peek(self) -> dict:
        """Read-only live snapshot without attaching, clearing `unseen`, or reading scrollback."""
        return await self.host.peek()

    async def ask_aside(self, question: str, model: str = "") -> dict:
        """One-shot headless `/btw` against this host's context; records nothing."""
        return await self.host.ask_aside(question, model)

    async def query(self, name: str, *args):
        return await self.host.controller.query(name, *args)

    def asides_read(self, identities) -> None:
        """The terminal showed these answers; no terminal needs telling they are ready."""
        for aside in self.host.controller.side_questions.asides.items:
            if aside.id in identities and not aside.read:
                aside.read = True
                self.host.emit_aside(aside)

    def stop(self, keep_worktree: bool = False) -> None:
        # A remote profile keeps its worktree however the host is stopped.
        self.host.keep_worktree = bool(keep_worktree) or remote_profile.active() is not None
        # Stopped on purpose, not woken later: it tidies as any stop does.
        self.host.hibernating = False
        self.host.asked_to_stop = True
        self.host.stop()

    def stop_if_idle(self, require_detached: bool = False, keep_worktree: bool = False) -> str:
        """`pcode --kill-hosts idle`: "" once stopping, else what it is busy with."""
        return self.host.stop_if_idle(
            require_detached=require_detached, keep_worktree=keep_worktree
        )

    def viewing(self, visible: bool) -> bool:
        """Pcode.app shows (or stopped showing) this session; see `pcode.stream_coalesce`."""
        self.visible = bool(visible)
        self.host.sync_watched()
        return True

    def release(self, cancel: bool = False) -> bool:
        """Pcode.app hibernated this session's pane (see `SessionHost.release`).

        `cancel` takes it back: the pane was shown again before it let go. False
        while a phone uses the session, so the app asks again later.
        """
        if cancel:
            self.host.cancel_release()
        elif self.host.holding:
            return False
        else:
            self.host.release()
        return True

    def restart(self, interrupt: bool = False) -> dict:
        """`/restart all`: `{"id": successor}` once stopping, else `{"skipped": why not}`.

        `interrupt` restarts a busy host too, continuing its turn (see `SessionHost.restart`).
        """
        return self.host.restart(interrupt=bool(interrupt))

    def continue_interrupted(self) -> None:
        """A terminal moved its session here mid-turn (`/detach`): continue that turn.

        Sent only once the terminal has connected, ahead of what was typed
        during the move, so a host that failed to come up never runs it.
        """
        self.host.touch(self)
        self.host.continue_when_ready()


# A GUI Sandbox action unanswered for this long is waiting on the user.
GUI_PROMPT_SECONDS = 3.0


@contextlib.contextmanager
def _awaiting_user_after(host: SessionHost, seconds: float):
    """`host.awaiting_user()`, entered only if the block is still running after `seconds`."""
    with contextlib.ExitStack() as wait:
        timer = asyncio.get_running_loop().call_later(
            seconds, lambda: wait.enter_context(host.awaiting_user())
        )
        try:
            yield
        finally:
            timer.cancel()


class HostView:
    """The controller's view in a host: calls go to the attached terminals.

    Plain calls go to every terminal and into the catch-up buffer. Popups and
    commands handed back go to the terminal whose command is running (a
    command's tag carries its sender), or else the one that sent the last
    thing; with no terminal attached they are answered with nothing.
    """

    def __init__(self, host: "SessionHost") -> None:
        self._host = host
        # The running command's tag as its terminal gave it (see `read_asides`).
        self._command_tag = None
        # Side-answer viewers open in a terminal (see `read_asides`), and
        # what they asked for while it is kept.
        self.viewers: set[asyncio.Task] = set()

    def __getattr__(self, name: str):
        if name.startswith("_"):
            raise AttributeError(name)

        def call(*args, **kwargs):
            self._host.emit(name, args, kwargs)

        return call

    # Turns: the buffer restarts where a turn begins.

    def turn_started(
        self,
        text: str,
        *,
        echo: bool,
        continuation: bool = False,
        continue_kind: str = "",
        source: str = "",
    ) -> None:
        from pcode.app_control import HANDBACK_SOURCE
        from pcode.job_notices import WAKE_SOURCE

        # A job wake-up's prompt is pcode's notice, never the session's last prompt.
        self._host.turn_began(
            "" if continuation or source in (WAKE_SOURCE, HANDBACK_SOURCE) else text
        )
        kwargs: dict = {"echo": echo}
        if continuation:
            kwargs["continuation"] = True
        if continue_kind:
            kwargs["continue_kind"] = continue_kind
        if source:
            kwargs["source"] = source
        self._host.emit("turn_started", (text,), kwargs)

    def restart_to_retry(self) -> bool:
        return stale_retry.restart(self._host)

    async def after_turn(self) -> None:
        self._host.turn_finished()
        session = getattr(self._host.controller.runtime, "session", None)
        run_id = session.tree.active if session is not None else ""
        self._host.emit("after_turn", (), {"run_id": run_id} if run_id else {})

    async def after_command(self, tag=None) -> None:
        self._host.push_state()
        # Terminals get it untagged, as ever; a `run` caller is waiting for its own.
        self._host.emit("after_command", (), {})
        run = self._host.run_for(tag)
        if run is not None and not run.done.done():
            run.done.set_result(None)
        if not self._host.controller.running:
            # Only the terminal that sent it: `sender` would guess for an untagged one.
            client = self._host.sender(tag)[0] if isinstance(tag, (list, tuple)) else None
            if client is not None:
                # Ahead of `host_closed`, which can overtake the reply to `run`:
                # ending the session was what this caller asked for, so its
                # terminal exits as an in-process one would, not as after a crash.
                client.peer.notify("session_ended")
            # Unless a signal stopped the host while the command ran.
            if not self._host.stopped.is_set():
                self._host.asked_to_stop = True
            self._host.stop()

    def session_changed(self) -> None:
        self._host.push_state()
        for peer in list(self._host.transcript_observers):
            peer.notify("session_changed", self._host.entry.session_id)
        # A resume or a new runtime brings its own plan store.
        self._host.refresh_plan()
        self._host.refresh_session_context()

    def turn_event(self, event) -> None:
        self._host.emit("turn_event", (event,), {})
        # A status is not news by itself: a changed one restarts the watch
        # (`_activity_changed`).
        if not isinstance(event, RunStatus):
            self._host.quiet.updated()
        if isinstance(event, PlanUpdated):
            # The turn's authoritative snapshot, read from the store after
            # every settled tool (`stream_events`), so planning calls need no hook.
            self._host.push_plan(event.items)

    def commands_changed(self) -> None:
        self._host.push_state()
        # A workspace switch registers its skills again.
        self._host.refresh_session_context()

    def preview_reply(self, text: str) -> None:
        self._host.emit("preview_reply", (text,), {})
        reply = getattr(self._host.controller.runtime, "reply", None)
        if reply is None:
            return
        # Only transcript observers (Pcode.app) draw these; terminals answer from their own preview.
        events = reply(text, app=True)
        for peer in list(self._host.transcript_observers):
            peer.notify("user", text)
            for event in events:
                peer.notify("turn_event", event)

    def show_events(self, events) -> None:
        # Pcode.app's transcript takes events one at a time (merged side threads
        # replay as `user` then this, and need their answers beside the prompt).
        events = tuple(events)
        self._host.emit("show_events", (events,), {})
        for peer in list(self._host.transcript_observers):
            for event in events:
                peer.notify("turn_event", event)

    def tool_result(self, event) -> None:
        # A job's exit (`JobFinished`) lands outside any turn's event stream.
        # Pcode.app reads it as one more `turn_event`, which settles the job's
        # Activity row as a resumed conversation's journal already does.
        self._host.emit("tool_result", (event,), {})
        for peer in list(self._host.transcript_observers):
            peer.notify("turn_event", event)

    def redraw(self) -> None:
        pass  # Terminals repaint on what they receive.

    def aside_changed(self, aside) -> None:
        self._host.emit_aside(aside)

    def aside_answered(self, aside) -> None:
        self._host.emit_aside(aside)
        client = self._host.latest_client()
        if client is not None:
            client.peer.notify("aside_answered", self._host.aside_state(aside))

    # Requests to one terminal

    async def run_command(self, text: str, *, idle: bool, tag) -> None:
        self._host.run_began(tag)
        client, own_tag = self._host.sender(tag)
        if client is None:
            return
        try:
            await client.peer.request("run_command", text, idle=idle, tag=own_tag)
        except ConnectionError:
            pass

    def command_started(self, tag) -> None:
        self._host.run_began(tag)
        client, own_tag = self._host.sender(tag)
        self._host.running_command = client
        self._command_tag = own_tag
        if client is not None:
            client.peer.notify("command_started", own_tag)

    def command_finished(self) -> None:
        client, self._host.running_command = self._host.running_command, None
        self._command_tag = None
        if client is not None and client.peer is not None:
            client.peer.notify("command_finished")

    async def _ask(self, method: str, *args):
        client = self._host.running_command or self._host.latest_client()
        if client is None:
            self._host.emit("note", (f"{method} needs an attached terminal.",), {})
            return None
        client.flush_mirror()
        try:
            return await client.peer.request(method, *args)
        except ConnectionError:
            return None

    async def choose_model(self, values, providers, current):
        with self._host.awaiting_user():
            return await self._ask("choose_model", list(values), sorted(providers), current)

    async def read_asides(self, thread: str | None = None):
        """Open the side-answer viewer in the asking terminal, without waiting for it.

        The viewer stays open as long as its reader likes, and the host runs
        one command at a time: awaited here, one terminal's open viewer would
        stall every other terminal's commands behind it. So the command ends
        at once, and a thread the viewer asks to bring into the conversation
        is kept from outside the queue, as a thread in the drawer is (`keep_thread`).
        """
        client = self._host.running_command
        if client is None or client.headless:
            # Asking a side question from a headless caller starts it without
            # trying to open an interactive viewer; bare `/btw` still reports why.
            if thread is not None:
                return None
            # A headless caller only says it cannot show the viewer, at once
            # and while its command still runs, so `run` reports it failed.
            return await self._ask("read_asides")
        if thread is not None:
            self._host.flush_observers()
        task = asyncio.create_task(self._read_asides(client, self._command_tag, thread))
        self.viewers.add(task)
        task.add_done_callback(self.viewers.discard)
        return None

    async def _read_asides(self, client: "_Client", tag, thread: str | None = None) -> None:
        from pcode.rpc import RemoteError

        # The tag goes along: the command has finished by the time the viewer
        # opens, and the terminal needs it to tell an auto-open (see `SideThreads.read`).
        args = (tag, thread) if thread is not None else (tag,)
        try:
            request = await client.peer.request("read_asides", *args)
        except ConnectionError, RemoteError:
            return
        if request is None:
            return
        controller = self._host.controller
        try:
            await controller.side_questions.keep_thread(
                request.thread, request.action, request.instructions
            )
        except Exception as error:
            controller.command_failed("/btw", error)

    async def browse_jobs(self) -> None:
        await self._ask("browse_jobs")

    async def read_secret(self, title: str, prompt: str, detail: str = "") -> str | None:
        with self._host.awaiting_user():
            return await self._ask("read_secret", title, prompt, detail)

    async def share_secret(self, request: dict) -> dict | None:
        from pcode.secret_sharing import ask_client

        client = self._host.running_command
        if client is None or client.headless:
            client = self._host.latest_client()
        if remote_profile.active() is not None or client is None:
            return {"status": "unavailable"}
        with self._host.awaiting_user():
            return await ask_client(client.peer, request)

    async def mcp_confirm(self, server: str, message: str) -> str:
        from pcode.rpc import RemoteError

        client = self._host.latest_client()
        if remote_profile.active() is not None or client is None or client.headless:
            return "unavailable"
        token = secrets.token_hex(16)
        with self._host.awaiting_user():
            try:
                answer = await client.peer.request("mcp_confirm", server, message, token)
            except asyncio.CancelledError:
                # Dropping an RPC future doesn't dismiss the remote popup.
                with contextlib.suppress(ConnectionError, RemoteError, TimeoutError):
                    async with asyncio.timeout(1):
                        await client.peer.request("mcp_dismiss", token)
                raise
            except ConnectionError:
                # Never re-prompt a different client.
                return "disconnected"
            except RemoteError:
                return "unsupported"
        return answer if answer in ("accept", "decline") else "cancel"

    async def confirm(
        self,
        title: str,
        message: str,
        detail: str = "",
        allow_label: str = "Allow",
        deny_label: str = "Deny",
        code: str = "",
    ) -> bool:
        from pcode.rpc import RemoteError

        if remote_profile.active() is not None:
            return False
        candidates: list[_Client] = []
        for client in (
            self._host.running_command,
            self._host.latest_client(),
            *self._host.clients.values(),
        ):
            if client is not None and not client.headless and client not in candidates:
                candidates.append(client)
        if not candidates:
            return False
        with self._host.awaiting_user():
            for client in candidates:
                try:
                    return bool(
                        await client.peer.request(
                            "confirm",
                            *confirm_args(
                                title,
                                message,
                                detail,
                                allow_label,
                                deny_label,
                                code,
                                takes_code=client.confirm_code,
                            ),
                        )
                    )
                except ConnectionError, RemoteError:
                    continue
        return False

    async def browser_action(self, action: str, params: dict | None = None) -> dict | None:
        from pcode.rpc import RemoteError

        candidates: list[_Client] = []
        for client in (
            self._host.running_command,
            self._host.latest_client(),
            *self._host.clients.values(),
        ):
            if client is not None and not client.headless and client not in candidates:
                candidates.append(client)
        if not candidates:
            return {
                "ok": False,
                "error": "The browser requires an attached Pcode.app window.",
            }
        last_error = "The browser requires Pcode.app."
        wait_ctx = (
            self._host.awaiting_user() if action in {"live_request"} else contextlib.nullcontext()
        )
        with wait_ctx:
            for client in candidates:
                try:
                    result = await client.peer.request("browser_action", action, params or {})
                except (ConnectionError, RemoteError) as error:
                    last_error = str(error)
                    continue
                if isinstance(result, dict):
                    if result.get("ok") is False and "requires Pcode.app" in str(
                        result.get("error", "")
                    ):
                        last_error = str(result["error"])
                        continue
                return result
        return {"ok": False, "error": last_error}

    async def gui_action(self, action: str, params: dict | None = None) -> dict | None:
        """Send a GUI Sandbox action (`dev/gui-sandbox.md`) to an attached Pcode.app."""
        from pcode.gui_sandbox import gui_app_first, gui_unavailable
        from pcode.rpc import RemoteError

        candidates: list[_Client] = []
        for client in (
            self._host.running_command,
            self._host.latest_client(),
            *self._host.clients.values(),
        ):
            if client is not None and not client.headless and client not in candidates:
                candidates.append(client)
        error = gui_unavailable()
        if not candidates:
            return error
        if len(candidates) > 1:
            candidates = await gui_app_first(candidates)
        # The first launch may wait on the user's inline approval; any later action on a
        # permission prompt, which shows only as the reply taking long.
        # Collecting a recording never asks, but can take that long.
        if action == "launch":
            wait_ctx = self._host.awaiting_user()
        elif action == "record" and not (params or {}).get("on"):
            wait_ctx = contextlib.nullcontext()
        else:
            wait_ctx = _awaiting_user_after(self._host, GUI_PROMPT_SECONDS)
        with wait_ctx:
            for client in candidates:
                try:
                    result = await client.peer.request("gui_action", action, params or {})
                except (ConnectionError, RemoteError) as exc:
                    error["error"] = str(exc)
                    continue
                if isinstance(result, dict):
                    if result.get("code") == error["code"]:
                        continue  # A terminal, attached to the same session as the app.
                    return result
        return error

    async def workspace_action(self, action: str, params: dict | None = None) -> dict | None:
        from pcode.rpc import RemoteError

        if not self._host.controller.conductor_mode:
            return {"ok": False, "error": "Workspace control is only available to Conductor."}

        candidates: list[_Client] = []
        for client in (
            self._host.running_command,
            self._host.latest_client(),
            *self._host.clients.values(),
        ):
            if client is not None and not client.headless and client not in candidates:
                candidates.append(client)
        if not candidates:
            return {
                "ok": False,
                "detached": True,
                "error": "Workspace control requires an attached Pcode.app window.",
            }
        last_error = "Workspace control requires Pcode.app."
        for client in candidates:
            try:
                result = await client.peer.request("workspace_action", action, params or {})
            except (ConnectionError, RemoteError) as error:
                last_error = str(error)
                continue
            if isinstance(result, dict):
                return result
        return {"ok": False, "error": last_error}


class SessionHost:
    """Serves one controller to the terminals attached to it."""

    def __init__(self, entry: HostEntry, directory: Path | None = None) -> None:
        self.entry = entry
        self.directory = directory or host_dir()
        self.clients: dict[int, _Client] = {}
        self._numbers = itertools.count(1)
        self._latest: _Client | None = None
        self.running_command: _Client | None = None
        # Commands sent with `run`, by tag, until they have run.
        self.runs: dict[tuple, _Run] = {}
        self.run_ids = itertools.count(1)
        self.view = HostView(self)
        self.quiet = QuietWatch(self._quiet_limit, self._publish_quiet)
        self.activity = MirroredActivity(self._activity_changed)
        # Started with no model, it previews until /model finishes startup. With
        # one, no preview stands in: a model that fails to start fails loudly.
        runtime = None if entry.model else PreviewRuntime()
        self.controller = SessionController(self.view, self.activity, runtime)
        self.controller.starts_on_model = True
        self.controller.interactive = True
        # A loop task cancelled while the host shuts down is not a Ctrl+C.
        self.controller.closing = lambda: not self.controller.running
        # Everything shown since the journal offset `settled_end`: a terminal
        # attaching reads the journal up to there and replays these after it.
        self._calls: list[tuple[str, tuple, dict]] = []
        self._fragments: list[str] = []
        self.settled_end: int | None = None
        self._state: dict = {}
        self._observer_metadata: dict[str, str] = {}
        # What the session started with, as last sent to transcript observers
        # (`session_context`), and the part of it read off the disk and git:
        # too slow for `push_state`, so `refresh_session_context` reads it.
        self._observer_context: dict = {}
        self._context_found: dict = {}
        self._context_read: asyncio.Task | None = None
        self._context_stale = False
        self.stopped = asyncio.Event()
        # A restart resumes this session in its worktree, so stopping must not tidy it away.
        self.keep_worktree = False
        self.server: asyncio.AbstractServer | None = None
        self.tasks: list[asyncio.Task] = []
        # Per controller loop: the next restart delay, and the last crash reported.
        self._loop_backoff: dict[str, float] = {}
        self._loop_reports: dict[str, str] = {}
        self._mirror_timer: asyncio.Task | None = None
        # When the host last had a terminal or work; the idle clock starts here.
        self.active_at = time.monotonic()
        # Stopped for being idle, not asked to: an unseen result is remembered.
        self.idle_stopped = False
        # Someone asked for the stop (`--kill-hosts`, `/stop`): Pcode.app then leaves
        # its pane stopped, where one that lost its host at rest starts another.
        self.asked_to_stop = False
        # The host `restart` asked to carry the session on once this one has gone.
        self.successor: str | None = None
        # What that successor needs to pick up a turn the restart stopped
        # (`hand_over`), and what the host this one replaced left it (`take_over`).
        self.carry: dict | None = None
        self.carried: dict | None = None
        self._handing_over: asyncio.Task | None = None
        # Started by `stale_retry.restart`, and no turn has worked since.
        self.retrying = False
        # Open connections, counted from hello on: a terminal mid-handshake is not
        # a client yet, and must not find the host gone.
        self.connections = 0
        # Connections that are there to keep the host running (`pcode mobile`).
        self.holding: set[int] = set()
        # In-flight headless `ask_aside` RPCs, counted in `busy_with()`.
        self._host_asides = 0
        # A remote profile's per-turn wall clock, while a turn runs.
        self._turn_clock: asyncio.TimerHandle | None = None
        # Drawers watching the side questions (`pcode.drawer`): not terminals,
        # not connections, and allowed to call nothing.
        self.observers: set[Peer] = set()
        # Read-only transcript observers (e.g. Pcode.app live transcript pane):
        # receive settled history + catch-up calls + live data-only view calls
        # without affecting `attached`, `unseen`, `_latest`, or the idle clock.
        self.transcript_observers: set[Peer] = set()
        # Read by `pcode.stream_coalesce` in everything `_serve` runs.
        self.watch = WatchState()
        # Journal size behind the history observers got while the host booted.
        self.boot_history_end: int | None = None
        # Side questions changed since observers last heard, sent together
        # shortly after, so a streaming answer is not rendered per token.
        self._observed: dict[str, object] = {}
        self._observe_flush: asyncio.TimerHandle | None = None
        # Waiting to stop for Pcode.app's hibernated pane (`release`), and
        # whether stopping then tidies the worktree as a hibernation (unset
        # again if a terminal attaches first).
        self._release: asyncio.Task | None = None
        self.hibernating = False
        # The conversation's plan as last sent (`plan_changed`), and the read
        # of the store that will update it, if one is pending.
        self.plan: list[dict] = []
        self._plan_read: asyncio.Task | None = None
        # Something replaced the plan store while a read was in flight.
        self._plan_stale = False
        # Active prompts parked waiting on user input (approval, secret, picker, browser handoff).
        self._user_wait_count = 0

    @property
    def socket(self) -> Path:
        return socket_path(self.entry.id, self.directory)

    @property
    def busy(self) -> bool:
        return bool(self.activity.busy or self.controller.working())

    # Serving

    async def serve(self) -> None:
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        path = self.socket
        path.unlink(missing_ok=True)
        self.server = await asyncio.start_unix_server(self._accept, path=path, limit=LINE_LIMIT)
        os.chmod(path, 0o600)
        # Not activity: a resumed session keeps the age `main` gave it from its last turn.
        self.update(state="idle", show_thinking=self.activity.thinking_mode, touch=False)
        if self.entry.session_id:
            # Running again, so /attach lists the host instead of the stopped one.
            forget_stopped(self.entry.session_id, self.directory)

    async def boot(self) -> None:
        """Build the runtime, say what a new session says, then start the loops.

        Terminals may attach while this runs: they see the startup notes as
        they come, and anything they send waits for the loops.
        """
        controller = self.controller
        try:
            if (preset := controller.startup_error) is not None:
                raise preset  # Found before boot (`_serve`); /model recovers from it.
            await controller.initialize_runtime()
        except Exception as error:  # noqa: BLE001 - reported to the terminals.
            controller.startup_error = error
            self.view.error(error_message(error), title="Agent startup failed")
            print(f"startup failed: {error_message(error)}", file=sys.stderr, flush=True)
        finally:
            controller.startup_pending = False
        # A resumed conversation is in the journal already; what follows is not.
        self.reset_buffer()
        if controller.startup_error is None:
            if controller.resuming:
                # Terminals attached while it loaded draw it now (the state
                # first, so they know which journal to read).
                self.push_state()
                self.view.replay_conversation()
            controller.show_startup_context()
            controller.warn_without_credentials()
            # Optional, and it can hang; the session must not wait for it.
            self.tasks.append(asyncio.create_task(self._refresh_context()))
            self.tasks.append(asyncio.create_task(controller.warn_outdated()))
            profile = remote_profile.active()
            if (
                controller.model
                and not controller.conductor_mode
                and (profile is None or profile.mcp)
            ):
                controller.mcp_servers.start_defaults()
        if self.carried is not None:
            # Before the loops start: the continued turn goes ahead of anything
            # a terminal sent while this host booted.
            self.take_over(self.carried)
            self.carried = None
        self.push_state()
        self.start()

    async def _refresh_context(self) -> None:
        refresh = getattr(self.controller.runtime, "refresh_context", None)
        if refresh is None:
            return
        try:
            await refresh()
        except Exception as error:  # noqa: BLE001 - metadata only.
            print(f"context metadata unavailable: {error}", file=sys.stderr, flush=True)
        self.controller._persist_session_context()
        self.push_state()

    def _start_mirror_timer(self) -> None:
        if self._mirror_timer is None:
            self._mirror_timer = asyncio.create_task(self._flush_mirrors())
            self.tasks.append(self._mirror_timer)

    async def _flush_mirrors(self) -> None:
        """Keep mirroring terminals current between view calls: job logs, mostly."""
        while True:
            await asyncio.sleep(MIRROR_FLUSH_SECONDS)
            for client in list(self.clients.values()):
                try:
                    client.flush_mirror(whole=False)
                except Exception as error:  # noqa: BLE001 - one bad read must not end the timer.
                    print(f"mirror flush failed: {error}", file=sys.stderr, flush=True)

    def start(self) -> None:
        """Run the controller's loops: turns, commands, and background jobs."""
        controller = self.controller
        for name in ("consume", "consume_commands", "watch_jobs", "watch_quota"):
            self._run_loop(getattr(controller, name))
        controller.open_queue()
        # A resumed conversation restored its plan before anything was sent.
        self.refresh_plan()
        self.refresh_session_context()

    def _run_loop(self, loop) -> None:
        """Run one of the controller's `while running` loops, restarting it if it crashes.

        A loop that ended with an error used to leave the host up and
        reporting busy with nothing taking its queue: every later message
        waited forever, silently. Say what killed it, here and in the
        session's errors.log, and start it again, backing off from a second
        to a minute while it keeps dying straight away.

        Only a stopping host ends a loop on purpose (`close` and `stop` clear
        `running` first), so a task that reports `cancelled()` while the host
        runs is a stray `CancelledError` the loop raised itself, and is
        restarted like any crash.
        """
        task = asyncio.create_task(loop())
        self.tasks.append(task)
        started = time.monotonic()

        def ended(task: asyncio.Task) -> None:
            with contextlib.suppress(ValueError):
                self.tasks.remove(task)
            if self.stopped.is_set() or not self.controller.running:
                return
            name = loop.__name__
            delay = self._loop_backoff.get(name, LOOP_RESTART_SECONDS)
            if time.monotonic() - started >= LOOP_RESTART_MAX_SECONDS:
                delay = LOOP_RESTART_SECONDS  # It ran fine for a while: not a crash loop.
            self._loop_backoff[name] = min(delay * 2, LOOP_RESTART_MAX_SECONDS)
            # Scheduled before anything that writes: on a full disk the report
            # below can raise, and the restart is what matters.
            asyncio.get_running_loop().call_later(delay, self._restart_loop, loop)
            error = None if task.cancelled() else task.exception()
            reason = (
                "crashed" if error is not None else "was cancelled" if task.cancelled() else "ended"
            )
            with contextlib.suppress(OSError):
                print(f"{name} {reason}; restarting it in {delay:g}s", file=sys.stderr, flush=True)
            if error is None:
                return
            from pcode.diagnostics import error_report

            report = error_report(error)
            if report == self._loop_reports.get(name):
                return  # The same crash again: said once is enough.
            self._loop_reports[name] = report
            with contextlib.suppress(OSError):
                print(report, file=sys.stderr, flush=True)
            session = getattr(self.controller.runtime, "session", None)
            if session is not None:
                session.record_error(error, run_id=f"host loop {name}")

        task.add_done_callback(ended)

    def _restart_loop(self, loop) -> None:
        if not self.stopped.is_set() and self.controller.running:
            self._run_loop(loop)

    async def _accept(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.connections += 1
        try:
            await self._handshake(reader, writer)
        finally:
            self.connections -= 1

    async def _handshake(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            hello = await read_message(reader)
        except ValueError:
            hello = None
        if hello is not None and hello.get("type") == "observe":
            await self._observe(hello, reader, writer)
            return
        if hello is not None and hello.get("type") == "observe_transcript":
            await self._observe_transcript(hello, reader, writer)
            return
        if hello is None or hello.get("type") != "hello":
            writer.close()
            return
        if hello.get("protocol") != PROTOCOL:
            writer.write(
                dumps(
                    {
                        "type": "error",
                        "message": f"This session host speaks protocol {PROTOCOL}, the terminal "
                        f"{hello.get('protocol')}. Restart one of them on the same pcode.",
                    }
                )
            )
            await writer.drain()
            writer.close()
            return
        writer.write(dumps({"type": "ready", "protocol": PROTOCOL}))
        client = _Client(self, next(self._numbers))
        client.prompt_source = bool(hello.get("prompt_source"))
        client.confirm_code = bool(hello.get("confirm_code"))
        client.notifications = _hello_notifications(hello)
        if hello.get("mirror"):
            client.mirror = MirrorSource()
            self._start_mirror_timer()
        client.peer = Peer(reader, writer, client, allowed=INTENTS | HOST_CALLS)
        if hello.get("hold"):
            self.holding.add(client.number)
        try:
            await client.peer.serve()
        except ValueError, ConnectionError:
            pass
        finally:
            self.holding.discard(client.number)
            client.peer.close()
            if self.clients.pop(client.number, None) is not None:
                self.active_at = time.monotonic()
                if self._latest is client:
                    self._latest = next(reversed(self.clients.values()), None)
                if self.running_command is client:
                    self.running_command = None
                self.sync_watched()
                if not self.stopped.is_set():
                    self.update(attached=len(self.terminals()), touch=False)

    async def _observe(
        self, hello: dict, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        """A drawer showing the side questions (`pcode.drawer`), until it goes.

        It gets every side question, then each change. It may call nothing,
        and it is not a terminal: it neither keeps an idle host running nor
        marks a finished turn seen.
        """
        from pcode import drawer

        if hello.get("version") != drawer.OBSERVER_VERSION:
            message = "This session host's pcode does not speak this drawer's version."
            writer.write(dumps({"type": "error", "message": message}))
            await writer.drain()
            writer.close()
            return
        writer.write(dumps({"type": "ready", "version": drawer.OBSERVER_VERSION}))
        peer = Peer(reader, writer, object(), allowed=frozenset())
        counted = False
        try:
            self.observers.add(peer)
            asides = self.controller.side_questions.asides.items
            peer.notify("asides", [self.aside_state(aside) for aside in asides])
            # Counted from hello on, as every connection; no longer once it is a drawer.
            self.connections -= 1
            counted = True
            await peer.serve()
        except ValueError, ConnectionError:
            pass
        finally:
            if counted:
                self.connections += 1
            self.observers.discard(peer)
            peer.close()

    def _settled_history_stamp(self) -> tuple[dict | None, bool]:
        """Complete-file stamp of `transcript.jsonl` when settled history covers the whole file."""
        runtime = self.controller.runtime
        is_booting = runtime is None
        journal = (
            getattr(self.controller, "_saved_session", None)
            if is_booting
            else getattr(runtime, "session", None)
        )
        session_id = self.entry.session_id
        if journal is None or not session_id:
            return None, is_booting
        journal_id = getattr(getattr(journal, "info", None), "id", None)
        if journal_id is not None and journal_id != session_id:
            return None, is_booting
        try:
            st = (journal.directory / "transcript.jsonl").stat()
        except OSError:
            return None, is_booting
        effective_end = st.st_size if is_booting else self.settled_end
        if effective_end != st.st_size:
            return None, is_booting
        mtime_sec, mtime_nsec = divmod(st.st_mtime_ns, 1_000_000_000)
        tree = getattr(journal, "tree", None)
        active_node = (getattr(tree, "active", None) or "") if tree is not None else ""
        return {
            "session_id": session_id,
            "inode": st.st_ino,
            "size": st.st_size,
            "mtime_sec": mtime_sec,
            "mtime_nsec": mtime_nsec,
            "active_node": active_node,
        }, is_booting

    def _read_settled_history_checked(
        self, stamp: dict | None = None
    ) -> tuple[list[dict], dict | None]:
        """Read settled history and return `(records, verified_stamp)`.

        Only falls back to `_saved_session` while booting (`runtime is None`). When a
        `stamp` is supplied while booting, caps the read to `stamp["size"]`. Clears the
        returned stamp if reading fails with `OSError` or the file changed since `stat()`.
        """
        runtime = self.controller.runtime
        if runtime is not None:
            session = getattr(runtime, "session", None)
            if session is None or self.settled_end is None:
                return [], None
            try:
                records, st, bytes_read = _read_observer_history(session, self.settled_end)
            except OSError:
                return [], None
            verified = (
                stamp
                if (stamp is not None and _stamp_matches_stat(stamp, st, bytes_read))
                else None
            )
            return records, verified
        # Still booting (`runtime is None`): the conversation being resumed is on disk
        # already. Without this, an observer that connects first is told the session is empty.
        saved = getattr(self.controller, "_saved_session", None)
        if saved is None:
            return [], None
        read_limit = stamp["size"] if stamp is not None else None
        try:
            records, st, bytes_read = _read_observer_history(saved, read_limit)
        except OSError:
            return [], None
        self.boot_history_end = bytes_read
        verified = (
            stamp if (stamp is not None and _stamp_matches_stat(stamp, st, bytes_read)) else None
        )
        return records, verified

    def _read_settled_history(self) -> list[dict]:
        """The settled journal (up to `settled_end`) as a transcript observer draws it."""
        history, _ = SessionHost._read_settled_history_checked(self)
        return history

    def _replay_to_observers(self, method: str) -> None:
        """Send transcript observers the conversation a replay just redrew, as `history`."""
        session = getattr(self.controller.runtime, "session", None)
        boot_end, self.boot_history_end = self.boot_history_end, None
        if session is None or not self.transcript_observers:
            return  # Nothing saved to read: keep what they show.
        if method == "replay_conversation" and boot_end is not None:
            with contextlib.suppress(OSError):
                if session.journal_size() == boot_end:
                    # Boot loaded what observers were shown while it ran; don't
                    # make them rebuild a long transcript a second time.
                    return
        broadcast(list(self.transcript_observers), "history", self._read_settled_history())

    async def _observe_transcript(
        self, hello: dict, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        """Read-only live transcript observer (settled history + catch-up + live data calls).

        Like `_observe`, does not count as an attached terminal, clear `unseen`, or
        reset the idle clock. Builds the snapshot and registers before any `await` so
        the merge of settled history, catch-up buffer, and live notifications is
        exactly-once by construction.
        """
        from pcode.preferences import APP_PACE, load_preferences
        from pcode.rpc import encode

        if hello.get("version") != TRANSCRIPT_OBSERVER_VERSION:
            message = (
                f"This session host speaks transcript observer version "
                f"{TRANSCRIPT_OBSERVER_VERSION}, not {hello.get('version')}."
            )
            writer.write(dumps({"type": "error", "message": message}))
            await writer.drain()
            writer.close()
            return

        stamp, is_booting = self._settled_history_stamp()
        history_unchanged = _known_history_matches(hello.get("known_history"), stamp)
        if history_unchanged:
            if is_booting and stamp is not None:
                self.boot_history_end = stamp["size"]
            history: list[dict] = []
        else:
            history, stamp = self._read_settled_history_checked(stamp)
        calls = [
            # A job's exit goes to terminals as `tool_result` and to observers as
            # a `turn_event` (`HostView.tool_result`); catch-up does the same.
            ["turn_event" if name == "tool_result" else name, encode(list(args)), encode(kwargs)]
            for name, args, kwargs in self.buffer
            if name in TRANSCRIPT_OBSERVER_CALLS or name == "tool_result"
        ]
        paced = load_preferences().get("paced_scrollback", APP_PACE)
        welcome = {
            "type": "ready",
            "version": TRANSCRIPT_OBSERVER_VERSION,
            "id": self.entry.id,
            "session_id": self.entry.session_id,
            "title": self.entry.title,
            "workspace": self.entry.workspace,
            "model": self.controller.model or self.entry.model,
            "rate_limit_fallback_from": self.controller.rate_limit_fallback_from or "",
            "team": self.controller.team.as_dict() if self.controller.team else None,
            "auto": self.controller.auto.as_dict() if self.controller.auto else None,
            "effort": self.controller.current_effort(),
            "context": self.controller.context_label().removeprefix(" · "),
            "state": self.entry.state,
            "busy": self.activity.busy,  # Later `state` calls carry only changes.
            "paced_scrollback": paced,
            "show_thinking": self.activity.thinking_mode,
            "queued_prompts": list(self.activity.queued_prompts),
            "queued_modes": list(self.activity.queued_modes),
            "plan": self.plan,
            "session_context": self.session_context(self._state),
            "history": history,
            "calls": calls,
        }
        if history_unchanged:
            welcome["history_unchanged"] = True
        if stamp is not None:
            welcome["history_stamp"] = stamp
        writer.write(dumps(welcome))
        peer = Peer(reader, writer, object(), allowed=frozenset())
        counted = False
        try:
            self.transcript_observers.add(peer)
            self.sync_watched()
            self.connections -= 1
            counted = True
            await peer.serve()
        except ValueError, ConnectionError:
            pass
        finally:
            if counted:
                self.connections += 1
            self.transcript_observers.discard(peer)
            self.sync_watched()
            peer.close()

    def flush_observers(self) -> None:
        if self._observe_flush is not None:
            self._observe_flush.cancel()
            self._observe_flush = None
        if self._observed:
            self._notify_observers()

    def _notify_observers(self) -> None:
        self._observe_flush = None
        changed, self._observed = list(self._observed.values()), {}
        for aside in changed:
            state = self.aside_state(aside)
            for peer in list(self.observers):
                peer.notify("aside_changed", state)

    def attach(self, client: _Client) -> dict:
        from pcode.rpc import encode

        self.active_at = time.monotonic()
        self.clients[client.number] = client
        client.displaced, self._latest = self._latest, client
        client.unseen_before = self.entry.unseen
        self.sync_watched()
        # Shown now, so whatever finished while nobody watched has been seen.
        self.update(attached=len(self.terminals()), unseen=False, touch=False)
        self._state = self.controller.session_state()
        # Ahead of this reply, which names the journal the terminal reads.
        client.flush_mirror()
        session = getattr(self.controller.runtime, "session", None)
        # The prompt a fork left unanswered, for this terminal's editor. Read from
        # the session being resumed while the agent is still starting (never
        # later: `/new` leaves that one behind). Offered once, so a reconnect
        # does not put back what the user deleted.
        holder = session
        if holder is None and self.controller.startup_pending:
            holder = getattr(self.controller, "_saved_session", None)
        draft = getattr(holder, "fork_draft", "")
        if draft:
            holder.fork_draft = ""
        return {
            "id": self.entry.id,
            "pid": os.getpid(),
            "session": self._state,
            "activity": self.activity.session_fields(),
            "asides": [
                self.aside_state(aside) for aside in self.controller.side_questions.asides.items
            ],
            "settled_end": self.settled_end,
            "forked_from": getattr(session, "forked_from", None) or "",
            "fork_requested": getattr(session, "fork_requested", False),
            "draft": draft,
            "plan": self.plan,
            # Already encoded: a buffered call's arguments are whatever the view got.
            "calls": [
                [
                    name,
                    encode(list(args)),
                    encode(client_kwargs(name, kwargs, prompt_source=client.prompt_source)),
                ]
                for name, args, kwargs in self.buffer
                if client.wants(name)
            ],
        }

    async def peek(self) -> dict:
        """Read-only live snapshot: state, plan, running jobs, asides, and activity.

        Does not register as a terminal, change `attached`, clear `unseen`, or
        serialize the scrollback catch-up buffer.
        """
        controller = self.controller
        runtime = controller.runtime
        plan_store = getattr(runtime, "plan_store", None)
        plan = (
            [item.model_dump(mode="json") for item in await plan_store.get_items()]
            if plan_store is not None
            else []
        )
        jobs_reg = getattr(runtime, "jobs", None)
        jobs = (
            [
                {
                    "id": job.id,
                    "command": job.command,
                    "purpose": job.purpose,
                    "adopted": job.adopted,
                }
                for job in jobs_reg.running()
            ]
            if jobs_reg is not None
            else []
        )
        asides = controller.side_questions.asides
        session = getattr(runtime, "session", None)
        holder = (
            getattr(controller, "_saved_session", None)
            if session is None
            and (controller.startup_pending or controller.startup_error is not None)
            else session
        )
        return {
            "id": self.entry.id,
            "session_id": self.entry.session_id,
            "workspace": self.entry.workspace,
            "model": controller.model or self.entry.model,
            "effort": controller.current_effort(),
            "state": self.entry.state,
            "title": self.entry.title,
            "last_prompt": self.entry.last_prompt,
            "turns": self.entry.turns,
            "outcome": self.entry.outcome,
            "attached": len(self.terminals()),
            "unseen": self.entry.unseen,
            "held": self.entry.held,
            "busy_with": self.busy_with(),
            "fork_draft": getattr(holder, "fork_draft", "") or "",
            "startup_pending": controller.startup_pending,
            "startup_error": (
                error_message(controller.startup_error) if controller.startup_error else ""
            ),
            "activity": {
                "busy": self.activity.busy,
                "status": self.activity.status,
                "queued": self.activity.queued,
                "queued_prompts": list(self.activity.queued_prompts),
                "prompt": self.activity.prompt,
                "prompt_state": self.activity.prompt_state,
                "turn_outcome": self.activity.turn_outcome,
                "failed_auth_provider": self.activity.failed_auth_provider,
                "job_count": self.activity.job_count,
            },
            "plan": plan,
            "jobs": jobs,
            "asides": {
                "total": len(asides.items),
                "running": asides.running + self._host_asides,
                "unread": asides.unread,
                "recent": [
                    {
                        "id": aside.id,
                        "question": aside.question,
                        "status": aside.status,
                        "read": aside.read,
                    }
                    for aside in asides.items[-5:]
                ],
            },
        }

    async def ask_aside(self, question: str, model: str = "") -> dict:
        """Answer `question` beside this conversation without recording an aside."""
        from pcode.aside import ASIDE_TIMEOUT_SECONDS, SideTarget, retire_reply, split_effort

        cleaned = question.strip()
        if not cleaned:
            raise ValueError("Provide a non-empty question.")
        controller = self.controller
        self._host_asides += 1
        try:
            async with asyncio.timeout(ASIDE_TIMEOUT_SECONDS):
                if controller.startup_pending:
                    await controller.holds.until_free(HoldKind.STARTUP)
                if controller.startup_error is not None:
                    raise RuntimeError(
                        f"Agent startup failed: {error_message(controller.startup_error)}"
                    )
                runtime = controller.runtime
                if getattr(runtime, "aside", None) is None:
                    raise RuntimeError("This session host cannot answer side questions.")
                self.active_at = time.monotonic()
                chosen_model = model.strip()
                target = SideTarget()
                if chosen_model:
                    name, effort = split_effort(chosen_model)
                    target = controller.session_model.qualified(SideTarget(name, effort))
                    controller.effort.check(target)
                options = await controller.session_model.target_options(target)
                reply = await runtime.aside(cleaned, headless=True, **options)
                try:
                    answer = reply.answer
                finally:
                    retire_reply(reply)
        finally:
            self._host_asides -= 1
        self.active_at = time.monotonic()
        return {
            "host_id": self.entry.id,
            "session_id": self.entry.session_id,
            "state": self.entry.state,
            "model": chosen_model or controller.model or self.entry.model,
            "answer": answer,
        }

    def touch(self, client: _Client) -> None:
        self._latest = client
        self.active_at = time.monotonic()

    def terminals(self) -> list[_Client]:
        """The attached clients with an editor, in attach order: not headless callers."""
        return [client for client in self.clients.values() if not client.headless]

    def sync_watched(self) -> None:
        """Stream every delta while a terminal shows the session; merge them otherwise.

        With no terminal at all, a transcript observer still counts as watching.
        """
        terminals = self.terminals()
        if terminals:
            watched = any(client.visible for client in terminals)
        else:
            watched = bool(self.transcript_observers)
        self.watch.watched = watched

    def latest_client(self) -> _Client | None:
        """The terminal last used, for what goes to one terminal; never a headless caller."""
        latest = self._latest
        if latest is not None and self.clients.get(latest.number) is latest and not latest.headless:
            return latest
        # Attach order: the newest terminal that has an editor.
        return next(reversed(self.terminals()), None)

    def sender(self, tag) -> tuple[_Client | None, object]:
        """The terminal a command came from, and the tag it gave it."""
        if isinstance(tag, (list, tuple)) and len(tag) == 2:
            return self.clients.get(tag[0]), tag[1]
        return self.latest_client(), None

    def run_for(self, tag) -> _Run | None:
        # Only `run` tags are strings: a terminal's own tag may not even be hashable.
        if isinstance(tag, tuple) and len(tag) == 2 and isinstance(tag[1], str):
            return self.runs.get(tag)
        return None

    def run_began(self, tag) -> None:
        """A `run` command is being handled: note the background work already going."""
        if (run := self.run_for(tag)) is not None:
            run.work = (self.controller.compact_task, self.controller.mcp_servers.task)

    # Showing

    def emit(self, method: str, args: tuple, kwargs: dict) -> None:
        """Send a view call to every terminal and keep it for the ones that attach later."""
        if method in RESETS:
            self.reset_buffer()
        if method == "conversation_reset":
            self._observer_metadata = {}
            self.update(session_id="", forked_from="", title="", last_prompt="", outcome="")
            if self.entry.conductor:
                from pcode.conductor_start import record_conductor_reset

                record_conductor_reset(
                    self.entry.profile_id,
                    workspace=Path(self.entry.workspace) if self.entry.workspace else None,
                )
            self.own_jobs()
        first = mirror_first(method, args)
        peers = []
        for client in list(self.clients.values()):
            if not client.wants(method):
                continue
            if first:
                client.flush_mirror()
            sent_kwargs = client_kwargs(method, kwargs, prompt_source=client.prompt_source)
            if sent_kwargs is kwargs:
                peers.append(client.peer)
            else:  # Only prompt calls need per-client compatibility filtering.
                client.peer.notify(method, *args, **sent_kwargs)
        if method in TRANSCRIPT_OBSERVER_CALLS and method not in REPLAYS:
            peers.extend(self.transcript_observers)
        broadcast(peers, method, *args, **kwargs)
        if method in REPLAYS:
            # After `reset_buffer`, so this is everything shown until now.
            self._replay_to_observers(method)
        if method == "conversation_reset":
            self.push_plan([])  # The runtime's reset dropped the plan with the rest.
        elif method in REPLAYS:
            self.refresh_plan()  # A branch or resumed conversation has its own plan.
        if method in RESETS or method in UNBUFFERED:
            return
        self._buffer(method, args, kwargs)

    def push_plan(self, items: list[dict]) -> None:
        """Send the plan to terminals and transcript observers, if it changed."""
        if items == self.plan:
            return
        self.plan = list(items)
        self.emit("plan_changed", (self.plan,), {})

    def refresh_plan(self) -> None:
        """Re-read the plan store soon, after something that may have replaced it."""
        if self.stopped.is_set():
            return
        if self._plan_read is not None and not self._plan_read.done():
            self._plan_stale = True  # The pending read goes again once it finishes.
            return
        self._plan_read = asyncio.get_running_loop().create_task(self._read_plan())

    async def _read_plan(self) -> None:
        while True:
            self._plan_stale = False
            store = getattr(self.controller.runtime, "plan_store", None)
            if store is not None:
                items = await store.get_items()
                self.push_plan([item.model_dump(mode="json") for item in items])
            if not self._plan_stale or self.stopped.is_set():
                return

    def session_context(self, state: dict) -> dict:
        """What the session started with, for Pcode.app's session pane (`session_context`).

        Sandbox and MCP servers come from `state` (a `session_state`), the rest
        from the last `refresh_session_context`. Until its first read is done,
        `worktree` is None: saying no would have the app offer one to a session
        that has it.
        """
        sandbox = state.get("sandbox")
        servers = (state.get("mcp") or {}).get("servers") or []
        found = self._context_found
        return {
            "instruction_files": list(found.get("instruction_files") or []),
            "skills": list(found.get("skills") or []),
            "mcp_servers": [
                # A server that failed to connect stays enabled, with an error.
                {"name": server["name"], "enabled": server["enabled"] and not server["error"]}
                for server in servers
            ],
            "sandbox": ("on" if sandbox["enabled"] else "off") if sandbox else "",
            "branch": found.get("branch") or "",
            "worktree": found.get("worktree"),
        }

    def push_session_context(self, state: dict) -> None:
        """Send transcript observers the session context, if it changed."""
        context = self.session_context(state)
        if context != self._observer_context:
            self._observer_context = context
            for peer in list(self.transcript_observers):
                peer.notify("session_context", context)

    def refresh_session_context(self) -> None:
        """Re-read the instruction files, skills and git branch soon, off the event loop.

        At session start, after a turn, and when the runtime or workspace changes:
        `push_state` runs far too often to walk the disk or run git.
        """
        if self.stopped.is_set():
            return
        if self._context_read is not None and not self._context_read.done():
            self._context_stale = True  # The pending read goes again once it finishes.
            return
        self._context_read = asyncio.get_running_loop().create_task(self._read_session_context())

    @staticmethod
    def _find_session_context(runtime, workspace: Path) -> dict:
        """The slow half of the session context; runs in a worker thread."""
        from pcode import worktree
        from pcode.skills import discover_skills

        # Only a live runtime loads instruction files; the preview has none.
        paths = getattr(runtime, "instruction_paths", None)
        branch, linked = worktree.location(workspace)
        return {
            "instruction_files": paths() if paths is not None else [],
            "skills": [skill.name for skill in discover_skills(workspace)],
            "branch": branch,
            "worktree": linked,
        }

    async def _read_session_context(self) -> None:
        while True:
            self._context_stale = False
            controller = self.controller
            try:
                found = await asyncio.to_thread(
                    self._find_session_context, controller.runtime, controller.workspace
                )
            except Exception as error:  # noqa: BLE001 - shown in a side pane only.
                print(f"session context unavailable: {error}", file=sys.stderr, flush=True)
            else:
                if self.stopped.is_set():
                    return
                self._context_found = found
                self.push_session_context(self._state)
            if not self._context_stale or self.stopped.is_set():
                return

    @property
    def buffer(self) -> list[tuple[str, tuple, dict]]:
        """Materialize the last run of deltas only on catch-up or at a boundary."""
        if self._fragments:
            method, (first,), kwargs = self._calls[-1]
            merged = replace(first, text="".join(self._fragments))
            self._calls[-1] = (method, (merged,), kwargs)
            self._fragments.clear()
        return self._calls

    def _buffer(self, method: str, args: tuple, kwargs: dict) -> None:
        previous = self._calls[-1] if self._calls else None
        if method == "turn_event" and previous is not None and previous[0] == "turn_event":
            event, before = args[0], previous[1][0]
            if (
                type(event) is type(before)
                and isinstance(event, DELTA_EVENTS)
                # Text for the user stays apart from text a blank part left open.
                and getattr(event, "phase", "") == getattr(before, "phase", "")
            ) or (
                type(event) is ChildText
                and type(before) is ChildText
                and not event.start
                and event.call_id == before.call_id
                and event.thinking == before.thinking
            ):
                if not self._fragments:
                    self._fragments.append(before.text)
                self._fragments.append(event.text)
                return
            if isinstance(event, SNAPSHOT_EVENTS):
                # Commands running side by side take turns, each replacing its own last one.
                for index in range(len(self._calls) - 1, -1, -1):
                    earlier_method, earlier_args, _ = self._calls[index]
                    if earlier_method != "turn_event" or not isinstance(
                        earlier_args[0], SNAPSHOT_EVENTS
                    ):
                        break
                    earlier = earlier_args[0]
                    if type(event) is type(earlier) and event.call_id == earlier.call_id:
                        self._calls[index] = (method, args, kwargs)
                        return
        self.buffer.append((method, args, kwargs))

    def reset_buffer(self) -> None:
        """The journal now holds everything shown so far; start the buffer again."""
        session = getattr(self.controller.runtime, "session", None)
        self.settled_end = session.journal_size() if session is not None else None
        self._calls = []
        self._fragments.clear()

    def aside_state(self, aside) -> dict:
        """A side question as a terminal needs it: everything but the reply it continues from."""
        return {
            "id": aside.id,
            "question": aside.question,
            "model": aside.model,
            "label": aside.label,
            "effort": aside.effort,
            "status": aside.status,
            "answer": aside.answer,
            "activity": aside.activity,
            "error": aside.error,
            # Monotonic clock readings, which are system-wide: comparable in the terminal.
            "started": aside.started,
            "finished": aside.finished,
            "thread": aside.thread,
            "conversation": aside.conversation,
            "base": aside.base,
            "bridged": aside.bridged,
            "steers": list(aside.steers),
            "queued": list(aside.queued),
            # Whether it can be followed up: a reply held here, or a saved node.
            "replied": aside.continuable,
            # Whether another session can read it in `conversation`'s journal.
            "recorded": aside.recorded,
            "read": aside.read,
        }

    def emit_aside(self, aside) -> None:
        for client in list(self.clients.values()):
            client.peer.notify("aside_changed", self.aside_state(aside))
        if self.observers:
            self._observed[aside.id] = aside
            if self._observe_flush is None:
                self._observe_flush = asyncio.get_running_loop().call_later(
                    OBSERVER_INTERVAL, self._notify_observers
                )

    def push_state(self) -> None:
        """Send the session state if it changed since the last one sent."""
        state = self.controller.session_state()
        if state != self._state:
            self._state = state
            for client in list(self.clients.values()):
                # A new journal (`/new`, `/resume`) is copied before the state names it.
                client.flush_mirror()
                client.peer.notify("session_state", state)
        metadata = {
            "model": state.get("model") or "",
            "rate_limit_fallback_from": state.get("rate_limit_fallback_from") or "",
            "team": state.get("team"),
            "auto": state.get("auto"),
            "effort": state.get("effort") or "",
            "context": (state.get("context") or "").removeprefix(" · "),
        }
        if metadata != self._observer_metadata:
            self._observer_metadata = metadata
            for peer in list(self.transcript_observers):
                peer.notify("session_metadata", metadata)
        self.push_session_context(state)
        session = getattr(self.controller.runtime, "session", None)
        if session is not None and session.info.id != self.entry.session_id:
            # A /resume ages from the resumed session's last turn, not from now.
            self.update(
                session_id=session.info.id,
                forked_from=session.info.forked_from or "",
                updated=_activity_time(session.info.updated),
                touch=False,
            )
            if self.entry.conductor:
                from pcode.conductor_start import record_conductor_session

                record_conductor_session(
                    self.entry.profile_id,
                    session.info.id,
                    workspace=Path(self.entry.workspace) if self.entry.workspace else None,
                )
            forget_stopped(session.info.id, self.directory)
            self.own_jobs()
        # /attach lists the session by its name once it has one, not its first prompt.
        if (title := state.get("session_title")) and title != self.entry.title:
            self.update(title=title, touch=False)
        if (model := state.get("model") or "") != self.entry.model:
            self.update(model=model, touch=False)

    def own_jobs(self) -> None:
        """Tag the jobs this host launches with its session, and take back that session's.

        Jobs a /detach or an earlier host of this session left running are this
        conversation's, not adopted strangers: they keep the host up and wake it.
        """
        jobs = getattr(self.controller.runtime, "jobs", None)
        (job_registry() if jobs is None else jobs).session = self.entry.session_id
        self.publish_commands()

    # The entry other terminals read

    def update(self, *, touch: bool = True, **changes) -> None:
        for key, value in changes.items():
            setattr(self.entry, key, value)
        write_entry(self.entry, self.directory, touch=touch)

    def _activity_changed(self, changes: dict) -> None:
        self.emit("state", (changes,), {})
        if "job_count" in changes:
            self.publish_commands()
        if "status" in changes:
            self.quiet.restart()

    def _quiet_limit(self) -> float | None:
        # Waiting on the user is its own state, however long they take.
        return None if self._user_wait_count else quiet_after(self.activity.status)

    def _publish_quiet(self, since: float) -> None:
        if not self.stopped.is_set():
            self.update(quiet_since=since, touch=False)

    def publish_commands(self) -> None:
        """Publish how many of the session's own commands run, for lists of sessions."""
        jobs = getattr(self.controller.runtime, "jobs", None)
        # Not an adopted job, nor one from before a `/new` or `/resume` here.
        sid = self.entry.session_id
        own = 0
        if jobs is not None:
            own = sum(not job.adopted and job.session in ("", sid) for job in jobs.running())
        # The footer leaves out quick foreground waits; so does this.
        count = min(own, self.activity.job_count)
        if count != self.entry.running_commands and not self.stopped.is_set():
            self.update(running_commands=count, touch=False)

    @contextlib.contextmanager
    def awaiting_user(self):
        """Publish `waiting_for_user` in `HostEntry` while a prompt blocks on user input."""
        self._user_wait_count += 1
        if self._user_wait_count == 1 and not self.entry.waiting_for_user:
            if not self.stopped.is_set():
                self.update(waiting_for_user=True, touch=False)
            else:
                self.entry.waiting_for_user = True
        self.quiet.restart()
        try:
            yield
        finally:
            self._user_wait_count = max(0, self._user_wait_count - 1)
            self.quiet.restart()
            if self._user_wait_count == 0 and self.entry.waiting_for_user:
                if not self.stopped.is_set():
                    self.update(waiting_for_user=False, touch=False)
                else:
                    self.entry.waiting_for_user = False

    def turn_began(self, prompt: str) -> None:
        self.reset_buffer()
        changes: dict[str, str] = {"state": "working"}
        if prompt:
            changes["last_prompt"] = prompt
            changes["title"] = self.entry.title or prompt_title(prompt)
        self.update(**changes)
        self.quiet.begin()
        profile = remote_profile.active()
        if profile is not None:
            remote_profile.BUDGET.start()
            if profile.turn_minutes:
                self._turn_clock = asyncio.get_running_loop().call_later(
                    profile.turn_minutes * 60, self.turn_expired
                )

    def turn_expired(self) -> None:
        """The remote profile's wall clock ran out: stop the turn and say why."""
        self._turn_clock = None
        controller = self.controller
        if not controller.turns.running:
            return
        self.view.warning(remote_profile.BUDGET.expire())
        controller.stop_turn()

    def turn_finished(self) -> None:
        self.quiet.end()
        if self._turn_clock is not None:
            self._turn_clock.cancel()
            self._turn_clock = None
        outcome = {"done": "done", "failed": "failed", "cancelled": "cancelled"}.get(
            self.activity.prompt_state, "done"
        )
        if outcome == "cancelled":
            runtime = self.controller.runtime
            session = getattr(runtime, "session", None)
            if getattr(runtime, "last_turn_interrupted", False) or (
                session is not None and session.info.status == "interrupted"
            ):
                outcome = "interrupted"
        if outcome == "done":
            self.retrying = False
        self.active_at = time.monotonic()
        self.push_state()
        # The turn may have switched branches, or been the first to load instructions.
        self.refresh_session_context()
        self.update(
            state="idle",
            outcome=outcome,
            turns=self.entry.turns + 1,
            # A headless `--attach -p` caller printed the reply, so it was seen.
            unseen=not self.clients,
        )

    # Stopping

    def idle(self) -> bool:
        """Nothing would be lost by stopping: no terminal, no work, no running job."""
        return not self.clients and not self.connections and not self.busy_with()

    def busy_with(self) -> str:
        """What stopping now would interrupt, terminals aside; "" for nothing."""
        controller = self.controller
        jobs = getattr(controller.runtime, "jobs", None)
        work = (
            (self.busy, "a turn or command is running"),
            (controller.holds.held(HoldKind.COMMAND, HoldKind.BRANCH), "a command is running"),
            # A job outlives its host, but its finish would wake nobody. Not one
            # adopted from an exited pcode: it never wakes this session, and
            # stopping leaves it for the next pcode to adopt. Counting it let a
            # daemon some other session started keep a host up for days.
            (
                jobs is not None and any(not job.adopted for job in jobs.running()),
                "a background command is running",
            ),
            (controller.startup_pending, "it is starting up"),
            (
                getattr(controller.runtime, "has_provider_wake", lambda: False)(),
                "the model is continuing background work",
            ),
            (
                getattr(controller.runtime, "has_provider_work", lambda: False)(),
                "the model has background work running",
            ),
            (
                controller.side_questions.asides.running or self._host_asides,
                "a side question is running",
            ),
            # A thread brought into the conversation from it would be lost.
            (self.view.viewers, "a side-answer viewer is open"),
            # A title asked for beside the first turn, or a name /rename asked for, would be lost.
            (controller.names.naming(), "it is naming the session"),
        )
        return next((reason for busy, reason in work if busy), "")

    def stop_if_idle(self, require_detached: bool = False, keep_worktree: bool = False) -> str:
        """Stop as an idle host stops itself; else say what it is busy with.

        When `require_detached` is True, attached terminals also refuse the stop.
        When `keep_worktree` is True, the session's worktree is left untouched.
        Checked and stopped with no await in between, so nothing starts in the gap.
        """
        if require_detached and (attached := len(self.terminals())):
            return f"{attached} terminal(s) attached"
        if reason := self.busy_with():
            return reason
        if keep_worktree:
            self.keep_worktree = True
        self.idle_stopped = True
        self.asked_to_stop = True
        self.stop()
        return ""

    def restart(self, interrupt: bool = False) -> dict:
        """Stop, leaving a successor to resume this session on the pcode installed now.

        `main` starts the successor once this host has let go of the session,
        from this process, so it keeps this host's environment and remote
        profile rather than those of whoever asked. Attached terminals do not
        stop it; work in progress does. Checked and stopped with no await in
        between, so nothing starts in the gap.

        With `interrupt`, work in progress does not stop it either, short of
        a host still starting up: a running turn stops at its checkpoint and
        the successor continues it, ahead of the messages queued behind it,
        which carry over (`hand_over`). Compaction finishes first; side
        questions stop. Background commands outlive any host, and the
        successor takes them back as this session's.
        """
        reason = self.busy_with()
        if self.successor is not None:
            return {"id": self.successor}  # Asked twice: already on its way.
        if reason and (not interrupt or self.controller.startup_pending):
            return {"skipped": reason}
        if not self.entry.session_id:
            return {"skipped": NOTHING_TO_RESUME}
        self.successor = new_host_id()
        # The successor resumes in this worktree.
        self.keep_worktree = True
        if reason:
            self._handing_over = asyncio.create_task(self.hand_over())
        else:
            self.stop()
        return {"id": self.successor}

    async def hand_over(self) -> None:
        """Stop mid-turn for a restart, leaving the successor what it needs to carry on."""
        controller = self.controller
        print(f"restarting mid-work as {self.successor}", file=sys.stderr, flush=True)
        try:
            interrupted = await controller.settle_for_handoff()
            typed = controller.queue.take_typed()
            # A command is its sender's, and that terminal goes with this host:
            # the successor names them rather than running them for nobody.
            commands = [text for text, mode in typed if mode == COMMAND_MODE]
            messages = [(text, mode) for text, mode in typed if mode != COMMAND_MODE]
            self.carry = {"continue": interrupted, "messages": messages, "commands": commands}
            if self.retrying:
                self.carry["retrying"] = True
        finally:
            self.stop()

    def continue_when_ready(self) -> None:
        """`/continue` the interrupted turn now, or as `boot` finishes if it is still starting."""
        if self.controller.startup_pending:
            self.carried = {**(self.carried or {}), "continue": True}
        else:
            self.take_over({"continue": True})

    def drop_carried(self) -> None:
        """Ctrl+C while still starting: the turn and queue handed over are not carried on."""
        if self.carried is None:
            return
        if count := len(self.carried.get("messages") or ()):
            self.view.note(f"Cleared {count} queued message(s).")
        # Never run either way, and still to be named.
        self.carried = {"commands": self.carried.get("commands")}

    def take_over(self, carry: dict) -> None:
        """Carry on from the host this one replaced mid-turn: its turn first, then its queue."""
        controller = self.controller
        self.retrying = bool(carry.get("retrying"))
        messages = [tuple(message) for message in carry.get("messages") or ()]
        if commands := carry.get("commands"):
            controller.view.warning(
                "Not run, as the host restarted before them; send again if still wanted: "
                + ", ".join(commands)
            )
        if controller.startup_error is not None:
            if messages:
                controller.view.warning(
                    "Not sent, as the agent did not start: "
                    + " · ".join(text for text, _mode in messages)
                )
            return
        # Typed before anything a terminal sent while this host started.
        for text, mode in reversed(messages):
            controller.queue.put(text, mode, first=True)
        controller.refresh_busy()
        if carry.get("continue"):
            controller.continue_interrupted(failed=self.retrying)

    async def stop_when_idle(
        self, minutes: float, *, every: float = 2.0, grace: float = IDLE_GRACE_SECONDS
    ) -> None:
        """Stop once idle for `minutes`, or for `grace` seconds when `minutes` is 0.

        Polled rather than told: jobs and side questions end without a hook,
        and reading this state every couple of seconds costs nothing. The
        journal keeps the conversation, and a result nobody saw stays listed
        in /attach (`remember_stopped`).
        """
        limit = minutes * 60 if minutes else grace
        while not self.stopped.is_set():
            await asyncio.sleep(every)
            self.held_by("" if self.clients or self.connections else self.busy_with())
            if not self.idle():
                self.active_at = time.monotonic()
            elif time.monotonic() - self.active_at >= limit:
                if self.entry.conductor and self.controller.startup_error is None:
                    from pcode.coordination import has_open_requests

                    if await asyncio.to_thread(has_open_requests, self.entry.profile_id):
                        self.active_at = time.monotonic()
                        continue
                    # A client or request may have arrived during the database read.
                    if not self.idle() or time.monotonic() - self.active_at < limit:
                        continue
                print(f"idle for {limit:g} s; stopping", file=sys.stderr, flush=True)
                self.idle_stopped = True
                self.stop()
                return

    def release(self) -> None:
        """Stop once nobody is attached and nothing runs, leaving the session as it is.

        Pcode.app hibernates a pane it is not showing to save memory, and still
        lists the session as open: so unlike an idle stop, the session is
        neither deleted nor repointed, and only an untouched worktree is
        removed (waking recreates it; see `leave_worktree(hibernate=True)`).
        It waits out the pane's own terminal letting go and any work,
        whatever `session_host_idle_minutes` says. A terminal attaching
        meanwhile (the pane reopened) calls it off.
        """
        if self._release is not None and not self._release.done():
            return
        self.hibernating = True
        self._release = asyncio.create_task(self._stop_when_released(set(self.clients)))

    def cancel_release(self) -> None:
        """Call off a pending `release`, as a terminal attaching would."""
        if self._release is None or self._release.done():
            return
        self._release.cancel()
        self.hibernating = False
        print("release called off by Pcode.app", file=sys.stderr, flush=True)

    async def _stop_when_released(self, attached: set[int], every: float = 0.25) -> None:
        # The pane's terminal is on its way out as this arrives; anyone else is new.
        while not self.stopped.is_set():
            if set(self.clients) - attached:
                self.hibernating = False
                print("release called off: a terminal attached", file=sys.stderr, flush=True)
                return
            if self.idle():
                print("released by Pcode.app; stopping", file=sys.stderr, flush=True)
                self.idle_stopped = True
                self.stop()
                return
            await asyncio.sleep(every)

    def held_by(self, reason: str) -> None:
        """Publish what keeps a host with no terminal from stopping, when it changes.

        A host nobody is attached to is invisible otherwise: /attach shows the
        reason on its row, and the log keeps when it started and ended.
        """
        if reason == self.entry.held:
            return
        note = f"not stopping: {reason}" if reason else "nothing holds it now"
        print(note, file=sys.stderr, flush=True)
        self.entry.held = reason
        # Not activity: /attach ages and orders hosts by `updated`.
        write_entry(self.entry, self.directory, touch=False)

    def stop(self) -> None:
        # At once, not in close(): a prompt an attached terminal sends before
        # then would otherwise start a turn only for close() to cancel it.
        self.controller.running = False
        self.stopped.set()

    async def close(self) -> None:
        controller = self.controller
        controller.running = False
        # Terminals hear that the host is going, not the teardown after it
        # (a "Run cancelled" for a host stopped while idle).
        clients, self.clients = list(self.clients.values()), {}
        for client in clients:
            # Older terminals ignore the arguments; newer ones point at the successor.
            client.peer.notify("host_closed", self.successor, self.asked_to_stop)
            client.peer.close()
        if self._observe_flush is not None:
            self._observe_flush.cancel()
            self._notify_observers()
        for peer in list(self.observers):
            peer.notify("host_closed")
            peer.close()
        for peer in list(self.transcript_observers):
            peer.notify("host_closed")
            peer.close()
        controller.cancel_all()
        viewers = list(self.view.viewers)
        reads = [task for task in (self._plan_read, self._context_read) if task is not None]
        for task in (*self.tasks, *viewers, *reads):
            task.cancel()
        await asyncio.gather(
            *self.tasks, *viewers, *reads, *controller.tasks(), return_exceptions=True
        )
        await controller.side_questions.asides.close()
        # Stopping them settled them: their journal entries go in before the session closes.
        await controller.side_questions.records_settled()
        await controller.names.stop_naming()
        if self.server is not None:
            self.server.close()
        if controller.extensions is not None:
            await controller.extensions.close()
        remove_entry(self.entry.id, self.directory)
        if (
            self.idle_stopped
            and self.entry.unseen
            and self.successor is None
            and not self.entry.conductor
        ):
            # After the entry goes, so /attach never sees both. Only a saved
            # session has an ID, so only one /resume could reopen.
            remember_stopped(self.entry, self.directory)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Run one pcode conversation headless.")
    parser.add_argument("--id", required=True)
    parser.add_argument("--model", default="")
    # Per-session effort override (e.g. from Conductor `start_session`); never persisted to prefs.
    parser.add_argument("--effort", default="")
    parser.add_argument("--workspace", type=Path, required=True)
    parser.add_argument("--resume")
    parser.add_argument("--fork", action="store_true")
    parser.add_argument("--fork-turn")
    # A prompt follows the fork: a turn the original is running stays its tip.
    parser.add_argument("--fork-keep-turn", action="store_true")
    parser.add_argument("--session-dir", type=Path)
    parser.add_argument("--no-save", action="store_true")
    parser.add_argument("--worktree", nargs="?", const=True)
    parser.add_argument("--no-worktree", action="store_true")
    # The ID the sessions of one model comparison share; makes this one read-only.
    parser.add_argument("--comparison")
    parser.add_argument("--sandbox", action="store_true")
    parser.add_argument("--no-sandbox", action="store_true")
    # JSON from `RemoteProfile.to_json`: an unattended host's fixed limits.
    parser.add_argument("--remote-profile")
    # A file `spawn_host(carry=...)` wrote: a turn to continue and messages to
    # queue, from the process this host replaces mid-turn. Read once and removed.
    parser.add_argument("--carry", type=Path)
    # Local task ID claimed by the starter (`pcode --task ID`); bound once the
    # session is created, and released if the host exits before creating one.
    parser.add_argument("--task")
    # Global Conductor host (file/shell tools for investigation; workspace control RPCs).
    parser.add_argument("--conductor", action="store_true")
    # Explicit account profile ID for a Conductor host; overrides `conductor_profile` preference.
    parser.add_argument("--conductor-profile", default="")
    return parser


def _activity_time(stamp: str) -> float:
    """A session's ISO `updated` as epoch seconds, or now if it doesn't parse."""
    try:
        return datetime.fromisoformat(stamp).timestamp()
    except TypeError, ValueError:
        return time.time()


def _saved_title(info, root: Path) -> str:
    """A resumed session's host title: its name or title, else its first prompt, shortened."""
    from pcode.sessions import first_prompt

    if info.name or info.title:
        return info.name or info.title
    prompt = first_prompt(info, root)
    # "(No prompt yet)" and "(Prompt unavailable)" are placeholders, not titles.
    return "" if prompt.startswith("(") else prompt_title(prompt)


def read_carry(path: Path | None) -> dict | None:
    """The hand-over `--carry` names, removing the file; None without one (or unreadable)."""
    if path is None:
        return None
    try:
        carry = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        print(f"could not read the hand-over {path}: {error}", file=sys.stderr, flush=True)
        return None
    finally:
        path.unlink(missing_ok=True)
    return carry if isinstance(carry, dict) else None


def remote_resume_workspace(info, workspace: Path, profile) -> Path:
    """Where a remote session resumes: its own worktree, else a fresh one.

    A local resume whose worktree is gone for good falls back to the project
    checkout. An unattended one must never work there, so it gets a new worktree.
    """
    from pcode.app import _enter_worktree
    from pcode.worktree_recovery import wait_for_removal

    if wait_for_removal(Path(info.workspace)):
        return Path(info.workspace).resolve()
    print(f"workspace: {info.workspace} is gone; continuing in a new worktree", file=sys.stderr)
    created, _ = _enter_worktree(workspace, True, always=True, base=profile.base, owner=info.id)
    return created.resolve()


def fork_worktree(saved, workspace: Path) -> Path:
    """A forked session's own worktree, started from the commit its original is on.

    Named after the copy's ID, as any session worktree is, so `pcode -c PREFIX`
    finds it. Outside git there is nothing to branch, so the copy shares the
    original's directory as `--fork` always has.
    """
    from pcode import worktree
    from pcode.app import _enter_worktree

    base = worktree.head_commit(workspace)
    if base is None:
        return workspace
    created, _ = _enter_worktree(
        workspace, saved.info.id[:8], always=True, base=base, owner=saved.info.id
    )
    created = created.resolve()
    saved.info.workspace = str(created)
    # Its own work starts here: /diffs and tidying on exit measure from it.
    saved.info.start_commit = base
    try:
        saved.save_info(touch=False)
    except BaseException:
        linked = worktree.describe(created)
        if linked is not None:
            worktree.remove(linked, force=True)
            worktree.delete_branch(linked, force=True)
        raise
    return created


def plan_startup(controller: SessionController, model: str | None, saved) -> None:
    """What `SessionHost.boot` builds: the model's runtime, or a preview until /model."""
    controller.session_model.start_on(model, saved.info if saved is not None else None)
    controller._saved_session = saved
    controller.resuming = saved is not None
    controller._needs_runtime = bool(model)
    controller.startup_pending = bool(model)
    if saved is not None and not model:
        # Nothing to restore it with: /model builds the agent and restores it
        # then, the same recovery as after a failed launch.
        from pcode.sessions import SessionError

        controller.startup_error = SessionError(
            "This session has no model to resume with: pick one with /model."
        )


def move_into(workspace: Path) -> None:
    """Make `workspace` this process's directory, as well as the session's.

    `spawn_host` starts a host in the caller's directory, which can be another
    session's worktree. Once that session removes it, a host left there fails
    every `getcwd()`, and with it anything that asks (sub-agents, tool display).
    """
    with contextlib.suppress(OSError):
        os.chdir(workspace)
        os.environ["PWD"] = str(workspace)  # getcwd is right; an inherited PWD is not


async def _serve(args: argparse.Namespace) -> dict | None:
    """Run the host until it stops; `spawn_host` arguments for its successor, if any."""
    from pcode.app import _enter_worktree, _resume_workspace
    from pcode.host_protocol import host_idle_minutes
    from pcode.preferences import (
        load_preferences,
        set_project_root,
        thinking_mode_preference,
    )
    from pcode.project_trust import prompt_trust
    from pcode.sessions import SavedSession
    from pcode.worktree import leave_worktree

    os.environ.setdefault("PYDANTIC_AI_NO_BANNER", "1")
    profile = (
        remote_profile.RemoteProfile.from_json(args.remote_profile) if args.remote_profile else None
    )
    # Before anything reads it: extensions, the sandbox policy, the agent.
    remote_profile.activate(profile)
    if profile is None:
        from pcode import sandbox

        if args.sandbox:
            sandbox.set_session_enabled(True)
        elif args.no_sandbox:
            sandbox.set_session_enabled(False)
    conductor_mode = bool(getattr(args, "conductor", False))
    active_profile_id = ""
    if conductor_mode:
        from pcode.conductor_tools import conductor_state_dir
        from pcode.profiles import DEFAULT_PROFILE_ID, apply_profile_env

        explicit_profile = (getattr(args, "conductor_profile", "") or "").strip()
        chosen_profile = (
            explicit_profile or (load_preferences().get("conductor_profile") or "").strip()
        )
        resolved_profile = apply_profile_env(
            profile_id=chosen_profile or DEFAULT_PROFILE_ID,
            strict=bool(explicit_profile),
        )
        active_profile_id = resolved_profile.profile.id
        expected_workspace = conductor_state_dir(active_profile_id).resolve()
        if args.workspace:
            requested_ws = args.workspace.resolve()
            cond_root = conductor_state_dir().resolve()
            # If the caller passed another profile's Conductor directory (e.g. a stale `/restart`
            # after switching profiles), align to the active profile's Conductor workspace.
            if requested_ws == cond_root or cond_root in requested_ws.parents:
                workspace = expected_workspace
            else:
                workspace = requested_ws
        else:
            workspace = expected_workspace
        workspace.mkdir(mode=0o700, parents=True, exist_ok=True)
    else:
        workspace = args.workspace.resolve()
    task_project = workspace
    pending_task_id: str | None = None if conductor_mode else (getattr(args, "task", None) or None)
    entry = HostEntry(
        id=args.id,
        pid=os.getpid(),
        model=args.model,
        workspace=str(workspace),
        log=os.environ.get("PCODE_HOST_LOG", ""),
        code=code_fingerprint(),
        python=sys.executable,
        conductor=conductor_mode,
        profile_id=active_profile_id,
    )
    write_entry(entry)
    if not conductor_mode:
        set_project_root(workspace)
        from pcode.profiles import apply_profile_env

        # Apply the initial workspace's profile before worktree setup scripts run so
        # a host spawned from another profile does not leak the parent's env.
        apply_profile_env(workspace)
        # The terminal that started this host asked already; nobody is here to ask.
        prompt_trust(workspace, ask=None)
    saved = None
    session_id = None
    controller = None
    stop_during_setup = False

    def defer_stop(signum, frame) -> None:
        nonlocal stop_during_setup
        stop_during_setup = True

    try:
        if args.resume:
            if args.fork:
                # Its terminal may quit, or turn elsewhere, while the copy is made.
                signal.signal(signal.SIGTERM, defer_stop)
            saved = SavedSession.open(
                args.resume,
                args.session_dir,
                workspace,
                fork_if_open=True,
                fork=args.fork,
                fork_turn=args.fork_turn,
                fork_keep_turn=args.fork_keep_turn,
            )
            try:
                if conductor_mode and Path(saved.info.workspace).resolve() != workspace.resolve():
                    # Never resume a Conductor session belonging to another profile.
                    saved.abandon()
                    saved = None
                elif profile is not None:
                    workspace = remote_resume_workspace(saved.info, workspace, profile)
                else:
                    workspace = Path(_resume_workspace(saved.info, workspace)).resolve()
                    if args.fork and args.worktree:
                        workspace = fork_worktree(saved, workspace)
            except BaseException:
                if saved is not None:
                    saved.abandon()  # A copy made for this resume is removed, not left listed.
                raise
            if saved is not None:
                entry.session_id = saved.info.id
                entry.forked_from = saved.info.forked_from or ""
                entry.title = _saved_title(saved.info, saved.directory.parent)
                entry.updated = _activity_time(saved.info.updated)
                if conductor_mode:
                    from pcode.conductor_start import record_conductor_session

                    record_conductor_session(active_profile_id, saved.info.id, workspace=workspace)
        elif profile is not None:
            # Never the shared checkout, even from inside a linked worktree.
            workspace, session_id = _enter_worktree(
                workspace, args.worktree or True, always=True, base=profile.base
            )
            workspace = workspace.resolve()
        elif not conductor_mode and not args.no_worktree:
            worktree_req = args.worktree
            if worktree_req is None and pending_task_id:
                from pcode import worktree as _wt

                if _wt.can_branch(workspace):
                    worktree_req = True
            # A blank composer can replace its eager host while setup is running.
            # Defer SIGTERM until normal teardown can remove the claimed checkout.
            signal.signal(signal.SIGTERM, defer_stop)
            workspace, session_id = _enter_worktree(workspace, worktree_req)
            workspace = workspace.resolve()
        entry.workspace = str(workspace)
        move_into(workspace)
        if not conductor_mode:
            entry.profile_id = apply_profile_env(workspace).profile.id
        write_entry(entry, touch=saved is None)

        host = SessionHost(entry)
        # Every task started from here on (turns, workers) reads this host's state.
        current_watch.set(host.watch)
        host.sync_watched()
        host.carried = read_carry(args.carry)
        # An unattended session's worktree is left for its owner to inspect.
        host.keep_worktree = profile is not None or conductor_mode
        controller = host.controller
        controller.conductor_mode = conductor_mode
        # Before boot loads the extensions, whose instructions depend on it.
        controller.set_comparison(saved.info.comparison if saved is not None else args.comparison)
        plan_startup(controller, args.model or None, saved)
        controller.workspace = workspace
        controller.session_dir = saved.directory.parent if saved is not None else args.session_dir
        controller.save_sessions = not args.no_save
        controller._session_id = session_id
        controller.worktree_owner = session_id
        controller.task_id = pending_task_id
        # The host this one replaced hands over a started task's or session's effort.
        if host.carried is not None and (carried_effort := host.carried.pop("effort", None)):
            controller.effort.start_at(carried_effort)
        explicit_effort = (getattr(args, "effort", "") or "").strip().lower()
        from pcode.preferences import EFFORTS

        if explicit_effort in EFFORTS:
            controller.effort.start_at(explicit_effort)
        elif pending_task_id and not controller.effort.own:
            from pcode.tasks import TaskError, TaskStore

            with contextlib.suppress(OSError, TaskError):
                effort = TaskStore(task_project).get(pending_task_id).effort
                controller.effort.start_at(effort)
        controller.activity.thinking_mode = thinking_mode_preference()
        if not conductor_mode:
            controller.register_skills()
        await host.serve()
    except BaseException:
        if pending_task_id and (controller is None or controller.task_id == pending_task_id):
            from pcode.tasks import TaskError, TaskStore

            with contextlib.suppress(OSError, TaskError):
                TaskStore(task_project).release_claim(pending_task_id)
        raise
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(signum, host.stop)
    print(f"serving {host.socket}", file=sys.stderr, flush=True)
    watcher = None
    try:
        if stop_during_setup:
            return None
        # Before boot adopts what an earlier pcode left running.
        host.own_jobs()
        await host.boot()
        idle_minutes = host_idle_minutes(load_preferences())
        host.active_at = time.monotonic()  # A slow boot is not idle time.
        if idle_minutes is not None:
            watcher = asyncio.create_task(host.stop_when_idle(idle_minutes))
        await host.stopped.wait()
    finally:
        if watcher is not None:
            watcher.cancel()
        from pcode.claude_sdk import shutdown

        runtime = controller.runtime
        try:
            try:
                await host.close()
            finally:
                from pcode import antigravity

                try:
                    await shutdown()
                finally:
                    await antigravity.shutdown()
        finally:
            # Lets go of the session, which a successor is about to open.
            if runtime is not None and hasattr(runtime, "close"):
                runtime.close()
            elif saved is not None and stop_during_setup:
                saved.abandon()  # A copy nobody will use.
            elif saved is not None:
                saved.close()  # Startup failed before a runtime took it.
        # A stop that came after `restart` must not tidy away the successor's worktree.
        if not host.keep_worktree and host.successor is None:
            # Out of the worktree first, so removing it leaves no process inside.
            move_into(Path.home())
            # A terminal that asked to keep it tidies it itself, and can ask first.
            leave_worktree(
                controller.workspace,
                getattr(runtime, "session", None),
                ask=None,
                notify=lambda text: print(text, file=sys.stderr, flush=True),
                # Nobody chose to leave a session that stopped for being idle,
                # so its branch waits to be resumed rather than merged.
                merge=not host.idle_stopped,
                owner=session_id or entry.session_id or None,
                session_dir=controller.session_dir,
                hibernate=host.hibernating,
            )
        if controller.task_id:
            from pcode.tasks import TaskError, TaskStore

            with contextlib.suppress(OSError, TaskError):
                TaskStore(task_project).release_claim(controller.task_id)
    if host.successor is None:
        return None
    from pcode import sandbox

    return {
        "identity": host.successor,
        "model": controller.model,
        "workspace": controller.workspace,
        "resume": entry.session_id,
        "session_dir": controller.session_dir,
        "sandbox": None if profile is not None else sandbox.is_enabled(),
        "comparison": controller.comparison,
        "no_worktree": bool(conductor_mode or controller.comparison),
        "conductor": conductor_mode,
        "conductor_profile": active_profile_id if conductor_mode and active_profile_id else None,
        "profile": profile,
        "carry": (
            {**(host.carry or {}), "effort": restart_effort}
            if (restart_effort := controller.effort.restart_level)
            else host.carry
        ),
    }


def start_successor(successor: dict) -> None:
    """Start the host a `restart` asked for, now this one has let go of the session.

    Spawned from here, it inherits this host's environment (a remote profile's
    is scrubbed already) and its remote profile.
    """
    from pcode.remote import spawn_host, write_carry

    try:
        identity, _, log = spawn_host(**successor)
    except Exception as error:  # noqa: BLE001 - the log is the only reader.
        print(f"could not start the successor: {error_message(error)}", file=sys.stderr)
        if carry := successor.get("carry"):
            print(f"not carried on: {json.dumps(carry)}", file=sys.stderr, flush=True)
            # Left for whoever asked for the restart to report (`remote.undelivered`).
            with contextlib.suppress(OSError):
                write_carry(carry, successor["identity"], host_dir())
        return
    print(f"restarted as {identity} (log: {log})", file=sys.stderr, flush=True)


def _ignore_signal(signum, frame) -> None:
    """A signal a host neither acts on nor dies of."""


def main(argv: list[str] | None = None) -> None:
    import faulthandler

    from pcode import spare_host

    if (sys.argv[1:] if argv is None else argv) == [spare_host.SPARE_FLAG]:
        spare_host.serve()  # Returns once it has run the session it was handed, if any.
        return
    args = _parser().parse_args(argv)
    # `kill -USR1 PID` writes every thread's stack to the log, for a host that hangs.
    faulthandler.register(signal.SIGUSR1)
    # The terminal that started the host may close; the host outlives it.
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    # The terminal's "detach for an app restart" signal (dev/app-restart.md):
    # meant for terminals, and a host's default action would be to die. A
    # handler, not SIG_IGN, which the commands a host runs would inherit.
    signal.signal(signal.SIGUSR2, _ignore_signal)
    try:
        successor = asyncio.run(_serve(args), loop_factory=new_event_loop)
    except Exception as error:  # noqa: BLE001 - the log is the only reader.
        print(f"session host failed: {error_message(error)}", file=sys.stderr, flush=True)
        remove_entry(args.id)
        raise SystemExit(1) from error
    remove_entry(args.id)
    if successor is not None:
        start_successor(successor)


if __name__ == "__main__":
    main()
