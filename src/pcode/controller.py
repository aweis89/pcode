"""What runs a conversation: the `SessionController`, in the terminal's process or a host's.

By default the terminal runs one in-process; in a session host (`--host`, or
after `/detach`) the terminal only renders and attaches over the socket. See
dev/development.md#session-hosts.
"""

import asyncio
import inspect
import io
import logging
import re
import threading
import time
from collections.abc import Callable
from contextlib import aclosing, suppress
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import TYPE_CHECKING, Protocol, runtime_checkable
from uuid import uuid4

from pcode import agent_policy, claude_notices
from pcode.advisor import AdvisorChoice, saved_advisor
from pcode.advisor import adopt as adopt_advisor
from pcode.advisor import record as record_advisor
from pcode.aside import (
    EFFORT_MARK,
    MODEL_MARK,
    Aside,
    Asides,
    Bridge,
    SideReply,
    SideTarget,
    effort_fragment,
    model_fragment,
    model_labels,
    parse_models,
    prompt_target,
    summary_message,
)
from pcode.commands import Command, CommandRegistry
from pcode.error_report import error_message, workspace_gone
from pcode.jobs import OUTPUT_TAIL_BYTES, WATCHED_PREFIX, format_duration
from pcode.logins import Logins
from pcode.preferences import (
    EFFORTS,
    SETTINGS,
    THINKING_MODES,
    apply_effort,
    apply_thinking,
    canonical,
    effort_for,
    effort_setting,
    effort_unavailable,
    from_project,
    load_preferences,
    save_model_effort,
    save_preferences,
    subagent_models,
    supports_persistent,
)
from pcode.rpc import transportable
from pcode.runtime import CommandOutput, JobFinished, Message, RunStatus, TextDelta, ToolSummary
from pcode.shell_mode import execute, shell_command
from pcode.tool_display import command_text, job_verdict

if TYPE_CHECKING:
    from pcode.teams import Team

# What the terminal handles itself. A skill or extension command may not take
# one of these names (nor a session command's): built-ins win.
TERMINAL_COMMANDS = frozenset(
    {
        "/help",
        "/commands",
        "/config",
        "/bind",
        "/unbind",
        "/quit",
        "/exit",
        "/status",
        "/tools",
        "/diffs",
        "/links",
        "/copy",
        "/paste-image",
        "/tree",
        "/resume",
        "/todo",
        "/attach",
        "/switch",  # /attach's old name, kept as its alias
        "/fork",
        "/restart",
        "/stop",
        "/detach",
        "/show-activity",
        "/show-tasks",
        "/autohide-tasks",
        "/show-thinking",
        "/show-edits",
        "/show-commands",
        "/group-tools",
        "/expand-command",
        "/theme",
        "/syntax",
        "/theme-preview",
        "/redraw",
    }
)


# Foreground shell calls shorter than this already appear on the turn's status
# line and settle before a human can use `/jobs`; skip counting them in the
# footer `N jobs` badge so a quick command straddling the 1s poll never flashes.
FOREGROUND_JOB_COUNT_DELAY_SECONDS = 1.0


def _counts_as_active_job(registry, job) -> bool:
    if not job.running:
        return False
    if (
        job.waiting
        and not job.adopted
        and not registry.announceable(job)
        and job.elapsed < FOREGROUND_JOB_COUNT_DELAY_SECONDS
    ):
        return False
    return True


def background_prompt(text: str) -> str | None:
    """The PROMPT of `/new PROMPT`, which starts a session in a host beside this one.

    Bare `/new` resets this conversation, so it is the session's; with a prompt
    it starts a host, which only the terminal can do.
    """
    parts = text.strip().split(maxsplit=1)
    return parts[1] if len(parts) == 2 and parts[0] == "/new" else None


def bare_agents(text: str) -> bool:
    """Whether `text` is bare `/agents` (no arguments), which opens the terminal viewer.

    Bare `/agents` opens the terminal's live sub-agent browser; `/agents ...`
    with arguments runs in the session controller (status and policy overrides).
    """
    parts = text.strip().split(maxsplit=1)
    return len(parts) == 1 and parts[0] == "/agents"


def runs_in_terminal(text: str) -> bool:
    """Whether the terminal handles this command line itself, never the session."""
    name = text.strip().split(maxsplit=1)[0]
    return name in TERMINAL_COMMANDS or background_prompt(text) is not None or bare_agents(text)


# The tag of the `/detach` a terminal queues to move its session into a host
# once idle: the move carries typed commands to the host, never that one.
HANDOFF_TAG = object()

# Queue modes of a message the user typed for the model: one a move stopped
# before its turn was journaled goes back in the queue rather than being lost.
RESENT_MODES = frozenset({"queue", "steering", "interrupt"})

WORKTREE_ACTIONS = {
    "status": "Branch, mainline, and what is unmerged",
    "merge": "Merge the mainline into this branch, then fast-forward the mainline",
    "resolve": "Ask the model to resolve the conflicts a merge stopped on",
    "finish": "Merge, remove the worktree and its branch, and quit",
    "remove": "Delete the merged worktree; the branch stays",
    "list": "Every worktree of this repository",
    "clean": "Delete every other worktree with nothing uncommitted or unmerged",
}

AGENTS_ACTIONS = {
    "off": "Disable sub-agent delegation for this session",
    "auto": "Let the model delegate when useful (session override)",
    "prefer": "Prefer delegating implementation and exploration (session override)",
    "inherit": "Clear this session's usage override and inherit global settings",
    "model": "Show or set the worker model: same | inherit | MODEL [--save to pair with this lead]",
    "status": "Show effective sub-agent policy, pairing, and worker model",
}
AGENTS_USAGE = (
    "Usage: /agents [off | auto | prefer | inherit | model [same|inherit|MODEL] [--save] | status]"
)
AGENTS_MODEL_USAGE = "Usage: /agents model [same | inherit | MODEL] [--save]"


# The fields of `Activity` the session sets. Everything else in it is derived
# from the events the terminal renders (tools, workers, plan, previews).
SESSION_FIELDS = (
    "busy",
    "status",
    "queued",
    "queued_prompts",
    "queued_modes",
    "prompt",
    "prompt_state",
    "turn_outcome",
    "failed_auth_provider",
    "prompt_kind",
    "prompt_detail",
    "user_command",
    "job_count",
    "watched_job",
    "notice",
    "notice_expires",
)

# What a terminal attached to a host may call on its controller. Intents are
# sent without waiting; `query` names one of QUERIES and returns its value.
INTENTS = frozenset(
    {
        "submit",
        "command",
        "cancel",
        "set_thinking",
        "set_sandbox",
        "set_sandbox_default",
        "set_mcp_enabled",
        "set_mcp_default",
        "mcp_logout",
        "enable_all_mcp",
        "cancel_mcp",
        "set_browser_pane",
        "adjust_effort",
        "stop_jobs",
        "watch_job",
        "cancel_asides",
        "dismiss_auth_retry",
        "bind_task",
        "set_conductor_context",
    }
)
QUERIES = frozenset(
    {
        "session_overview",
        "follow_up_aside",
        "check_bridge",
        "keep_thread",
        "navigate_tree",
    }
)

# Poll interval and lifetime for auto-continuing a turn parked on expired
# Google Cloud ADC once fresh credentials land on disk.
AUTH_WATCH_POLL_SECONDS = 2.0
AUTH_WATCH_SETTLE_SECONDS = 0.5
AUTH_WATCH_MAX_SECONDS = 1800.0


def reauth_provider_for_error(error: BaseException, model_spec: str | None) -> str | None:
    """Return the `/login` target that can resolve `error`, or `None`."""
    from pcode.accounts import _is_mcp_error, parse_model_spec
    from pcode.auth import LoginError
    from pcode.claude_sdk import failure_hint
    from pcode.diagnostics import error_details
    from pcode.google_cloud_login import is_google_refresh_error
    from pcode.models import login_sources

    if _is_mcp_error(error):
        return None
    if is_google_refresh_error(error):
        return "google-cloud"
    hint = failure_hint(error)
    if hint and "/login claude" in hint:
        return "claude"
    sources = set(login_sources())
    parsed = parse_model_spec(model_spec) if model_spec else None

    def _spec_target() -> str | None:
        if parsed is None:
            return None
        if parsed.provider == "openai-codex" and parsed.profile and not parsed.is_wildcard:
            return f"openai-codex@{parsed.profile}"
        if parsed.provider in sources:
            return parsed.provider
        return None

    name = type(error).__name__
    if name == "CredentialsRefreshError" or (
        name == "UserError" and "Codex CLI credentials" in str(error)
    ):
        if (
            parsed is not None
            and parsed.provider == "openai-codex"
            and parsed.profile
            and not parsed.is_wildcard
        ):
            return f"openai-codex@{parsed.profile}"
        return "openai-codex"
    target = _spec_target()
    if target is None:
        return None
    if isinstance(error, LoginError):
        return target
    detail = error_details(error)
    while detail:
        if detail.get("status") == 401:
            return target
        dtype = detail.get("type", "")
        if dtype in {"AuthenticationError", "LoginError"} or (
            "Credential" in dtype or "Authentication" in dtype
        ):
            return target
        detail = detail.get("cause", detail.get("context", {}))
    return None


# Commands that change the conversation itself, refused while a turn runs or
# prompts wait (bar /compact and /continue sent while idle, which go first).
# /login is not among them: sent while working, it waits beside the turn.
IDLE_COMMANDS = frozenset(
    {"/continue", "/retry", "/new", "/delete", "/resume", "/logout", "/compact"}
)

# Commands that make a model request or change the toolset. Each holds the
# session busy from Enter until its handler starts, so a Ctrl+C in the same
# input batch cancels it instead of clearing the draft.
MODEL_COMMANDS = frozenset({"/compact", "/continue", "/retry"})

# Commands that only change the display. They run even before the runtime is
# ready and are never dropped by a Ctrl+C clearing the queue.
FRONTEND_COMMANDS = frozenset(
    {
        "/quit",
        "/exit",
        "/help",
        "/commands",
        "/theme",
        "/theme-preview",
        "/syntax",
        "/show-activity",
        "/show-tasks",
        "/autohide-tasks",
        "/show-thinking",
        "/show-edits",
        "/show-commands",
        "/group-tools",
        "/expand-command",
        "/redraw",
        "/config",
        "/sandbox",
        "/bind",
        "/unbind",
        # Only fills the draft; pasting while the agent starts must work too.
        "/paste-image",
    }
)

# Session commands that can recover from a failed startup: picking a model that
# builds starts the agent the bad one could not, and signing in is often the fix.
RECOVERY_COMMANDS = frozenset({"/model", "/login", "/chain", "/team", "/accounts"})
SAVE_FLAG = "--save"
ADVISOR_USAGE = "Usage: /advisor [MODEL | off] [--save]"

# One queued command: the queue generation it was sent in, its text, whether
# the session was idle when it was sent, the popup generation the terminal
# stamped on it, and when it was sent (ISO 8601, UTC, as a message's).
QueuedCommand = tuple[int, str, bool, object, str]

# The mode `take_typed` gives a slash command among the messages it returns.
COMMAND_MODE = "command"
# How long queued messages may wait with nothing running before
# `_check_stalled_queue` logs what holds them.
STALL_SECONDS = 60

STARTUP_FAILED = "Agent startup failed; choose another model with /model or restart pcode."


class MessageOwner(Protocol):
    """Whoever waits on one queued message (a headless caller): told when its turn
    starts, or that it never will. Either is said exactly once. A steering message
    joining a running turn "starts" there: the rest of that turn is its turn."""

    def started(self) -> None: ...
    def dropped(self) -> None: ...


@runtime_checkable
class GuardedMessageOwner(MessageOwner, Protocol):
    """A host-local request: never replay it without its guard on a successor."""

    def can_start(self) -> bool: ...
    def finished(self, outcome: str) -> None: ...


# One queued message: the queue generation it was sent in, its text, how it is
# sent ("steering", "queue", "interrupt", "shell", "continue", "wake"), and its
# owner, if anyone waits on it, and when it was sent (ISO 8601, UTC).
Item = tuple[int, str, str, MessageOwner | None, str, str]


def _coordination_notice(text: str, mode: str, source: str) -> bool:
    return (
        source == "conductor"
        and mode == "queue"
        and re.match(
            r"Coordination request [0-9a-fA-F]{32}: "
            r"check list_coordination for current pending outcomes\.",
            text,
        )
        is not None
    )


def _coordination_pending() -> bool:
    from pcode.coordination_tools import _store

    try:
        return any(row["status"] == "pending" for row in _store().list_requests())
    except Exception:
        # A failed lookup isn't evidence the wake-up is stale. Let the model check.
        return True


class Steer(str):
    """A steering message's text, carrying when the user sent it and its origin.

    The journal's `steering` record is written when the message is delivered,
    after the tools ahead of it finish; `sent_at` lets it say how long that
    took. A `str` so `take_steering` hooks keep returning plain text.
    """

    sent_at: str
    source: str

    def __new__(cls, text: str, sent_at: str, source: str = "") -> "Steer":
        steer = super().__new__(cls, text)
        steer.sent_at = sent_at
        steer.source = source
        return steer

    def __getnewargs__(self) -> tuple[str, str, str]:
        # A guard: `copy` and `pickle` rebuild through `__new__`, which needs
        # all fields. The view is handed plain text, so nothing copies one today.
        return str(self), self.sent_at, self.source


_last_sent = datetime.min.replace(tzinfo=timezone.utc)


def _now() -> str:
    """When something is sent: strictly later than the last one, so messages and
    commands sent in one input batch still sort in the order they were typed."""
    global _last_sent
    now = datetime.now(timezone.utc)
    _last_sent = now if now > _last_sent else _last_sent + timedelta(microseconds=1)
    return _last_sent.isoformat()


class PromptQueue:
    """Messages waiting for the model, in order, mirrored into the live panel.

    The panel lists them from `activity.queued_prompts` and `queued_modes`, so
    every change goes through here and the two cannot drift. `generation`
    moves on at every `clear`: an item fetched before a clear, while a command
    or popup held the queue up, is recognised as stale and skipped. Commands
    are stamped with it too, for the same reason.
    """

    def __init__(self, activity) -> None:
        self.activity = activity
        self.generation = 0
        self._items: asyncio.Queue[Item] = asyncio.Queue()
        # What `get` handed out and nobody has acted on yet (see `take_all`).
        self._fetched: Item | None = None
        # Deferred steering texts already sent to a provider, still shown as
        # pending until the step boundary commits them to the transcript.
        self._deferred_steering: list[str] = []

    def __len__(self) -> int:
        return len(self.activity.queued_prompts)

    def put(
        self,
        text: str,
        mode: str,
        *,
        first: bool = False,
        owner: MessageOwner | None = None,
        source: str = "",
    ) -> None:
        """Queue `text`; `first` puts it ahead of everything already waiting."""
        if first:
            waiting = self._drain()
            self._items.put_nowait((self.generation, text, mode, owner, _now(), source))
            for item in waiting:
                self._items.put_nowait(item)
            self.activity.queued_prompts.insert(0, text)
            self.activity.queued_modes.insert(0, mode)
        else:
            self._items.put_nowait((self.generation, text, mode, owner, _now(), source))
            self.activity.queued_prompts.append(text)
            self.activity.queued_modes.append(mode)
        self._sync()

    async def get(self) -> Item:
        """The next item, stale or not; check `current` before acting on it."""
        self._fetched = await self._items.get()
        return self._fetched

    def requeue_fetched(self) -> None:
        """Put back, first, what `get` handed out to a `consume` that died before `taken`.

        Its text is still on the panel, which only `taken` clears, so only
        the queue gets it back. A stale one is skipped as usual once fetched.
        """
        if self._fetched is None:
            return
        item, self._fetched = self._fetched, None
        waiting = self._drain()
        self._items.put_nowait(item)
        for queued in waiting:
            self._items.put_nowait(queued)

    def current(self, item: Item) -> bool:
        return item[0] == self.generation

    def taken(self) -> None:
        """The item just fetched is being acted on: drop it from the panel."""
        self._fetched = None
        self.activity.queued_prompts.pop(0)
        self.activity.queued_modes.pop(0)
        self._sync()

    def clear(self) -> int:
        """Drop everything waiting and start a new generation. Returns how many were dropped."""
        self.generation += 1
        # Only count unconsumed waiting items; deferred steers were already sent.
        count = max(0, len(self.activity.queued_prompts) - len(self._deferred_steering))
        for _generation, _text, _mode, owner, _sent_at, _source in self._drain():
            if owner is not None:
                owner.dropped()
        self._deferred_steering.clear()
        self.activity.queued_prompts.clear()
        self.activity.queued_modes.clear()
        self._sync()
        return count

    def _waiting(self) -> list[Item]:
        items = self._drain()
        for item in items:
            self._items.put_nowait(item)
        return items

    def coordination_notice_waiting(self) -> bool:
        """Include a notice held behind a command, but not one already checking the store."""
        items = self._waiting()
        if self._fetched is not None:
            items.append(self._fetched)
        return any(
            generation == self.generation and _coordination_notice(text, mode, source)
            for generation, text, mode, _owner, _sent_at, source in items
        )

    def steering(self) -> int:
        """How many current steering messages are waiting."""
        return sum(
            1
            for generation, _text, mode, _owner, _sent_at, _source in self._waiting()
            if generation == self.generation and mode == "steering"
        )

    def take_steering(self, limit: int | None = None, *, keep_visible: bool = False) -> list[Steer]:
        """Remove and return the current steering messages, the first `limit` of
        them if given; everything else keeps its place. Their owners are told
        they started, so a headless sender follows the turn it joined.

        When `keep_visible=True`, the messages remain in `activity.queued_prompts`
        until `finish_visible_steering` is called (so a provider that accepts
        steering mid-step can keep showing the pending bubble until the model
        reaches the step boundary).
        """
        messages = []
        for item in self._drain():
            generation, text, mode, owner, sent_at, source = item
            if (
                generation == self.generation
                and mode == "steering"
                and (limit is None or len(messages) < limit)
            ):
                messages.append(Steer(text, sent_at, source))
                if owner is not None:
                    owner.started()
                if keep_visible:
                    self._deferred_steering.append(text)
                else:
                    index = next(
                        i
                        for i, queued in enumerate(
                            zip(self.activity.queued_prompts, self.activity.queued_modes)
                        )
                        if queued == (text, mode)
                    )
                    self.activity.queued_prompts.pop(index)
                    self.activity.queued_modes.pop(index)
            else:
                self._items.put_nowait(item)
        self._sync()
        return messages

    def finish_visible_steering(self, text: str) -> None:
        """Remove one deferred steering entry from the visible pending list."""
        if text in self._deferred_steering:
            self._deferred_steering.remove(text)
        for index, queued in enumerate(
            zip(self.activity.queued_prompts, self.activity.queued_modes)
        ):
            if queued == (text, "steering"):
                self.activity.queued_prompts.pop(index)
                self.activity.queued_modes.pop(index)
                self._sync()
                return

    def take_all(self) -> list[tuple[str, str, str]]:
        """Remove and return every waiting message, its mode and when it was sent,
        oldest first, without dropping it.

        For a session moving into a host. The panel is left alone: by then it
        shows the host's queue. The new generation makes stale the one `get`
        fetched but has not acted on, which is taken here too.
        """
        fetched = [self._fetched] if self._fetched is not None else []
        items = [*fetched, *self._drain()]
        self._fetched = None
        self.generation += 1
        messages = []
        for generation, text, mode, owner, sent_at, _source in items:
            if generation != self.generation - 1:
                continue
            if isinstance(owner, GuardedMessageOwner):
                owner.dropped()
            else:
                messages.append((text, mode, sent_at))
        return messages

    def _drain(self) -> list[Item]:
        items = []
        while not self._items.empty():
            items.append(self._items.get_nowait())
        return items

    def _sync(self) -> None:
        self.activity.queued = len(self.activity.queued_prompts)


class SessionView(Protocol):
    """What the controller shows, implemented by whatever is displaying the session.

    In-process that is `PreviewApp`; in a session host it will be the socket,
    so arguments stay plain values and runtime events. It grows as logic moves
    here from the terminal.
    """

    # Scrollback
    def user(self, text: str, *, source: str = "") -> None: ...
    def note(self, text: str) -> None: ...
    def retained_note(self, text: str) -> None: ...
    def flash(self, text: str) -> None: ...
    def warning(self, text: str) -> None: ...
    def error(self, text: str, *, title: str = "Error") -> None: ...
    def cancelled(self) -> None: ...
    def tool_result(self, event) -> None: ...
    def shell_result(
        self, command: str, output: str, *, failed: bool, elapsed_seconds: float
    ) -> None: ...

    # The live panel's own state (queue, busy, prompt row) changed; repaint.
    def redraw(self) -> None: ...

    # A turn, in order: started, its events, retries, ended. `drop_output`
    # removes a live command preview once its command is done.
    def turn_started(
        self,
        text: str,
        *,
        echo: bool,
        continuation: bool = False,
        continue_kind: str = "",
        source: str = "",
    ) -> None: ...
    def turn_event(self, event) -> None: ...
    def turn_retry(self, text: str) -> None: ...
    def turn_ended(self) -> None: ...
    def finish_text(self) -> None: ...
    def show_output(self, event) -> None: ...
    def drop_output(self, call_id: str) -> None: ...
    async def after_turn(self) -> None: ...

    # A command the controller does not handle itself, run by the terminal
    # that sent it; `after_command` follows every command, with its tag.
    async def run_command(self, text: str, *, idle: bool, tag: object) -> None: ...
    async def after_command(self, tag: object = None) -> None: ...

    # One of the session's own commands is running (`tag` as for run_command),
    # and has finished. Its popups, below, return None when dismissed.
    def command_started(self, tag: object) -> None: ...
    def command_finished(self) -> None: ...

    # The session's commands changed (skills, extension commands), or the
    # conversation was replaced by a new one. `session_changed` says anything
    # else in `session_state` may have (model, effort, context, completions).
    def commands_changed(self) -> None: ...
    def session_changed(self) -> None: ...
    def conversation_reset(self, title: str) -> None: ...
    def replay_conversation(self) -> None: ...
    def show_branch(self) -> None: ...
    def preview_reply(self, text: str) -> None: ...
    def show_events(self, events) -> None: ...

    # The conversation's plan changed: each item as `PlanItem.model_dump(mode="json")`.
    # For clients that show tasks without reading `PlanUpdated` turn events
    # (Pcode.app); a terminal builds its task list from those events instead.
    def plan_changed(self, items: list[dict]) -> None: ...

    # A side question's answer moved (it streams), or it arrived.
    def aside_changed(self, aside) -> None: ...
    def aside_answered(self, aside) -> None: ...

    # Popups the session's commands open, in the terminal that sent them.
    async def browse_jobs(self) -> None: ...
    async def choose_model(self, values, providers, current: str | None) -> str | None: ...
    async def read_asides(self, thread: str | None = None): ...
    async def read_secret(self, title: str, prompt: str, detail: str = "") -> str | None: ...
    async def mcp_confirm(self, server: str, message: str, token: str = "") -> str: ...
    def mcp_dismiss(self, token: str) -> None: ...

    async def confirm(
        self,
        title: str,
        message: str,
        detail: str = "",
        allow_label: str = "Allow",
        deny_label: str = "Deny",
        code: str = "",
    ) -> bool: ...

    # Side-pane WKWebView browser actions handled by Pcode.app.
    async def browser_action(self, action: str, params: dict | None = None) -> dict | None: ...

    # GUI Sandbox actions on Pcode.app's virtual display (`dev/gui-sandbox.md`).
    async def gui_action(self, action: str, params: dict | None = None) -> dict | None: ...

    # Global Conductor workspace state queries & mutations handled by Pcode.app.
    async def workspace_action(self, action: str, params: dict | None = None) -> dict | None: ...


# What a host may call on an attached terminal: its view, and the mirrors of
# the live panel (`state`), the session (`session_state`), and side questions.
# The `message_*` and `session_ended` calls go only to a headless caller (see
# pcode.remote_print): about its own message, and a command that ended the session.
VIEW_CALLS = frozenset(
    {name for name in vars(SessionView) if not name.startswith("_")}
    | {"state", "session_state", "aside_changed", "aside_answered", "host_closed"}
    | {"message_started", "message_dropped", "session_ended"}
)

transportable(Bridge)


def mcp_enable(text: str) -> bool:
    """An /mcp command that may sign in, which prompts queued behind it wait for."""
    words = text.split()
    return words[:1] == ["/mcp"] and words[1:2] in (["enable"], ["enable-all"])


def wake_row(text: str) -> tuple[str, str]:
    """The live row for a turn a finished job started: a badge, not an echo."""
    return "Job finished", text.partition("\n")[0].partition(" Read ")[0]


def delivered_job(event) -> str | None:
    """The job a top-level `wait_for_job` or `job_output` call just collected, if any."""
    if (
        isinstance(event, ToolSummary)
        and event.name in {"wait_for_job", "job_output"}
        and not event.parent_call_id
    ):
        return event.detail.partition(" ")[0]
    return None


def interrupted_turn(runtime) -> bool:
    """Whether the conversation's last turn stopped short of completing (cancelled, or cut off)."""
    tree = getattr(runtime, "tree", None)
    nodes = getattr(tree, "nodes", None)
    if not isinstance(nodes, dict) or not tree.active:
        return False
    node = nodes.get(tree.active)
    return node is not None and node.kind == "turn" and node.status in ("cancelled", "interrupted")


class SessionController:
    """Runs a conversation: what it does next, the turns themselves, and stopping them.

    Owns the runtime, the prompt and command queues, the tasks doing work (a
    turn, MCP work, a history rewrite), and whether the session reads as busy.
    Everything it shows goes through `view`; `activity` holds the live panel's
    session state (busy, queue, prompt row), which the view paints. The view is
    the terminal in-process (`PreviewApp`), or `pcode.host.HostView` in a host.

    Areas of responsibility, in roughly the order their methods appear:

    - Slash commands: registering the commands the session handles.
    - Turn lifecycle: busy state, prompt and command queues, dispatch, turns,
      steering, and cancellation.
    - Background work: MCP enabling and sign-out, compaction, history rewrites.
    - Shell jobs: the footer's active count, a watched tail, and job wake-ups.
    - MCP servers: `/mcp` and saving default servers.
    - History: `/compact`, `/autocompact`, `/continue`.
    - The session: skills, extensions and sub-agents, building the runtime,
      switching models, effort, worktrees, startup, and resuming.
    - Side questions (`/btw`) and conversation branches (`/tree`).

    Provider sign-in and sign-out live in `pcode.logins.Logins`, held as `logins`.
    """

    def __init__(self, view: SessionView, activity, runtime=None) -> None:
        self.view = view
        self.activity = activity
        self.runtime = runtime
        # False once the owner (the terminal, or the host) is done with it.
        self.running = True
        # The terminal moved on to another controller (/detach, /attach) and
        # shares its activity: this one must no longer reset it.
        self.superseded = False
        # Building the runtime has not finished yet, or failed with this.
        self.startup_pending = False
        self.startup_error: Exception | None = None
        # A session host started with no model: its first /model finishes
        # startup (extensions, MCP defaults) as launch would have. An
        # in-process preview's /model only swaps the runtime, as it always has.
        self.starts_on_model = False
        self.model: str | None = None
        self.workspace = Path.cwd()
        # Where saved sessions live, and whether this one is saved.
        self.session_dir: Path | None = None
        # `/worktree remove` or `finish` took this workspace away on purpose.
        self.workspace_removed = False
        # A side question and the main turn may both find it deleted at once.
        self._restoring_workspace = asyncio.Lock()
        self.save_sessions = False
        # Consumed by the first saved session so it shares its ID with the
        # worktree created for it; later `/new` sessions get their own.
        self._session_id: str | None = None
        # The session ID this process's worktree was claimed for (never
        # consumed): it still owns the worktree after `/new` swaps sessions.
        self.worktree_owner: str | None = None
        # Pending local task ID (`--task ID` or `/todo` take) to bind once a
        # saved session exists, so the card points at this session on disk.
        self.task_id: str | None = None
        # A started task's own effort (`effort:`): this session only, never saved,
        # and dropped by /effort or a switch to another model.
        self.session_effort: str | None = None
        self._effort_before_persistent: str | None = None
        # When set, `self.model` was auto-switched away from this model spec because
        # of a provider rate limit; cleared by any explicit model selection.
        self.rate_limit_fallback_from: str | None = None
        # (session model, the other model answering for it); see `served_model`.
        self._served: tuple[str | None, str | None] = (None, None)
        # The model team in use (`pcode.teams.Team`), picked with /model team:NAME:
        # `self.model` is then its lead. Picking any other model clears it.
        self.team: Team | None = None
        # Deferred `(from_spec, to_spec, previous_model, previous_fallback)` recorded
        # mid-turn when rate-limit failover succeeds, promoted into `runtime.agent`
        # once `stream()` exits. Kept set while `_adopt_failover_model` is in flight so
        # a concurrent `/model` confirmation cannot take the no-op fast path.
        self._pending_failover_model: tuple[str, str, str | None, str | None] | None = None
        # Monotonic guard so an explicit `/model` or `/resume` always beats an in-flight
        # failover adoption.
        self._model_generation: int = 0
        # True for the global Conductor host: file/shell tools for investigation, independent
        # `conductor_model`/`conductor_effort` persistence, and live workspace RPCs.
        self.conductor_mode = False
        self.conductor_context: dict[str, object] | None = None
        self._saved_session = None
        self.resuming = False
        # Whether the resumed conversation is on screen already (a terminal
        # draws it before the runtime loads; a host only once it has).
        self.conversation_shown = False
        # The runtime is built once the event loop is up (see initialize_runtime).
        self._needs_runtime = False
        self._loop: asyncio.AbstractEventLoop | None = None
        # The `$MODEL`/`+EFFORT` target of the running turn, if it has one.
        self.borrowed_turn = None
        # User extensions load with the runtime; their commands register once it exists.
        self.extensions = None
        # The /advisor choice: `advisor_model` until changed, kept across agent
        # rebuilds and recorded in the session (see `pcode.advisor`).
        self.advisor = AdvisorChoice()
        self.extension_command_names: list[str] = []
        self.skill_command_names: list[str] = []
        self._startup_context_shown: set[str] = set()
        # Whether commands run through the command loop (a terminal or a host),
        # so slow ones can show a row; without one, a job runs inline.
        self.interactive = False
        # Work a command asked for, done once its handler returns: a slow job
        # under a system row, a skill's prompt, an extension reload, a sign-in.
        self.job_requested: tuple[str, str, Callable[[], list[str]]] | None = None
        self.skill_requested: str | None = None
        # An extension command's prompt waits for its own turn: steered into a
        # running one, it would miss what the command set up (plan mode's
        # reminder only joins a turn's opening request).
        self.skill_queued = False
        self.skill_mcp_requested: tuple[str, tuple[str, ...]] | None = None
        self.reload_requested = False
        self.reload_pending = False  # Asked for mid-turn; `consume` runs it between turns.
        self.login_requested: str | None = None
        self.logout_requested: str | None = None
        # Runs the sign-ins and sign-outs those two ask for.
        self.logins = Logins(self)
        # Side questions run beside the conversation instead of in it, so they
        # keep their own records and never enter the queue.
        self.asides = Asides()
        # The live panel spins a row per running question; share the list so
        # it needs no refresh hook of its own.
        self.activity.asides = self.asides.items
        self.asides.on_failure = self.record_aside_failure
        self.asides.on_update = lambda aside: self.view.aside_changed(aside)
        self.asides.on_settle = self.aside_settled
        # Plan usage warnings from `claude:` models; the limits are the
        # account's, so one controller per process speaks for all of them.
        claude_notices.set_notifier(self.rate_limit_notice)
        claude_notices.set_model_notifier(self.model_swap_warning)
        # Journaling settled side questions, one at a time and in the order
        # they settled, so a follow-up's node always lands after its parent's.
        self._side_lock = asyncio.Lock()
        self._side_records: set[asyncio.Task] = set()
        # Side threads being summarized for the model (`start_summary`).
        self._summaries: set[asyncio.Task] = set()
        # Fan-outs (`Aside.fanout`) whose summary was already sent by the tool.
        self._fanouts_summarized: set[str] = set()
        # Titling a session beside its first turn (`session_naming`): the running
        # request, and the sessions asked already while open, so a failure is
        # not retried on every turn. Opening a session (/new, /resume) clears it.
        self.naming_task: asyncio.Task | None = None
        self._naming_tried: set[str] = set()
        # A bare /rename asking the conversation's model for a name.
        self.rename_task: asyncio.Task | None = None
        self._model_suggestions: tuple[str | None, float, list[str]] | None = None
        # Whether the owner is shutting down, so a cancelled turn is not a Ctrl+C.
        self.closing: Callable[[], bool] = lambda: False
        self.prompts = PromptQueue(activity)
        self.commands: asyncio.Queue[QueuedCommand] = asyncio.Queue()
        # Backend commands sent before the runtime was ready, in order.
        self.startup_commands: list[QueuedCommand] = []
        self.ready = asyncio.Event()
        # Set while nothing holds queued prompts back: no command running, no
        # MCP work, no history rewrite. The turn loop waits on all three.
        self.command_idle = asyncio.Event()
        self.mcp_idle = asyncio.Event()
        self.compact_idle = asyncio.Event()
        # Cleared while the session moves to another process (`settle_for_handoff`):
        # queued prompts wait there instead of starting a turn here.
        self.handoff_idle = asyncio.Event()
        # Set while `consume` is between messages: the last turn has settled,
        # its `after_turn` included.
        self.turn_idle = asyncio.Event()
        # Cleared while the running turn compacts its context automatically.
        self.turn_compaction_idle = asyncio.Event()
        for idle in (
            self.command_idle,
            self.mcp_idle,
            self.compact_idle,
            self.handoff_idle,
            self.turn_idle,
            self.turn_compaction_idle,
        ):
            idle.set()
        # For `_check_stalled_queue`: the running `consume`, and since when
        # messages have waited with nothing working.
        self._consume_task: asyncio.Task | None = None
        self._stalled_since: float | None = None
        self._stall_reported = False
        self.live_task: asyncio.Task | None = None
        # The queue mode of the message `live_task` runs ("shell" for a `!command`).
        self.live_mode: str | None = None
        # The message `consume` is running: (text, mode, owner, the conversation's
        # active node before it), so a move can put back one never journaled.
        self.live_message: tuple | None = None
        # Commands `consume_commands` took off the queue while a move held it,
        # oldest first: still waiting, for `take_typed` or the loop to have.
        self.held_commands: list[QueuedCommand] = []
        self.mcp_task: asyncio.Task | None = None
        self.compact_task: asyncio.Task | None = None
        # A browser sign-in: tracked like a turn so Ctrl+C cancels it.
        self.login_task: asyncio.Task | None = None
        # Target of the active `login_task` (e.g. "claude", "openai-codex@work").
        self._login_source: str | None = None
        # True while `perform_login` awaits `login_task` inside `consume_commands`.
        self._login_blocking = False
        # Background ADC watcher while parked on a Google Cloud RefreshError.
        self._auth_watch_task: asyncio.Task | None = None
        # Commands queued but not started that hold the session busy.
        self.pending_mcp = 0
        self.pending_model_command = 0
        # The running turn is being cancelled to make way for an "interrupt"
        # message, so its failure must not clear the queue that message is in.
        self.interrupt_pending = False
        # The MCP server (or "defaults") being enabled or signed out of.
        self.mcp_enabling: str | None = None
        # The status row for that work, restored if a turn beside it ends first.
        self.mcp_status = ""
        # While MCP work is pending or running: how many steering messages sent
        # before it may still reach the running turn. Later ones wait for it.
        self.steering_before_mcp: int | None = None
        # Servers marked enabled in mcp.json, enabled without a browser after a
        # conversation starts (startup, /new, resume).
        self.mcp_defaults_requested = False
        # Per-session MCP status details for Pcode.app's native indicator and popover.
        self._mcp_enabling_defaults = False
        self._mcp_enabling_names: set[str] = set()
        self._mcp_needs_sign_in: set[str] = set()
        self._mcp_errors: dict[str, str] = {}
        # The watched job's output tail, as last pinned in the live panel.
        self.pinned: CommandOutput | None = None
        # The slash commands the session handles; the terminal runs the rest.
        self.registry = CommandRegistry()
        self.register_commands()

    # --- Slash commands ---

    def register_commands(self) -> None:
        # Registration order is /help's and completion's order. The helpers are
        # consecutive runs of that order, not `group=` buckets: the groups
        # interleave, and sorting by them would reorder /help.
        for command in (
            *self._aside_commands(),
            *self._model_commands(),
            *self._session_commands(),
            *self._resource_commands(),
        ):
            self.registry.register(command)
        self.registry.target_completer = self.aside_completions

    def _aside_commands(self) -> tuple[Command, ...]:
        """The side thread command (`/btw`, alias `/side`)."""
        return (
            Command(
                "/btw",
                "Open or start a side thread beside the conversation (alias /side; "
                "$MODEL ... picks models, +EFFORT the effort); "
                "bare opens your side threads, where /merge or /summarize brings one into main",
                self.aside,
                aliases=("/side",),
                free_arguments=True,
                argument_completer=self.aside_completions,
                group="Inspect",
            ),
            Command(
                "/agents",
                "Follow sub-agents (bare), or set session policy: off / auto / prefer / inherit / "
                "model [same|auto|inherit|MODEL] / status",
                self.manage_agents,
                tuple(AGENTS_ACTIONS),
                free_arguments=True,
                argument_descriptions=AGENTS_ACTIONS,
                argument_completer=self.agents_completions,
                group="Inspect",
            ),
        )

    def _model_commands(self) -> tuple[Command, ...]:
        """Commands for the model, its sign-ins, and the extensions it runs with."""
        from pcode.models import login_sources, logout_sources

        login_targets = "Claude Code, OpenAI Codex, Antigravity, Grok Build, or Google Cloud"
        return (
            Command(
                "/model",
                "Choose a model or switch directly (PROVIDER:MODEL, PROVIDER@PROFILE:MODEL, "
                "chain:NAME, or team:NAME); keeps the conversation",
                self.select_model,
                free_arguments=True,
                argument_completer=self.model_command_completions,
                group="Model",
            ),
            Command(
                "/chain",
                "Manage model fallback chains and rate-limit backups: list / add NAME MODEL1 ... / "
                "show NAME / remove NAME / backup [set MODEL1 ... | clear]",
                self.manage_chains,
                ("list", "add", "show", "remove", "backup"),
                free_arguments=True,
                argument_descriptions={
                    "list": "List configured fallback chains and profile rate-limit backups",
                    "add": "Create or update a fallback chain",
                    "show": "Show a chain's models and expanded failover order",
                    "remove": "Delete a fallback chain",
                    "backup": "Show, set, or clear this profile's rate-limit backup models",
                },
                argument_completer=self.chain_completions,
                group="Model",
            ),
            Command(
                "/team",
                "Manage model teams (a lead model plus a worker model): list / add NAME LEAD "
                "WORKER / show NAME / remove NAME / use NAME / off",
                self.manage_teams,
                ("list", "add", "show", "remove", "use", "off"),
                free_arguments=True,
                argument_descriptions={
                    "list": "List model teams",
                    "add": "Create or replace a team: NAME LEAD WORKER",
                    "show": "Show a team's lead and worker",
                    "remove": "Delete a team",
                    "use": "Run this session on a team (same as /model team:NAME)",
                    "off": "Drop the team and keep its lead as the model",
                },
                argument_completer=self.team_completions,
                group="Model",
            ),
            Command(
                "/effort",
                "Set reasoning effort or use persistent mode on GPT-6.3 Astra",
                self.effort,
                (*EFFORTS, "persistent"),
                argument_provider=self.effort_arguments,
                group="Model",
            ),
            Command(
                "/persistent",
                "Toggle persistent reasoning for this session (GPT-6.3 Astra)",
                self.persistent,
                ("on", "off"),
                group="Model",
            ),
            Command(
                "/advisor",
                "Model the session's model consults on hard decisions: MODEL / off, "
                "--save keeps it; bare picks one",
                self.set_advisor,
                free_arguments=True,
                argument_completer=self.advisor_completions,
                group="Model",
            ),
            Command(
                "/login",
                f"Sign in to {login_targets}, or add a named profile (PROVIDER@PROFILE)",
                self.logins.login,
                login_sources(),
                free_arguments=True,
                argument_descriptions={
                    "claude": "Sign in to Claude Code",
                    "openai-codex": "Sign in to OpenAI Codex (ChatGPT account)",
                    "antigravity": "Sign in to Antigravity",
                    "grok": "Sign in to Grok Build",
                    "google-cloud": "Sign in to Google Cloud ADC",
                },
                argument_completer=self.login_completions,
                group="Model",
            ),
            Command(
                "/logout",
                f"Remove a stored login ({' or '.join(logout_sources())}, or PROVIDER@PROFILE)",
                self.logins.logout,
                logout_sources(),
                # The handler validates, so its own usage message wins.
                free_arguments=True,
                group="Model",
            ),
            Command(
                "/accounts",
                "Manage multi-account profiles: list / order PROVIDER P1 P2 ... / "
                "rename PROVIDER OLD NEW / remove PROVIDER@PROFILE",
                self.manage_accounts,
                ("list", "order", "rename", "remove"),
                free_arguments=True,
                argument_descriptions={
                    "list": "List configured accounts by provider",
                    "order": "Set priority order for PROVIDER@* rotation",
                    "rename": "Rename a stored profile",
                    "remove": "Remove or log out a stored profile",
                },
                argument_completer=self.accounts_completions,
                group="Model",
            ),
            Command(
                "/sandbox",
                "Filesystem & credential sandbox: on / off / default on|off (bare shows status)",
                self.manage_sandbox,
                ("on", "off", "default on", "default off"),
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/trust",
                "Folder trust: yes / no (bare shows trust status, scope, and discovered assets)",
                self.manage_trust,
                ("yes", "no"),
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/extensions",
                "Extensions: list / on NAME / off NAME",
                self.manage_extensions,
                ("list", "on", "off"),
                free_arguments=True,
                argument_provider=self.extension_arguments,
                group="Model",
            ),
            Command(
                "/subagents",
                "Models delegate_task lists for sub-agents: MODEL ... sets them, off clears, "
                "bare lists",
                self.subagents,
                free_arguments=True,
                argument_completer=self.model_list_completions,
                group="Model",
            ),
            Command(
                "/reload",
                "Reload extensions; keeps the conversation",
                self.reload,
                group="Model",
            ),
        )

    def _session_commands(self) -> tuple[Command, ...]:
        """Commands for the conversation itself and its worktree."""
        return (
            Command(
                "/new",
                "Start a new conversation; with PROMPT, start one on it in another "
                "session and stay on this one",
                self.new,
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/delete",
                "Delete this saved session and start a new conversation",
                self.delete,
                group="Session",
            ),
            Command(
                "/rename",
                "Name this conversation for /resume: NAME | ask model",
                self.rename,
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/worktree",
                "This session's git worktree: status / merge / resolve / finish / remove"
                " / list / clean",
                self.worktree,
                tuple(WORKTREE_ACTIONS),
                group="Session",
                argument_descriptions=WORKTREE_ACTIONS,
            ),
            Command(
                "/compact",
                "Summarize older context now; optional FOCUS steers the summary",
                self.compact,
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/autocompact",
                "Compact automatically near the context limit: on / off / TOKENS (e.g. 200k) "
                "/ auto",
                self.autocompact,
                ("on", "off", "auto"),
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/continue",
                "Pick the last turn up from its checkpoint, keeping finished tool calls",
                self.continue_turn,
                aliases=("/retry",),
                group="Session",
            ),
        )

    def _resource_commands(self) -> tuple[Command, ...]:
        """Commands for what runs beside the model: MCP servers, shell jobs, plan usage."""
        return (
            Command(
                "/mcp",
                "Manage MCP servers: list / enable NAME [--save] / enable-all / "
                "disable NAME [--save] / logout NAME",
                self.mcp,
                ("list", "enable", "enable-all", "disable"),
                free_arguments=True,
                argument_provider=self.mcp_arguments,
                group="Model",
            ),
            Command(
                "/env",
                "Profile variables and secrets: list / set NAME [--shell] / unset NAME / "
                "shell NAME on|off",
                self.profile_env,
                ("list", "set", "unset", "shell"),
                free_arguments=True,
                argument_provider=self.profile_env_arguments,
                group="Model",
            ),
            Command(
                "/jobs",
                "Browse shell jobs and their output; stop ID / stop all / watch ID / unwatch",
                self.jobs,
                free_arguments=True,
                argument_provider=self.jobs_arguments,
                group="Session",
            ),
            Command(
                "/usage",
                "Plan limits and spend (current provider, or claude / openai-codex / "
                "antigravity / all)",
                self.usage,
                ("claude", "openai-codex", "antigravity", "all"),
                group="Inspect",
            ),
        )

    # --- What the footer, an attached terminal, and the host read ---

    def _compute_context_label(self) -> str:
        from pcode.context_usage import context_label

        resolved = getattr(getattr(self.runtime, "agent", None), "model", None)
        history = getattr(self.runtime, "context_history", None)
        if history is None:
            history = getattr(self.runtime, "history", ())
        try:
            return context_label(resolved or self.model, history, compact_at=self.compact_cap())
        except Exception:  # noqa: BLE001 - a footer label must not break anything.
            return ""

    def context_label(self) -> str:
        """The footer's context usage: tokens used of the window or autocompact cap."""
        if not self.model or self.startup_pending or self.startup_error is not None:
            return ""
        return self._compute_context_label()

    def _persist_session_context(
        self, *, only_if_missing: bool = False, ignore_startup_pending: bool = False
    ) -> None:
        """Persist the settled context label in `session.json` without bumping `updated`."""
        session = getattr(self.runtime, "session", None)
        if session is None or not self.model or self.startup_error is not None:
            return
        if not ignore_startup_pending and self.startup_pending:
            return
        if only_if_missing and session.info.context is not None:
            return
        label = self._compute_context_label().strip().removeprefix("· ").strip() or None
        if session.info.context == label:
            return
        session.info.context = label
        try:
            session.save_info(touch=False)
        except OSError:
            pass

    def session_state(self) -> dict:
        """What a terminal attached to a host shows of the session, beyond the live panel."""
        saved = getattr(self.runtime, "session", None)
        if saved is None and self.startup_pending:
            saved = getattr(self, "_saved_session", None)
        commands = []
        arguments = {}
        for command in self.registry.commands:
            if self.conductor_mode and command.name == "/btw":
                continue
            commands.append(
                {
                    "name": command.name,
                    "description": command.description,
                    "arguments": list(command.arguments),
                    "aliases": list(command.aliases),
                    "free_arguments": command.free_arguments,
                    "group": command.group,
                    "argument_descriptions": dict(command.argument_descriptions or {}),
                    # Which of the controller's completers the terminal runs locally.
                    "completer": getattr(command.argument_completer, "__name__", None),
                    # What a terminal from before `completer` reads to complete /btw.
                    "models": command.argument_completer == self.aside_completions,
                }
            )
            if command.argument_provider is not None:
                try:
                    arguments[command.name] = list(command.argument_provider())
                except Exception:  # noqa: BLE001 - completion must not break anything.
                    arguments[command.name] = []
        return {
            "model": self.model,
            "rate_limit_fallback_from": self.rate_limit_fallback_from or "",
            # The model answering when the provider swapped `model` for another, or "".
            "served_model": self.served_model or "",
            # The model team in use ({"name", "lead", "worker"}), or None; `model` is its lead.
            "team": self.team.as_dict() if self.team else None,
            # Every configured team, for a picker's `Team · NAME` rows (lead → worker).
            "teams": self._team_rows(),
            "effort": self.current_effort(),
            "reasoning_deadline": self.reasoning_deadline(),
            "context": self.context_label(),
            "workspace": str(self.workspace),
            "session_id": saved.info.id if saved is not None else "",
            "session_title": self.session_title(),
            "session_directory": str(saved.directory) if saved is not None else "",
            "saving": saved is not None
            or getattr(self.runtime, "session_factory", None) is not None,
            "startup_pending": self.startup_pending,
            "startup_error": error_message(self.startup_error) if self.startup_error else "",
            "commands": commands,
            "arguments": arguments,
            "skills": list(self.skill_command_names),
            "jobs_directory": str(self._jobs_home() or ""),
            # What Pcode.app's transcript follows; its editor cycles /show-thinking from it.
            "thinking_mode": self.activity.thinking_mode,
            # Per-session filesystem/credential sandbox state for Pcode.app's toolbar pill.
            "sandbox": self._sandbox_state(),
            # Per-session MCP server state for Pcode.app's composer strip indicator and popover.
            "mcp": self._mcp_state(),
            # Whether Pcode.app's embedded side-pane browser is enabled for agent control.
            "browser_pane": self._browser_pane_enabled(),
            # A `/browser launch|attach` Chrome that blocks sharing a tab until disconnected.
            "browser_external": self._browser_external_state(),
            # Folder trust state for the footer indicator and hosted terminals.
            "trust": self._trust_state(),
            # Per-session sub-agent policy snapshot for Pcode.app and hosted terminals.
            "agents": self._agents_state(),
            # For `/btw $MODEL` completion, which cannot wait on a query per key.
            # Not while starting: the first scan imports provider SDKs.
            "models": [] if self.startup_pending else list(self.model_suggestions()),
            # What a new session's empty status row rotates through.
            "tips": self.capability_tips(),
        }

    def capability_tips(self) -> list[str]:
        """The tips a new session shows above its editor (`pcode.tips`), else none.

        Only a session with no name that has run nothing has them: after that
        the row holds the session's name, so nothing is worked out or sent.
        """
        activity = self.activity
        # `prompt_state` covers a turn that leaves no outcome (the local preview).
        # History covers a resumed session that never got a name.
        started = bool(
            activity.turn_outcome
            or activity.prompt_state
            or self.resuming
            or getattr(self.runtime, "history", None)
        )
        if self.conductor_mode or started or self.session_title():
            return []
        if load_preferences().get("tips", SETTINGS["tips"].default) != "on":
            return []
        from pcode.tips import capability_tips

        try:
            features = self._tip_features()
        except Exception:  # noqa: BLE001 - a tip must not break the session's state.
            features = {}
        # The terminal's own commands (/tree, /diffs) are not in this registry.
        commands = {command.name for command in self.registry.commands} | TERMINAL_COMMANDS
        return capability_tips(features, commands)

    def _tip_features(self) -> dict[str, bool | None]:
        """Whether each feature a tip names is on; None where it cannot be turned on here."""
        from pcode import sandbox
        from pcode.browser import STATE
        from pcode.mcp import configured_servers

        found = {e.name: e.enabled for e in self.extensions.extensions} if self.extensions else {}
        preferences = load_preferences()
        mcp = getattr(self.runtime, "mcp", None)
        try:
            servers = configured_servers()
        except ValueError:
            servers = {}
        return {
            "browser": bool(STATE.enabled),
            "conductor": found.get("conductor"),
            "manager": found.get("manager"),
            "advisor": bool(self.advisor.name),
            "subagents": bool(subagent_models()),
            "worktree": preferences.get("worktree", SETTINGS["worktree"].default) == "on",
            "sandbox": sandbox.is_enabled(),
            # Only servers that exist can be connected; with none, there is no tip.
            "mcp": bool(getattr(mcp, "enabled", None)) if mcp is not None and servers else None,
        }

    def _jobs_home(self):
        registry = getattr(self.runtime, "jobs", None)
        home = getattr(registry, "home", None)
        return home() if callable(home) else None

    def _sandbox_state(self) -> dict:
        from pcode import sandbox

        return sandbox.status_dict(self.workspace, mcp_state=getattr(self.runtime, "mcp", None))

    def _clear_mcp_ui_state(self) -> None:
        self._mcp_enabling_defaults = False
        self._mcp_enabling_names.clear()
        self._mcp_needs_sign_in.clear()
        self._mcp_errors.clear()

    def _mcp_state(self) -> dict:
        from pcode import remote_profile
        from pcode.mcp import (
            active_profile_id,
            config_path,
            configured_servers,
            default_state,
            profile_defaults,
        )

        profile = remote_profile.active()
        remote_locked = profile is not None and not profile.mcp
        state = getattr(self.runtime, "mcp", None)
        enabled_map = getattr(state, "enabled", None) or {}
        unavailable_map = getattr(state, "unavailable", None) or {}
        descriptions_map = getattr(state, "descriptions", None) or {}
        path = str(config_path())
        config_error = ""
        try:
            configured = configured_servers()
        except ValueError as error:
            configured = {}
            config_error = str(error)
        overrides = profile_defaults(active_profile_id())
        enabling_names = set(self._mcp_enabling_names)
        servers = []
        for name in sorted(configured.keys() | enabled_map.keys()):
            raw = configured.get(name)
            is_dict = isinstance(raw, dict)
            default_on, default_source = default_state(raw, name, overrides)
            transport = "stdio" if (is_dict and "command" in raw) else "http"
            url = raw.get("url") if (is_dict and isinstance(raw.get("url"), str)) else ""
            raw_desc = raw.get("description") if is_dict else None
            description = (
                raw_desc
                if isinstance(raw_desc, str) and raw_desc
                else (descriptions_map.get(name) or "")
            )
            oauth = bool(is_dict and raw.get("auth") == "oauth")
            servers.append(
                {
                    "name": name,
                    "enabled": name in enabled_map,
                    "default_on": default_on,
                    "default_source": default_source,
                    "transport": transport,
                    "url": url,
                    "description": description,
                    "oauth": oauth,
                    "enabling": name in enabling_names,
                    "needs_sign_in": name in self._mcp_needs_sign_in,
                    "error": self._mcp_errors.get(name) or unavailable_map.get(name) or "",
                    "configured": name in configured,
                }
            )
        return {
            "available": state is not None and not remote_locked,
            "locked": remote_locked,
            "can_edit_defaults": profile is None,
            "config_path": path,
            "config_error": config_error,
            "busy": self.mcp_task is not None,
            "enabling_defaults": self._mcp_enabling_defaults,
            "status": self.mcp_status,
            "servers": servers,
        }

    def _trust_state(self) -> dict:
        from pcode.trust import trust_status

        status = trust_status(self.workspace)
        return {
            "trusted": status.trusted,
            "scope": str(status.scope.path),
            "decision": status.decision,
            "session_only": status.session_only,
        }

    def _session_directory_for_policy(self, *, create: bool = False) -> Path | None:
        """Directory holding this session's `agents.json`, creating the session if asked."""
        saved = getattr(self.runtime, "session", None)
        if saved is None and self.startup_pending:
            saved = getattr(self, "_saved_session", None)
        if saved is not None:
            return saved.directory
        if not create:
            return None
        open_session = getattr(self.runtime, "_open_session", None)
        if callable(open_session):
            saved = open_session()
        elif (factory := getattr(self.runtime, "session_factory", None)) is not None:
            saved = factory()
            self.runtime.session = saved
        return saved.directory if saved is not None else None

    def _policy_session_model(self):
        return getattr(getattr(self.runtime, "agent", None), "model", None) or self.model

    def _lead_spec(self) -> str | None:
        """The lead model spec pairings are keyed by, or None when it can't be resolved."""
        return agent_policy.resolve_model_spec(self.model) or agent_policy.resolve_model_spec(
            self._policy_session_model()
        )

    def _agents_state(self) -> dict:
        """Per-session sub-agent policy snapshot for Pcode.app and hosted terminals."""
        policy = agent_policy.load_policy(self._session_directory_for_policy(create=False))
        overrides = {
            key: list(val) if key == "allowed_models" else val
            for key in agent_policy.POLICY_KEYS
            if policy.sources.get(key) == "session"
            for val in (getattr(policy, key),)
        }
        return {
            "usage": policy.usage,
            "model": policy.model,
            "max_concurrent": policy.max_concurrent,
            "token_budget": policy.token_budget,
            "allowed_models": list(policy.allowed_models),
            "invalid_allowed_models": policy.invalid_allowed_models,
            "workers": dict(policy.workers),
            "pairing": agent_policy.pairing_for(self._lead_spec(), policy=policy),
            "sources": dict(policy.sources),
            "session_overrides": overrides,
        }

    def _agents_overview_value(self) -> str:
        """One-line summary of effective sub-agent policy for `/status`."""
        eff = agent_policy.effective_worker_model(
            self._policy_session_model(),
            directory=self._session_directory_for_policy(create=False),
            team=self.team,
        )
        pol = eff.policy
        usage_tag = " (session)" if pol.sources.get("usage") == "session" else ""
        parts = [f"{pol.usage}{usage_tag}"]
        if pol.usage != "off":
            model_tag = " (session)" if pol.sources.get("model") == "session" else ""
            route = (
                f" -> {eff.model}"
                if eff.source in ("pairing", "routing_auto") and eff.model
                else ""
            )
            parts.append(f"model: {pol.model}{model_tag}{route}")
            parts.append(
                "max: unlimited" if pol.max_concurrent == 0 else f"max: {pol.max_concurrent}"
            )
            if pol.token_budget > 0:
                parts.append(f"budget: {pol.token_budget:,}")
            if pol.invalid_allowed_models:
                parts.append("allowed: invalid")
            elif pol.allowed_models:
                parts.append(f"allowed: {len(pol.allowed_models)}")
        return " · ".join(parts)

    def manage_trust(self, argument: str) -> None:
        """`/trust` shows status, scope, and assets; `yes`/`no` sets folder trust."""
        from pcode.trust import discover_assets, set_trust, trust_status

        parts = argument.strip().lower().split()
        if not parts:
            status = trust_status(self.workspace)
            assets = discover_assets(self.workspace)
            state = "trusted" if status.trusted else "untrusted"
            if status.session_only:
                detail = "session-only"
            elif status.decision is not None:
                if status.matched_path is not None and status.matched_path != status.scope.path:
                    detail = f"inherited from {status.matched_path}"
                else:
                    detail = "saved"
            else:
                detail = (
                    "default; folder_trust=on" if status.enforced else "default; folder_trust=off"
                )
            scope_kind = "git repository" if status.scope.is_git_repo else "folder"
            persist_note = "" if status.scope.persistable else ", session-only"
            lines = [
                f"Trust: {state} ({detail})",
                f"Scope: {status.scope.path} ({scope_kind}{persist_note})",
                f"Authority: {status.authority}",
            ]
            if assets.instruction_files:
                lines.append(f"Instructions: {', '.join(assets.instruction_files)}")
            if assets.skill_folders:
                lines.append(f"Skills: {', '.join(assets.skill_folders)}")
            if assets.extensions:
                lines.append(f"Extensions: {', '.join(assets.extensions)}")
            if assets.empty:
                lines.append("Assets: none discovered")
            lines.append("Change trust: /trust yes | /trust no")
            self.view.note("\n".join(lines))
            return
        if parts not in (["yes"], ["no"]):
            raise ValueError("Usage: /trust [yes | no]")
        trusted = parts == ["yes"]
        status = set_trust(self.workspace, trusted)
        if not (self.activity.busy or self.activity.queued_prompts) and not self.advisor.chosen:
            self.advisor.name = saved_advisor()
            self.advisor._native.clear()
        self.register_skills()
        self.view.commands_changed()
        self.view.session_changed()
        verdict = "Trusted" if status.trusted else "Untrusted"
        persistence = (
            "for this session only (not persisted)" if not status.scope.persistable else "and saved"
        )
        lines = [f"{verdict} {status.scope.path} ({persistence}; authority={status.authority})."]
        if self.model and self._needs_runtime:
            self.reload_pending = True
            lines.append("Takes effect as soon as startup finishes.")
        elif self.model and hasattr(self.runtime, "replace_agent"):
            if self.activity.busy or self.activity.queued_prompts:
                self.reload_pending = True
                lines.append("Takes effect on the next turn after the current work finishes.")
            elif self.interactive:
                self.reload_requested = True
                lines.append("Agent will rebuild before the next turn.")
            else:
                self._rebuild_agent_sync()
                lines.append("Agent rebuilt; the next request rebuilds the prompt cache.")
        self.view.note("\n".join(lines))

    def _rebuild_agent_sync(self) -> None:
        """Rebuild the live agent synchronously for non-interactive callers (e.g. tests)."""
        from pcode.agent import create_agent

        if not self.advisor.chosen:
            self.advisor.name = saved_advisor()
            self.advisor._native.clear()
        loaded = self._load_extensions()
        agent_kwargs = {"conductor_mode": True} if self.conductor_mode else {}
        agent = create_agent(
            self.model,
            self.workspace,
            loaded.capabilities,
            loaded.subagents,
            self.advisor,
            **agent_kwargs,
        )
        apply_effort(agent, self.model, self.effort_for(self.model))
        apply_thinking(agent, self.model, self.activity.thinking_mode)
        self.extensions = loaded
        self.runtime.replace_agent(agent)
        self.register_extension_commands()

    def set_sandbox(self, enabled: bool) -> None:
        """Toggle the sandbox for this session without changing the saved default."""
        from pcode import sandbox

        try:
            active = sandbox.set_session_enabled(enabled)
        except PermissionError as error:
            self.view.warning(str(error))
            return
        note = (
            "Sandbox on for this session."
            if active
            else "Sandbox off for this session (full access)."
        )
        if active:
            if mcp_note := sandbox.unsandboxed_mcp_note(
                self._sandbox_state()["unsandboxed_mcp_servers"]
            ):
                note += "\n" + mcp_note
        self.view.note(note)
        self.view.session_changed()

    def set_sandbox_default(self, enabled: bool) -> None:
        """Persist the default sandbox mode for future sessions."""
        from filelock import Timeout

        from pcode import sandbox

        try:
            sandbox.set_default_enabled(enabled)
        except (ValueError, OSError, Timeout) as error:
            self.view.warning(str(error))
            self.view.session_changed()
            return
        self.view.note(f"Default sandbox for new sessions set to {'on' if enabled else 'off'}.")
        self.view.session_changed()

    def _browser_pane_enabled(self) -> bool:
        from pcode.browser import STATE

        return bool(STATE.enabled and STATE.pane)

    def _browser_external_state(self) -> dict[str, bool]:
        """An external (non-pane) browser connection; `attached` means the user's own Chrome."""
        from pcode.browser import STATE

        # Only what `/browser off` can end; a session still closing after it is not offered.
        active = STATE.enabled and not STATE.pane
        return {"active": bool(active), "attached": bool(active and STATE.attach)}

    async def set_browser_pane(self, enabled: bool) -> dict[str, object]:
        """Enable or disable `/browser pane` agent control from Pcode.app's toolbar."""
        from pcode import remote_profile
        from pcode.browser import STATE

        lock = getattr(self, "_browser_pane_lock", None)
        if lock is None:
            lock = asyncio.Lock()
            self._browser_pane_lock = lock

        async with lock:
            command_idle = getattr(self, "command_idle", None)
            was_idle = command_idle.is_set() if command_idle is not None else False
            if command_idle is not None:
                command_idle.clear()
            try:
                return await self._set_browser_pane_locked(bool(enabled), remote_profile, STATE)
            finally:
                if command_idle is not None and was_idle:
                    command_idle.set()

    async def _set_browser_pane_locked(
        self, want: bool, remote_profile, state
    ) -> dict[str, object]:
        if want:
            if state.enabled and state.pane:
                self.view.session_changed()
                return {"ok": True, "enabled": True}
            if remote_profile.active() is not None:
                msg = "Side-pane browser is unavailable on remote hosts."
                self.view.warning(msg)
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": msg}
            extensions = getattr(self, "extensions", None)
            if extensions is not None and "browser" in getattr(extensions, "disabled", ()):
                msg = "The browser extension is disabled in this session."
                self.view.warning(msg)
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": msg}
            if state.enabled or state.session is not None:
                msg = (
                    "Open /browser to disconnect the external browser first."
                    if state.enabled
                    else "The external browser is still closing; try again when this turn ends."
                )
                self.view.warning(msg)
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": msg}
            browser_action = getattr(self.view, "browser_action", None)
            if browser_action is None:
                msg = "The side-pane browser requires an attached Pcode.app window."
                self.view.warning(msg)
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": msg}
            try:
                open_result = await browser_action("open", {})
            except Exception as exc:  # noqa: BLE001
                msg = f"Side-pane browser error: {exc}"
                self.view.warning(msg)
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": msg}
            if not isinstance(open_result, dict) or not open_result.get("ok"):
                msg = str(
                    (open_result or {}).get("error")
                    if isinstance(open_result, dict)
                    else "Could not open side-pane browser."
                )
                self.view.warning(msg)
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": msg}
            try:
                self.request_extension_reload()
            except ValueError as exc:
                self.view.warning(str(exc))
                self.view.session_changed()
                return {"ok": False, "enabled": False, "error": str(exc)}
            state.pane = True
            state.enabled = True
            self.view.note(
                "Browser tools on for this conversation. Pages the model reads can act on "
                "whatever you log in to there."
            )
            if self.reload_requested:
                try:
                    await self.reload_extensions()
                except Exception as exc:  # noqa: BLE001 - roll back state if reload fails.
                    state.pane = False
                    state.enabled = False
                    self.view.error(error_message(exc), title="Reload failed")
                    self.view.session_changed()
                    return {"ok": False, "enabled": False, "error": error_message(exc)}
            self.view.session_changed()
            return {"ok": True, "enabled": True}

        if not (state.enabled and state.pane):
            self.view.session_changed()
            return {"ok": True, "enabled": False}
        try:
            self.request_extension_reload()
        except ValueError as exc:
            self.view.warning(str(exc))
            self.view.session_changed()
            return {"ok": False, "enabled": True, "error": str(exc)}
        state.enabled = False
        state.pane = False
        browser_action = getattr(self.view, "browser_action", None)
        if browser_action is not None:
            try:
                await browser_action("cancel_handoff", {})
            except Exception:  # noqa: BLE001 - best-effort UI cleanup on disable.
                pass
        self.view.note("Browser off; it closes as its tools leave.")
        if self.reload_requested:
            try:
                await self.reload_extensions()
            except Exception as exc:  # noqa: BLE001 - roll back state if reload fails.
                state.enabled = True
                state.pane = True
                self.view.error(error_message(exc), title="Reload failed")
                self.view.session_changed()
                return {"ok": False, "enabled": True, "error": error_message(exc)}
        self.view.session_changed()
        return {"ok": True, "enabled": False}

    def manage_sandbox(self, argument: str) -> None:
        """`/sandbox` shows status; `on`/`off` toggles this session; `default on|off` saves."""
        from pcode import sandbox

        parts = argument.split()
        if not parts:
            info = self._sandbox_state()
            state = (
                "on (locked by remote profile)"
                if info["locked"]
                else ("on" if info["enabled"] else "off")
            )
            default_label = "on" if info["default_enabled"] else "off"
            shell = info["backend"] or "unavailable (shell disabled when sandboxed)"
            if not info["shell_sandbox"]:
                shell = "off (sandbox.json)"
            lines = [
                f"Sandbox: {state} (default for new sessions: {default_label})",
                f"Shell backend: {shell}",
            ]
            if info["enabled"] and (
                mcp_note := sandbox.unsandboxed_mcp_note(info["unsandboxed_mcp_servers"])
            ):
                lines.append(mcp_note)
            if info["config_error"]:
                lines.append(f"Config error: {info['config_error']}")
            elif info["writable"]:
                lines.append("Writable:")
                lines.extend(f"  {root}" for root in info["writable"])
            lines.append("Toggle this session: /sandbox on | /sandbox off")
            lines.append("Change default: /sandbox default on | /sandbox default off")
            lines.append("Grant extra paths: /allow-writes [--project | --global] PATH")
            self.view.note("\n".join(lines))
            return
        if parts == ["on"]:
            self.set_sandbox(True)
            return
        if parts == ["off"]:
            self.set_sandbox(False)
            return
        if len(parts) == 2 and parts[0] == "default" and parts[1] in {"on", "off"}:
            self.set_sandbox_default(parts[1] == "on")
            return
        raise ValueError("Usage: /sandbox [on | off | default on | default off]")

    def set_thinking(self, mode: str) -> None:
        """Ask the provider for the readable thinking `mode` needs from the next request."""
        # A terminal from before the rename may still send `status-line`.
        mode = canonical("show_thinking", mode)
        if mode not in THINKING_MODES:
            return  # From a mismatched terminal over the host socket; keep the current mode.
        self.activity.thinking_mode = mode
        agent = getattr(self.runtime, "agent", None)
        if agent is not None and self.model and self._pending_failover_model is None:
            apply_thinking(agent, self.model, mode)

    async def query(self, name: str, *args):
        """One of QUERIES, for a terminal that cannot call the controller directly."""
        if name not in QUERIES:
            raise ValueError(f"Unknown query {name!r}.")
        result = getattr(self, name)(*args)
        if inspect.isawaitable(result):
            result = await result
        return result

    # --- Busy state ---

    def command_taken(self, name: str) -> bool:
        return name in TERMINAL_COMMANDS or self.registry.find(name) is not None

    def tasks(self) -> list[asyncio.Task]:
        work = (self.live_task, self.mcp_task, self.compact_task, self.login_task)
        return [task for task in work if task]

    def working(self) -> bool:
        """A turn, MCP work, or a history rewrite is running."""
        return any(not task.done() for task in self.tasks())

    def turn_running(self) -> bool:
        return self.live_task is not None and not self.live_task.done()

    async def idle(self) -> None:
        """Wait until nothing holds queued prompts back."""
        await self.command_idle.wait()
        await self.mcp_idle.wait()
        await self.compact_idle.wait()
        await self.handoff_idle.wait()

    @property
    def commands_pending(self) -> bool:
        return bool(self.pending_mcp or self.pending_model_command)

    def refresh_busy(self) -> None:
        """Busy while anything is queued, pending, or running."""
        self.activity.busy = bool(
            self.activity.queued_prompts or self.commands_pending or self.working()
        )

    # --- Shell waits ---

    def set_cancel_policy(self, policy: str) -> None:
        """Say what an abandoned shell wait should do to its command.

        Set before cancelling, because by the time the tool call sees
        `CancelledError` there is nothing left to tell it apart from any other
        cancellation. Reset to the safe default once the turn is over.
        """
        registry = getattr(self.runtime, "jobs", None)
        if registry is not None:
            registry.cancel_policy = policy

    def release_shell_waits(self) -> None:
        """Hand any foreground shell wait back to the model as a job handle.

        Steering is delivered at the next model request, and a wait on a slow
        command is what stands between now and that request. Ending the wait
        gets the message there promptly; the command itself is untouched.
        """
        registry = getattr(self.runtime, "jobs", None)
        if registry is not None:
            registry.release_waits()

    # --- Jobs ---

    def report_finished_jobs(self, job_id: str | None = None) -> list:
        """Announce job exits in scrollback, each one once. Returns those announced."""
        registry = getattr(self.runtime, "jobs", None)
        if registry is None:
            return []
        from pcode.shell import REDUCED_SHELL_OUTPUT

        finished = registry.take_announcements("ui", job_id)
        for job in finished:
            output, truncated = registry.read_output(job)
            if truncated:
                output = REDUCED_SHELL_OUTPUT + "\n" + output
            result = output + f"\n[{job.id} · {job.outcome()} · {format_duration(job.elapsed)}]"
            exit_code, status, failed = job_verdict(job.exit_code, job.stopped)
            event = JobFinished(
                "shell",
                f"{command_text(job.label())} → {job.id} · "
                + (job.outcome() if job.stopped else status or job.outcome()),
                failed=failed,
                exit_code=exit_code,
                elapsed_seconds=job.elapsed,
                command=command_text(job.command),
                result=command_text(result),
                purpose=command_text(job.purpose),
            )
            saved = getattr(self.runtime, "session", None)
            if saved is not None:
                saved.event(event, run_id=saved.tree.active or "")
            self.view.tool_result(event)
        return finished

    def report_delivered_job(self, job_id: str) -> None:
        """Write a job's exit where the call that collected it settled.

        The call's own row is left out of scrollback because the exit notice
        says the same thing. Holding that notice until idle would print it
        after the final answer, long after the model acted on the result.
        A job that is still running, or was already reported, prints nothing.
        """
        registry = getattr(self.runtime, "jobs", None)
        job = registry.get(job_id) if registry is not None else None
        if job is None or job.running or "ui" in job.announced:
            return
        # A suppressed row does not commit streamed prose; the notice must not
        # land ahead of text the model wrote before making the call.
        self.view.finish_text()
        self.report_finished_jobs(job_id)

    def wake_prompt(self) -> str | None:
        """The turn a finished job starts on its own, or None when nothing should.

        Only a job the model launched and expects to hear about wakes it: one
        it backgrounded, or was handed a handle for when a wait ended early.
        An adopted job belongs to a model that is gone. The text is exactly
        the notice the model would have received at its next request, so
        waking costs a request, never a different conversation. Called while
        idle: a job that ended mid-turn after the last request is included,
        because nothing else is going to deliver it.
        """
        registry = getattr(self.runtime, "jobs", None)
        if registry is None or not self.model:
            return None
        wakeable = [
            job
            for job in registry.jobs.values()
            if not job.running
            # A stop is the user's or the model's own doing, not news to act on.
            and not job.stopped
            and not job.adopted
            and "model" not in job.announced
            and registry.announceable(job)
        ]
        if not wakeable:
            return None
        if load_preferences().get("job_wake", SETTINGS["job_wake"].default) != "on":
            return None
        from pcode.job_notices import notice_for

        for job in wakeable:
            job.announced.add("model")
        return "\n\n".join(notice_for(registry, job) for job in wakeable)

    # --- Sending ---

    def submit(
        self,
        text: str,
        mode: str,
        *,
        owner: MessageOwner | None = None,
        source: str = "",
    ) -> None:
        """Queue a message for the model, sent the way `mode` says.

        `steering` joins the running turn at its next request, `queue` waits
        for it to end, `interrupt` cancels it, and `shell` runs a `!command`
        in turn, never as steering: its result rides the next request rather
        than being spliced into a running one. `owner` hears when it starts
        (for steering, when it joins a running turn), or that it was dropped.
        """
        if (
            self.conductor_mode
            and _coordination_notice(text, mode, source)
            and self.prompts.coordination_notice_waiting()
        ):
            # One check covers all pending requests, regardless of which ID woke us.
            if owner is not None:
                owner.dropped()
            return
        self._cancel_auth_watch()
        if mode == "steering" and prompt_target(text)[0] is not None:
            # A turn cannot change models mid-request: a prompt naming one gets
            # its own turn on it, never spliced into one that starts first.
            mode = "queue"
        if mode == "interrupt" and self.turn_running():
            self.clear_queue()
            self.interrupt_pending = True
            # The user is redirecting the model, not cancelling its work: an
            # in-flight shell wait is abandoned, and its command keeps running
            # under its job id.
            self.set_cancel_policy("detach")
            if not self.live_task.cancelling():
                self.live_task.cancel()
        self.prompts.put(text, mode, owner=owner, source=source)
        # Set immediately so Enter + Ctrl+C in one input batch cancels the
        # pending request rather than clearing the user's draft.
        self.activity.busy = True
        if mode == "steering" and self.turn_running():
            # Queued above, released here: the wait returns its handle and the
            # next model request carries this message.
            self.release_shell_waits()

    def _agent_label(self) -> str:
        """What the current model's provider is called, for a turn it started itself."""
        from pcode.models import PROVIDERS

        provider = (self.model or "").partition(":")[0]
        return PROVIDERS.get(provider, "Model")

    @staticmethod
    def _login_needs_secret_prompt(source: str | None) -> bool:
        return source == "antigravity" or (
            bool(source) and "@" in source and not source.startswith("openai-codex@")
        )

    def _login_runs_beside(self) -> bool:
        """Whether other work or queued prompts mean a sign-in must run beside them."""
        other_working = any(
            task is not self.login_task and not task.done() for task in self.tasks()
        )
        return other_working or bool(self.activity.queued_prompts)

    def _model_matches_login_source(self, spec: str) -> bool:
        """Whether `spec` uses the same provider (and profile, if scoped) as `_login_source`."""
        from pcode.accounts import account_provider, parse_model_spec

        parsed = parse_model_spec(spec)
        if not self._auth_provider_matches(parsed.provider, self._login_source):
            return False
        source = self._login_source or ""
        if "@" in source:
            source_provider, _, source_profile = source.partition("@")
            if account_provider(parsed.provider) != account_provider(source_provider):
                return False
            return parsed.is_wildcard or parsed.profile == source_profile
        return parsed.profile is None or parsed.is_wildcard

    def _should_cancel_blocking_login(self, text: str) -> bool:
        """Whether an incoming command switches away from a blocking sign-in."""
        if not self._login_blocking or self.login_task is None or self.login_task.done():
            return False
        parts = text.strip().split(maxsplit=1)
        if not parts:
            return False
        name = parts[0]
        arg = parts[1].strip() if len(parts) > 1 else ""
        if name == "/login":
            target = self.logins.resolve_target(arg)
            if target is None or target == self._login_source:
                return False
            # Don't cancel a waiting browser sign-in if the incoming interactive
            # sign-in will be refused because prompts or other work are queued.
            if self._login_needs_secret_prompt(target) and self._login_runs_beside():
                return False
            return True
        if name == "/model" and arg:
            from pcode.models import has_provider

            if len(arg.split()) == 1 and has_provider(arg):
                return not self._model_matches_login_source(arg)
        return False

    def command(self, text: str, tag: object = None) -> None:
        """Queue a slash command; `tag` travels with it back to the terminal."""
        if self._should_cancel_blocking_login(text):
            assert self.login_task is not None
            if not self.login_task.cancelling():
                self.login_task.cancel()
        idle = not self.activity.busy and not self.activity.queued_prompts
        self.commands.put_nowait((self.prompts.generation, text, idle, tag, _now()))
        self.command_idle.clear()
        if text.split()[0] in MODEL_COMMANDS:
            self.pending_model_command += 1
            self.activity.busy = True
        if mcp_enable(text):
            self.hold_later_steering()
            self.pending_mcp += 1
            # Enter + Ctrl+C in one input batch must cancel activation before
            # its command worker has had a chance to start OAuth.
            self.activity.busy = True

    def command_started(self, text: str) -> None:
        """A command from `command` is being handled: it no longer holds the session busy."""
        if text.split()[0] in MODEL_COMMANDS:
            self.pending_model_command -= 1
        elif mcp_enable(text):
            self.pending_mcp -= 1
        else:
            return
        self.refresh_busy()

    def command_finished(self) -> None:
        if self.commands_pending:
            self.activity.busy = True
        if self.commands.empty() and not self.startup_commands:
            self.command_idle.set()

    # --- Stopping ---

    def take_typed(self) -> list[tuple[str, str]]:
        """The messages and slash commands the user left waiting, in the order they
        were sent, for the host this session moves into: `(text, mode)`, with
        `COMMAND_MODE` for a command. Job wake-ups and continues stay behind:
        the host makes its own."""
        held, self.held_commands = self.held_commands, []
        while not self.commands.empty():
            held.append(self.commands.get_nowait())
        typed = [
            (sent_at, text, COMMAND_MODE)
            for generation, text, _idle, tag, sent_at in held
            if generation == self.prompts.generation and tag is not HANDOFF_TAG
        ]
        self.command_idle.set()
        typed += [
            (sent_at, text, mode)
            for text, mode, sent_at in self.prompts.take_all()
            if mode not in ("wake", "continue", "provider_wake")
        ]
        # Stable: commands and messages each keep their own queue's order.
        typed.sort(key=lambda item: datetime.fromisoformat(item[0]))
        return [(text, mode) for _sent_at, text, mode in typed]

    def clear_queue(self) -> None:
        """Drop every queued message and pending command, saying what went."""
        self.startup_commands.clear()
        if self.commands.empty():
            self.command_idle.set()
        if self.pending_mcp:
            self.view.warning("Pending MCP enable command cancelled.")
            self.pending_mcp = 0
        if self.pending_model_command:
            self.view.warning("Pending model command cancelled.")
            self.pending_model_command = 0
        if count := self.prompts.clear():
            self.view.note(f"Cleared {count} queued message(s).")
        if self.steering_before_mcp is not None:
            self.steering_before_mcp = 0

    def cancel(self) -> None:
        """Ctrl+C: clear the queue and stop what is running."""
        self.interrupt_pending = False
        self.clear_queue()
        clear_wake = getattr(self.runtime, "clear_provider_wake", None)
        if callable(clear_wake):
            clear_wake(quarantine=True)
        active = [task for task in self.tasks() if not task.done()]
        # A sign-in waiting beside a turn is not what Ctrl+C aims at: it
        # carries on, and goes with the next Ctrl+C once nothing else runs.
        if any(task is not self.login_task for task in active):
            active = [task for task in active if task is not self.login_task]
        # Ctrl+C means "stop working", so a command the turn is waiting on is
        # stopped with it. A typed follow-up takes the other branch and only
        # abandons the wait. Either way a job the model explicitly backgrounded
        # keeps running: nothing is waiting on it to abandon.
        self.set_cancel_policy("stop")
        if active:
            # Repeated interrupts must not interrupt persistence/auth cleanup.
            # Side questions are deliberately parallel: an interrupt aimed at
            # the turn must not also throw away work the turn is not doing.
            for task in active:
                if not task.cancelling():
                    task.cancel()
            # A side thread's summary is not such work: it is a message on its
            # way to the model, which would start a turn right after this stop.
            self.cancel_summaries()
        # Nothing in the foreground: stop what runs beside it, each one saying so.
        elif not (self.cancel_asides() + self.cancel_background_rename()):
            self.activity.busy = False
            # A command that ended the session cancels nothing the user ran.
            if self.running:
                self.view.cancelled()

    def cancel_all(self) -> None:
        """The session is ending: stop what Ctrl+C would, and a sign-in it spares."""
        self._cancel_auth_watch()
        if not self.running and self.runtime is not None:
            self.runtime.interrupt_cancel = True
        self.cancel()
        if self.login_task is not None:
            self.login_task.cancel()

    def _cancel_auth_watch(self) -> None:
        task, self._auth_watch_task = self._auth_watch_task, None
        if task is not None and not task.done():
            try:
                current = asyncio.current_task()
            except RuntimeError:
                current = None
            if task is not current:
                task.cancel()

    def dismiss_auth_retry(self) -> None:
        """Stop auto-continuing after the user dismisses an auth failure notice."""
        self._cancel_auth_watch()

    @staticmethod
    def _auth_provider_matches(failed_provider: str, login_source: str | None) -> bool:
        if not failed_provider or not login_source:
            return False
        if failed_provider == login_source:
            return True
        from pcode.accounts import account_provider

        failed_base, failed_sep, _ = failed_provider.partition("@")
        if failed_sep:
            return False
        login_base, _, _ = login_source.partition("@")
        norm_failed = account_provider(failed_base)
        norm_login = account_provider(login_base)
        return bool(norm_failed) and norm_failed == norm_login

    def _can_auto_continue_auth(self, login_source: str | None) -> bool:
        return (
            not self.closing()
            and self.running
            and self.activity.turn_outcome == "failed"
            and self._auth_provider_matches(self.activity.failed_auth_provider, login_source)
            and not self.working()
            and not self.activity.queued_prompts
            and not self.commands_pending
            and self.login_task is None
        )

    def _start_auth_watch(self, provider: str) -> None:
        """Watch Google Cloud ADC on disk while parked on a RefreshError."""
        self._cancel_auth_watch()
        if (
            provider != "google-cloud"
            or not self.running
            or self.closing()
            or not self.model
            or not hasattr(self.runtime, "resend_prompt")
        ):
            return
        from pcode.google_cloud_login import adc_file_stamp

        initial_stamp = adc_file_stamp()
        self._auth_watch_task = asyncio.create_task(self._watch_google_cloud_adc(initial_stamp))

    async def _watch_google_cloud_adc(self, initial_stamp: tuple[int, int] | None) -> None:
        from pcode.google_cloud_login import adc_file_stamp, reset_google_cloud_credentials

        loop = asyncio.get_running_loop()
        deadline = loop.time() + AUTH_WATCH_MAX_SECONDS
        try:
            while loop.time() < deadline:
                await asyncio.sleep(AUTH_WATCH_POLL_SECONDS)
                if not self._can_auto_continue_auth("google-cloud"):
                    return
                current = adc_file_stamp()
                if current is None or current == initial_stamp:
                    continue
                if AUTH_WATCH_SETTLE_SECONDS > 0:
                    await asyncio.sleep(AUTH_WATCH_SETTLE_SECONDS)
                if not self._can_auto_continue_auth("google-cloud") or adc_file_stamp() is None:
                    return
                agent = getattr(self.runtime, "agent", None)
                if agent is not None:
                    reset_google_cloud_credentials(agent.model)
                await self.refresh_live_model_async(changed_provider="google-cloud")
                if not self._can_auto_continue_auth("google-cloud"):
                    return
                # Nothing in the transcript said a sign-in happened (it ran in
                # another terminal), so say why the turn is starting again.
                self._auto_continue_after_auth(
                    "Google Cloud credentials refreshed; retrying the last request."
                )
                return
        except asyncio.CancelledError:
            raise
        finally:
            if self._auth_watch_task is asyncio.current_task():
                self._auth_watch_task = None

    def _auto_continue_after_auth(self, message: str = "") -> bool:
        """Retry the failed turn once its provider is signed in again.

        After `/login` the sign-in's own "Signed in" note already explains the
        retry, and the retried turn marks itself (a continuation divider in the
        app, the prompt echoed again in the terminal), so `message` is only for
        a sign-in that happened out of sight.
        """
        if not self.model or not hasattr(self.runtime, "resend_prompt"):
            return False
        try:
            self.continue_turn("", before_queue=True)
        except ValueError:
            return False
        self.activity.failed_auth_provider = ""
        if message:
            self.view.note(message)
        return True

    def cancel_asides(self) -> int:
        """Stop the running side questions and summaries alone; a running turn carries on."""
        if stopped := self.asides.cancel():
            self.view.note(f"Stopped {stopped} side question(s).")
        return stopped + self.cancel_summaries()

    def cancel_summaries(self) -> int:
        """Stop the side-thread summaries still being written; returns how many."""
        return sum(task.cancel() for task in list(self._summaries) if not task.cancelling())

    @property
    def summarizing(self) -> bool:
        return bool(self._summaries)

    def cancel_background_rename(self) -> bool:
        """Ctrl+C with no turn running: a bare /rename's request is what is left to stop."""
        if stopped := self.cancel_rename():
            self.view.note("Stopped asking the model for a name.")
        return stopped

    # --- Moving to another process: /detach mid-turn, a restart ---

    async def settle_for_handoff(self) -> bool:
        """Stop so another process can carry this session on; True if a turn was interrupted.

        The running turn stops at its last checkpoint, as Ctrl+C stops it, and
        the next process picks it up with `/continue` (`continue_interrupted`).
        Compaction is waited for, in a turn or beside one: thrown away, it
        would be paid for twice. Side questions, side-thread summaries, MCP
        work and a sign-in don't move, so they stop. Queued messages and
        commands stay queued, and `handoff_idle` holds them back from starting
        here, for the caller to take (`take_typed`) or, should the move fail,
        to release with `resume_here`.
        """
        self.handoff_idle.clear()
        if self.compact_task is not None and not self.compact_task.done():
            self.view.note("Waiting for compaction to finish before moving.")
            await asyncio.wait({self.compact_task})
        if self.turn_running() and not self.turn_compaction_idle.is_set():
            self.view.note("Waiting for the turn's compaction to finish before moving.")
            await self.turn_compaction_idle.wait()
        interrupted = False
        live = None
        if self.turn_running():
            live = self.live_message
            # A `!command`, or Antigravity's own wake-up, has no request to continue.
            interrupted = self.live_mode not in ("shell", "provider_wake")
            # The queue stays: a failed turn would otherwise clear it (`turn_ended`).
            self.interrupt_pending = True
            # As Ctrl+C: a command the turn waits on stops with it, so the
            # continued turn never finds a twin of the one it starts again.
            if self.runtime is not None:
                self.runtime.interrupt_cancel = True
            self.set_cancel_policy("stop")
            if not self.live_task.cancelling():
                self.live_task.cancel()
        # Until `consume` is between messages, `after_turn` included. A message
        # waiting on a reload (`apply_pending_reload`) is put back, not started.
        await self.turn_idle.wait()
        if live is not None and isinstance(live[2], GuardedMessageOwner):
            # Neither replay nor automatic /continue carries the guard to another host.
            interrupted = False
        elif live is not None and self._never_recorded(live):
            # Cancelled before its turn was journaled: nothing to `/continue`,
            # so the prompt itself goes back to the front of the queue.
            text, mode, _owner, _active, source = live
            if mode in RESENT_MODES:
                # Without its owner: a headless sender was told this turn
                # started and then (`after_turn`) that it was cancelled, which
                # is its result. Telling it again would break "exactly once",
                # and where the message runs next nobody answers it.
                self.prompts.put(text, mode, first=True, source=source)
                self.activity.busy = True
                interrupted = False
        self.cancel_asides()  # Summaries too.
        work = [task for task in (self.mcp_task, self.login_task) if task and not task.done()]
        for task in work:
            task.cancel()
        await asyncio.gather(*work, return_exceptions=True)
        return interrupted

    def _active_node(self) -> str | None:
        return getattr(getattr(self.runtime, "tree", None), "active", None)

    def _never_recorded(self, live: tuple) -> bool:
        """Whether the message `live` describes stopped before its turn reached the journal."""
        return self._active_node() == live[3]

    def resume_here(self, interrupted: bool) -> None:
        """A move `settle_for_handoff` prepared did not happen: carry on in this process."""
        self.handoff_idle.set()
        if interrupted:
            self.continue_interrupted()

    def continue_interrupted(self) -> bool:
        """`/continue` the turn a move or restart stopped, ahead of anything queued.

        Only a turn that did stop short: one that completed meanwhile is left
        alone, where `/continue` would answer it a second time.
        """
        if not interrupted_turn(self.runtime):
            return False
        try:
            self.continue_turn("", before_queue=True)
        except ValueError as error:  # SessionError too: nothing to resend.
            self.view.warning(f"Could not continue the interrupted turn: {error}")
            return False
        self.view.note("Continuing the interrupted turn from its last checkpoint.")
        return True

    def _steering_limit(self) -> int | None:
        # Like queued prompts, steering sent after MCP work waits for it, so
        # "/mcp enable x" then "use x" reaches the model with x's tools.
        if self.mcp_task is None and not self.pending_mcp:
            return None
        return self.steering_before_mcp

    def has_steering(self) -> bool:
        """Peek at deliverable input without consuming, displaying, or journaling it."""
        limit = self._steering_limit()
        return self.prompts.steering() > 0 and (limit is None or limit > 0)

    def take_steering(self, *, defer_commit: bool = False) -> list[Steer]:
        """The runtime's hook: steering messages for the next model request."""
        limit = self._steering_limit()
        messages = self.prompts.take_steering(limit, keep_visible=defer_commit)
        self.steering_before_mcp = None if limit is None else limit - len(messages)
        if not defer_commit:
            self.commit_steering(messages, clear_visible=False)
        return messages

    def commit_steering(self, messages: list[Steer], *, clear_visible: bool = True) -> None:
        """Display steering messages in the transcript and clear their pending pills."""
        for steer in messages:
            # The send time is for the runtime's journal; the view gets text.
            text = str(steer)
            if clear_visible:
                self.prompts.finish_visible_steering(text)
            self.activity.start_prompt(text)
            source = getattr(steer, "source", "")
            if source:
                self.view.user(text, source=source)
            else:
                self.view.user(text)
        if messages:
            self.view.redraw()

    def turn_ended(self, success: bool, *, preserve_queue: bool = False) -> None:
        """A failed interactive turn drops follow-ups that may depend on it."""
        if not success and not self.interrupt_pending and not preserve_queue:
            self.clear_queue()
        self.interrupt_pending = False
        self.refresh_busy()

    async def consume_commands(self) -> None:
        """Run slash commands one at a time, in the order they were sent."""
        while self.running:
            if self.held_commands:
                item = self.held_commands.pop(0)
            else:
                item = await self.commands.get()
            if not self.handoff_idle.is_set():
                # The session is moving (`settle_for_handoff`): the command
                # goes with it (`take_typed`), or runs here once it stays.
                self.held_commands.insert(0, item)
                await self.handoff_idle.wait()
                continue
            generation, text, submitted_idle, tag, _sent_at = item
            name = text.split(maxsplit=1)[0]
            try:
                if name not in FRONTEND_COMMANDS and not self.ready.is_set():
                    # Keep consuming frontend-only commands while backend
                    # commands wait, preserving their order for readiness.
                    self.startup_commands.append(item)
                    continue
                if name in FRONTEND_COMMANDS or self.dispatchable(generation, name):
                    self.command_started(text)
                    await self.dispatch(text, idle=submitted_idle, tag=tag)
            except Exception as error:
                self.command_failed(name, error)
            finally:
                self.command_finished()
            # Every command taken off the queue reports here, dropped or not:
            # a host's `run` caller waits for exactly this.
            await self.view.after_command(tag)

    def dispatchable(self, generation: int, name: str) -> bool:
        """Whether a session command dequeued now should run; says why when it should not."""
        if generation != self.prompts.generation:
            return False  # Ctrl+C cleared the queue it was sent in.
        if self.startup_error is not None and name not in RECOVERY_COMMANDS:
            self.view.warning(STARTUP_FAILED)
            return False
        return True

    async def dispatch(self, text: str, *, idle: bool, tag: object = None) -> None:
        """Run one slash command: the session's own here, anything else in the terminal.

        `idle` says whether the session was idle when it was sent: /compact or
        /continue sent then runs ahead of prompts queued behind it since.
        """
        name = text.split(maxsplit=1)[0]
        before_queue = name in MODEL_COMMANDS and idle and not self.working()
        # `/new PROMPT` leaves this conversation alone, and bare `/agents` opens
        # the terminal's worker viewer, so neither runs on the session controller.
        background = background_prompt(text) is not None
        terminal_only = background or bare_agents(text)
        if (
            name in IDLE_COMMANDS
            and (self.activity.busy or self.activity.queued)
            and not before_queue
            and not background
        ):
            others = [t for t in self.tasks() if t is not self.login_task and not t.done()]
            if self.login_task is not None and not (others or self.activity.queued):
                # What holds the session is a sign-in left waiting after its turn.
                self.view.warning(
                    f"{name} is unavailable while a sign-in waits in the browser. "
                    "Finish it, or cancel it with Ctrl+C, then retry."
                )
            else:
                self.view.warning(
                    f"{name} is unavailable while working. "
                    "Cancel with Ctrl+C or wait for the run to finish, then retry."
                )
        elif terminal_only or self.registry.find(name) is None:
            await self.view.run_command(text, idle=idle, tag=tag)
        else:
            # The terminal needs the tag for any popup the command opens.
            self.view.command_started(tag)
            try:
                await self.run_command(text, before_queue=before_queue)
            finally:
                self.view.command_finished()
        await self.follow_up(tag)
        self.view.session_changed()

    async def follow_up(self, tag=None) -> None:
        """Do what the command just handled asked for once its handler returned."""
        if self.job_requested is not None:
            await self.perform_job()
        if self.skill_requested is not None:
            if self.skill_mcp_requested is not None:
                skill, names = self.skill_mcp_requested
                self.skill_mcp_requested = None
                # Started before the prompt is queued: the consumer then waits
                # for it on mcp_idle.
                self.start_skill_mcp(skill, names)
            prompt, self.skill_requested = self.skill_requested, None
            queued, self.skill_queued = self.skill_queued, False
            # Queued like a typed message so send mode, steering, and
            # cancellation keep their usual meaning.
            mode = "queue" if queued else load_preferences().get("send_mode", "steering")
            self.prompts.put(prompt, mode)
            self.activity.busy = True
        if self.mcp_defaults_requested:
            self.start_mcp_defaults()
        # Not once the terminal shows another controller (/detach, /attach):
        # they share its activity, which this would reset under the new one.
        if not self.running and not self.superseded:
            self.cancel_all()
            if active := self.tasks():
                await asyncio.gather(*active, return_exceptions=True)
        if self.reload_requested:
            await self.reload_extensions()
        elif self.reload_pending and not (self.activity.busy or self.activity.queued_prompts):
            # Deferred by busy work that was not a turn, which `consume` would wait out.
            await self.apply_pending_reload()
        if self.login_requested:
            await self.perform_login(tag)
        if self.logout_requested:
            await self.logins.perform_logout()

    async def perform_login(self, tag=None) -> None:
        """Run the requested sign-in as cancellable work, so Ctrl+C abandons it.

        Waiting on a browser holds the session busy, which is what routes
        Ctrl+C to `cancel` rather than to the draft. A cancelled sign-in ends
        here; only the command loop's own cancellation propagates.

        Sent while a turn or other work runs, the sign-in waits beside it
        instead, so switching accounts never stops a long turn: the command
        loop carries on, and the turn's next request uses the new login (see
        `Logins`). Ctrl+C stops that work first and the sign-in once it is all
        that is left (`cancel`).
        """
        # Taken here, not in the task: a Ctrl+C landing before the task's first
        # step must still consume the request, or the next command would rerun it.
        source, self.login_requested = self.login_requested, None
        had_auth_watch = self._auth_watch_task is not None and not self._auth_watch_task.done()
        self._cancel_auth_watch()
        if self.login_task is not None and self.login_task.done():
            self.login_task = None
            self._login_source = None
        # Queued prompts count: the next turn would otherwise wait on the browser.
        beside = self._login_runs_beside()
        needs_secret_prompt = self._login_needs_secret_prompt(source)
        if self.login_task is not None:
            if source == self._login_source:
                # Both flows wait on a browser, and Codex's on a fixed local port.
                how = "press Ctrl+C once nothing else runs" if beside else "press Ctrl+C to cancel"
                self.view.warning(
                    f"A sign-in is already waiting in the browser. Finish it, or {how}."
                )
                return
            if needs_secret_prompt and beside:
                self.view.warning(
                    "Wait for active work and queued messages to finish before running "
                    f"/login {source} (it opens an interactive entry prompt)."
                )
                return
            # Switching providers/accounts: cancel the previous waiting sign-in so
            # its browser flow/subprocess cleans up before starting the new one.
            previous = self.login_task
            if not previous.cancelling():
                previous.cancel()
            await asyncio.gather(previous, return_exceptions=True)
            if self.login_task is previous:
                self.login_task = None
                self._login_source = None
            beside = self._login_runs_beside()
        should_auto_continue = (
            not beside
            and self.activity.turn_outcome == "failed"
            and self._auth_provider_matches(self.activity.failed_auth_provider, source)
        )
        if needs_secret_prompt and beside:
            self.view.warning(
                "Wait for active work and queued messages to finish before running "
                f"/login {source} (it opens an interactive entry prompt)."
            )
            return
        task = asyncio.create_task(self.logins.perform_login(source, beside=beside))
        self.login_task = task
        self._login_source = source
        self.activity.busy = True
        if beside:
            task.add_done_callback(self._login_finished)
            return
        self._login_blocking = True
        if tag is not None:
            self.view.command_started(tag)
        try:
            await asyncio.wait({task})
        except asyncio.CancelledError:
            task.cancel()
            raise
        finally:
            self._login_blocking = False
            if tag is not None:
                self.view.command_finished()
            if self.login_task is task:
                self.login_task = None
                self._login_source = None
            self.refresh_busy()
        continued = False
        if not task.cancelled():
            succeeded = bool(task.result())
            if succeeded and should_auto_continue and self._can_auto_continue_auth(source):
                continued = self._auto_continue_after_auth()
        if not continued and had_auth_watch and self._can_auto_continue_auth("google-cloud"):
            self._start_auth_watch("google-cloud")

    def _login_finished(self, task: asyncio.Task) -> None:
        """A sign-in that ran beside other work ended: nothing awaits it to settle it."""
        if self.login_task is task:
            self.login_task = None
            self._login_source = None
        self.refresh_busy()
        if not task.cancelled() and (error := task.exception()) is not None:
            self.command_failed("/login", error)

    async def run_command(self, text: str, *, before_queue: bool = False) -> None:
        """Run one of the session's own commands; a handler may be sync or async."""
        parts = text.strip().split(maxsplit=1)
        command = self.registry.find(parts[0])
        argument = parts[1].strip() if len(parts) > 1 else ""
        try:
            if argument and not command.free_arguments and argument not in command.arguments:
                usage = "|".join(command.arguments)
                raise ValueError(f"Usage: {command.name}" + (f" [{usage}]" if usage else ""))
            if before_queue:
                result = command.handler(argument, before_queue=True)
            else:
                result = command.handler(argument)
            if inspect.isawaitable(result):
                await result
        except ValueError as error:
            self.view.error(str(error))

    # --- Turns ---

    def on_provider_wake(self) -> None:
        """Queue a continuation turn when `agy` wakes up on its own between turns."""
        if not self.running or self.closing() or self.superseded:
            return
        if "provider_wake" in self.activity.queued_modes:
            return
        self.submit(f"{self._agent_label()} background work", "provider_wake")

    async def consume(self) -> None:
        """Run queued messages one at a time, each once nothing holds the queue."""
        self._consume_task = asyncio.current_task()
        # A restart after a crash (`SessionHost._run_loop`): what the dead
        # loop fetched but never acted on goes first, not lost.
        self.prompts.requeue_fetched()
        await self.ready.wait()
        while self.running:
            await self.idle()
            item = await self.prompts.get()
            _generation, text, mode, owner, _sent_at, source = item
            if self.startup_error is not None:
                self.clear_queue()
                if owner is not None:
                    owner.dropped()
                self.activity.busy = False
                self.view.warning(STARTUP_FAILED)
                continue
            await self.idle()
            if not self.running:
                return
            if not self.prompts.current(item):
                # Cancelled while waiting for a command/modal. Fetched before
                # the clear, so the clear could not say so to its owner.
                if owner is not None:
                    owner.dropped()
                continue
            self.prompts.taken()
            self.turn_idle.clear()
            try:
                if not await self._run_message(text, mode, owner, source=source):
                    return
            except BaseException:
                # The loop is dying with this message half run: its waiting
                # caller is told, not left hanging for an `after_turn` that
                # will never come. A stopping session tells it its own way.
                if owner is not None and self.running:
                    with suppress(Exception):
                        if isinstance(owner, GuardedMessageOwner):
                            owner.finished("failed")
                        else:
                            owner.dropped()
                raise
            finally:
                self.turn_idle.set()

    async def _run_message(
        self, text: str, mode: str, owner: MessageOwner | None, *, source: str = ""
    ) -> bool:
        """Run one message `consume` took off the queue; False once the owner is closing."""
        generation = self.prompts.generation
        await self.apply_pending_reload()
        if self.conductor_mode and _coordination_notice(text, mode, source):
            pending = await asyncio.to_thread(_coordination_pending)
            if not pending or generation != self.prompts.generation:
                if owner is not None:
                    owner.dropped()
                self.refresh_busy()
                self.view.session_changed()
                return True
        guarded = isinstance(owner, GuardedMessageOwner)
        if guarded and (generation != self.prompts.generation or not owner.can_start()):
            # Ctrl+C during reload also revokes a message already taken off the queue.
            owner.dropped()
            self.refresh_busy()
            self.view.session_changed()
            return True
        if not self.handoff_idle.is_set():
            # A move began while the reload or coordination check ran: carry the message.
            self.prompts.put(text, mode, first=True, owner=owner, source=source)
            return True
        self.live_message = (text, mode, owner, self._active_node(), source)
        if owner is not None:
            # Everything shown from here to `after_turn` is this message's.
            owner.started()
        success = True
        self.live_mode = mode
        try:
            continuing = mode == "continue"
            if mode == "shell":
                self.live_task = asyncio.create_task(self.run_shell(text))
                try:
                    success = await self.live_task
                except asyncio.CancelledError:
                    if self.closing():
                        return False
                    success = False
            elif not (continuing or self.model):
                self.view.preview_reply(text)
            else:
                wake = mode == "wake"
                provider_wake = mode == "provider_wake"
                if (
                    provider_wake
                    and not getattr(self.runtime, "has_provider_wake", lambda: False)()
                ):
                    # Model changed or a user turn already took over the wake.
                    self.refresh_busy()
                    return True
                if provider_wake:
                    self.activity.start_prompt(
                        self._agent_label(), kind="system", detail="Continuing from background work"
                    )
                elif wake:
                    label, detail = wake_row(text)
                    self.activity.start_prompt(label, kind="system", detail=detail)
                else:
                    self.activity.start_prompt(text)
                self.runtime.take_steering = self.take_steering
                self.runtime.commit_steering = self.commit_steering
                self.runtime.has_steering = self.has_steering
                self.live_task = asyncio.create_task(
                    self.run_turn(
                        "" if provider_wake else text,
                        continuing=continuing,
                        wake=wake,
                        provider_wake=provider_wake,
                        source=source,
                    )
                )
                try:
                    success = await self.live_task
                except asyncio.CancelledError:
                    # Cancellation before run_turn's first instruction.
                    if self.closing():
                        return False
                    success = False
                    self.activity.finish_prompt("cancelled")
                    self.activity.turn_outcome = "cancelled"
                    self.view.cancelled()
        except Exception as error:
            self.view.error(
                workspace_gone(self.workspace) or error_message(error), title="Agent failed"
            )
            self.activity.turn_outcome = "failed"
            auth_provider = reauth_provider_for_error(error, self.model) or ""
            self.activity.failed_auth_provider = auth_provider
            if auth_provider == "google-cloud":
                self._start_auth_watch(auth_provider)
            else:
                self._cancel_auth_watch()
            success = False
        finally:
            self.live_task = None
            self.live_mode = None
            self.live_message = None
        if self.closing():
            return False
        if guarded:
            # A background failure must not discard a user's independent prompts or
            # commands. Explicit cancellation has already cleared the queue in cancel().
            self.turn_ended(success, preserve_queue=True)
        else:
            self.turn_ended(success)
        await self.apply_pending_reload()
        self.view.session_changed()
        await self.view.after_turn()
        if guarded:
            owner.finished(self.activity.turn_outcome or ("done" if success else "failed"))
        return True

    async def stream_on(self, target: SideTarget, prompt: str, *, source: str = ""):
        """Stream a turn of `prompt` on `target` alone, from `$MODEL` or `+EFFORT`.

        The conversation keeps its own model: only this turn's requests go to
        `target`, and the next prompt is back where /model left it. Resolving
        happens here, inside the turn, so a bad name fails it like any other
        turn failure.
        """
        if not prompt:
            raise ValueError("Nothing to send after the model; add the prompt after it.")
        self.check_effort(target)
        options = await self.target_options(target)
        if source:
            options["source"] = source
        if "model" in options:
            self.view.note(
                f"This prompt runs on {target.model}"
                + (f" at {target.effort} effort" if target.effort else "")
                + f"; the conversation stays on {self.model}. Another model starts "
                "without the conversation's prompt cache, so it pays for the whole prompt."
            )
        elif target.effort:
            self.view.note(f"This prompt runs at {target.effort} effort.")
        async with aclosing(self.runtime.stream(prompt, **options)) as stream:
            async for event in stream:
                yield event

    async def run_turn(
        self,
        text: str,
        *,
        continuing: bool = False,
        wake: bool = False,
        provider_wake: bool = False,
        source: str = "",
    ) -> bool:
        """Run a turn: `continuing` asks again from the last checkpoint, `wake` is one
        a finished job started, and `provider_wake` drains unsolicited post-turn
        updates from a provider (`agy acp`) without sending a new prompt."""
        runtime = self.runtime
        continue_kind = ""
        if provider_wake:
            continue_kind = "background"
        elif continuing:
            kind_fn = getattr(runtime, "continue_kind", None)
            continue_kind = kind_fn() if callable(kind_fn) else "checkpoint"
        source_kw = {"source": source} if source else {}
        if continue_kind:
            self.view.turn_started(
                "" if provider_wake else text,
                echo=not (wake or provider_wake),
                continuation=True,
                continue_kind=continue_kind,
                **source_kw,
            )
        else:
            self.view.turn_started(text, echo=not wake, **source_kw)
        if provider_wake:
            self.activity.start_prompt(
                self._agent_label(), kind="system", detail="Continuing from background work"
            )
        elif wake:
            # Scrollback already carries the job's summary line; the prompt is
            # pcode's, so it is labelled as system work rather than quoted.
            label, detail = wake_row(text)
            self.activity.start_prompt(label, kind="system", detail=detail)
        else:
            self.activity.start_prompt(text)
        self.activity.status = "Waiting for model…"

        def compaction_notice(text):
            # The sentence goes to scrollback; the status row keeps to a phase
            # (see `status_parts`), and the model has the turn once it is done.
            starting = text.startswith("Compacting")
            self.activity.status = "Compacting context…" if starting else "Waiting for model…"
            # A move to another process waits for it rather than throwing it away.
            (self.turn_compaction_idle.clear if starting else self.turn_compaction_idle.set)()
            self.view.note(text)

        runtime.compaction_notice = compaction_notice
        runtime.record_settings = self._record_settings
        # Read at each turn, so a /model or /team between turns reaches the next one.
        runtime.team = self.team

        def retry_notice(text):
            # Separate abandoned partial text/thinking from the next attempt.
            self.activity.status = f"Retrying · {text}"
            self.view.turn_retry(text)

        turn_generation = self._model_generation
        if hasattr(runtime, "retry_notice"):
            runtime.retry_notice = retry_notice
        if hasattr(runtime, "failover_activated"):

            def failover_activated(from_spec: str, to_spec: str) -> None:
                if self._model_generation != turn_generation:
                    return
                if not to_spec or to_spec == self.model:
                    return
                if self._pending_failover_model is not None:
                    _, _, previous_model, previous_fallback = self._pending_failover_model
                else:
                    previous_model = self.model
                    previous_fallback = self.rate_limit_fallback_from
                self._pending_failover_model = (
                    from_spec,
                    to_spec,
                    previous_model,
                    previous_fallback,
                )
                self.model = to_spec
                self.session_effort = None
                self.rate_limit_fallback_from = from_spec
                self.view.session_changed()
                self.view.redraw()

            runtime.failover_activated = failover_activated
        if hasattr(runtime, "warning_notice"):
            runtime.warning_notice = self.view.warning
        if hasattr(runtime, "response_ended"):
            runtime.response_ended = self._response_ended
        if hasattr(runtime, "notice"):
            runtime.notice = self.view.note
        if hasattr(runtime, "retained_notice"):
            runtime.retained_notice = self.view.retained_note
        if hasattr(runtime, "title_notice"):
            runtime.title_notice = self.apply_provider_title
        if hasattr(runtime, "provider_wake_notice"):
            runtime.provider_wake_notice = self.on_provider_wake
        failure = None
        cancelled = False
        chosen, prompt = (
            (None, text) if continuing or wake or provider_wake else prompt_target(text)
        )
        # A `/model` during this turn says which model the rest of it is on.
        self.borrowed_turn = chosen
        stream_source = (
            runtime.stream("", provider_continuation=True)
            if provider_wake
            else self.stream_on(chosen, prompt, source=source)
            if chosen is not None
            else runtime.stream(None if continuing else text, **source_kw)
        )
        # A turn creates the session's journal on first use. Attached terminals
        # read it from disk (/tools, /diffs), so they need its path mid-turn,
        # not only once the turn ends.
        session = getattr(runtime, "session", None)
        journaled = session is not None
        # The title is asked for beside the first turn rather than after it: the
        # prompt alone names it as well as prompt and reply do, and a long turn
        # left the session untitled for minutes. A session that existed already
        # (resumed, or after a first turn that failed) is named from its first
        # prompt on disk.
        first_prompt = (
            prompt if session is None and not (continuing or wake or provider_wake) else None
        )
        if journaled:
            self.start_naming(first_prompt)
        try:
            # Inside the try: an Esc during a slow setup script still ends the turn.
            await self.restore_workspace()
            async with aclosing(stream_source) as stream:
                async for event in stream:
                    if not journaled and getattr(runtime, "session", None) is not None:
                        journaled = True
                        self.view.session_changed()
                        self.start_naming(first_prompt)
                    if isinstance(event, RunStatus):
                        self.activity.status = event.text
                    elif isinstance(event, TextDelta):
                        self.activity.status = "Responding…"
                    self.view.turn_event(event)
                    if (job_id := delivered_job(event)) is not None:
                        self.report_delivered_job(job_id)
        except asyncio.CancelledError:
            cancelled = True
        except Exception as error:
            failure = error
        finally:
            # A turn that ended before its first event opened the session all the same.
            if getattr(runtime, "session", None) is not None:
                self.start_naming(first_prompt)
            self.borrowed_turn = None
            self.turn_compaction_idle.set()
            self.view.turn_ended()
            # MCP work started beside the turn may outlast it.
            self.activity.status = self.mcp_status if self.mcp_task is not None else ""
        # Abandoning a wait is the exception, not the rule: restore the safe
        # default so the next Ctrl+C-free cancellation cannot kill a command.
        self.set_cancel_policy("detach")
        if self._pending_failover_model is not None and self._model_generation == turn_generation:
            from_spec, to_spec, previous_model, previous_fallback = self._pending_failover_model
            await self._adopt_failover_model(
                to_spec,
                from_spec=from_spec,
                previous_model=previous_model,
                previous_fallback=previous_fallback,
                generation=turn_generation,
            )
        outcome = "cancelled" if cancelled else "failed" if failure else "done"
        self.activity.finish_prompt(outcome)
        self.activity.turn_outcome = outcome
        if failure is not None:
            turn_model = chosen.model if chosen is not None and chosen.model else self.model
            auth_provider = reauth_provider_for_error(failure, turn_model) or ""
            self.activity.failed_auth_provider = auth_provider
            if auth_provider == "google-cloud":
                self._start_auth_watch(auth_provider)
            else:
                self._cancel_auth_watch()
        else:
            self.activity.failed_auth_provider = ""
            self._cancel_auth_watch()
        self._persist_session_context()
        self.report_finished_jobs()
        self.view.redraw()
        if cancelled:
            self.view.cancelled()
            # A cancelled turn used to take its commands with it. Say plainly
            # what survived, so "still running" is never a surprise.
            registry = getattr(runtime, "jobs", None)
            running = registry.running() if registry is not None else []
            if running:
                self.view.note(
                    f"{len(running)} command(s) still running: "
                    + ", ".join(f"[{job.id}] {job.label()}" for job in running[:3])
                    + ". Use /jobs to list or stop them."
                )
        elif failure:
            from pcode.diagnostics import stale_install

            self.view.error(
                workspace_gone(self.workspace) or error_message(failure), title="Agent failed"
            )
            if hint := stale_install():
                self.view.warning(hint)
        if (cancelled or failure) and runtime.session:
            # A cancel is something the user asked for, so it has nothing worth
            # pointing at. Name the traceback file rather than the directory it
            # sits in: the frames are the point of looking.
            # An expired sign-in says what to do in its own message and is
            # recovered from by signing in, so its frames add nothing.
            if failure and not self.activity.failed_auth_provider:
                from pcode.diagnostics import home_relative

                directory = runtime.session.directory
                errors = directory / "errors.log"
                target = errors if errors.exists() else directory
                self.view.note(f"Diagnostics: {home_relative(target)}")
            if runtime.recovery_blocked:
                self.view.warning(runtime.recovery_blocked)
        return not (cancelled or failure)

    async def run_shell(self, text: str) -> bool:
        """Run a `!command` the user typed and hand its result to the runtime.

        Output streams into the live command panel while it runs and is
        mirrored to scrollback when it ends. The model sees it on the next
        prompt, as a `shell` tool call, so ask a follow-up to discuss it.
        """
        # Lazy: pcode.shell pulls in the agent stack, which startup avoids.
        from pcode.shell import preview_text

        command = shell_command(text)
        assert command is not None
        # One id per run: the live preview times each command from when its
        # output first shows, so a reused id would let the next one skip the wait.
        call_id = f"shell_mode_{uuid4().hex[:12]}"
        cwd, env = (
            self.runtime.shell_environment()
            if hasattr(self.runtime, "shell_environment")
            else (self.workspace, None)
        )
        self.view.user(text)
        self.activity.start_prompt(text)
        self.activity.user_command = True
        self.activity.status = "Running command…"
        buffered = ""

        def show(chunk: str) -> None:
            nonlocal buffered
            buffered += chunk
            self.view.turn_event(CommandOutput(call_id, command, preview_text(buffered)))

        run = None
        try:
            run = await execute(command, cwd=cwd, env=env, on_output=show)
        except asyncio.CancelledError:
            pass
        except OSError as error:
            self.view.error(str(error), title="Command failed to start")
        finally:
            self.view.drop_output(call_id)
            self.activity.user_command = False
            self.activity.status = ""
        if run is None:
            self.activity.finish_prompt("cancelled")
            self.view.warning("Command cancelled; the model was not told about it.")
            self.view.redraw()
            return False
        self.view.shell_result(
            command, run.output, failed=run.failed, elapsed_seconds=run.elapsed_seconds
        )
        if hasattr(self.runtime, "record_shell"):
            visible = await self.runtime.record_shell(run)
            reduced = not isinstance(visible, str) or visible != run.tool_result()
            self.view.note(
                "The model sees this command and its "
                + ("reduced output" if reduced else "output")
                + " with your next message."
            )
        self.activity.finish_prompt("done")
        self.view.redraw()
        return True

    # --- Work beside the turn loop that holds queued prompts back ---

    def start_mcp_task(
        self,
        name,
        coroutine,
        *,
        status: str,
        cancelled: str,
        names: tuple[str, ...] | list[str] = (),
        quiet: bool = False,
        enabling_defaults: bool = False,
    ) -> None:
        """Run MCP work outside the model loop; queued prompts wait for it.

        A running turn carries on beside it and sees the change from its next
        model request. It keeps its status line and, should this fail, the
        messages queued behind it, which were not waiting on this change.
        """
        self.hold_later_steering()
        self.mcp_idle.clear()
        self.mcp_enabling = name
        self.mcp_status = status
        self._mcp_enabling_defaults = enabling_defaults
        self._mcp_enabling_names = set(names)
        beside_turn = self.turn_running()

        def finished(task):
            success = False
            try:
                task.result()
                success = True
            except asyncio.CancelledError:
                if quiet:
                    self.activity.flash(cancelled)
                else:
                    self.view.warning(cancelled)
            except Exception as error:
                if quiet:
                    self._record_quiet_mcp_error(name, error)
                else:
                    self.report_mcp_error(name, error)
            finally:
                if not success and not beside_turn:
                    self.clear_queue()
                self.mcp_task = None
                self.refresh_busy()
                if not self.turn_running():
                    self.activity.status = ""
                self.mcp_enabling = None
                self.mcp_status = ""
                self._mcp_enabling_defaults = False
                self._mcp_enabling_names.clear()
                self.steering_before_mcp = None
                self.mcp_idle.set()
                self.view.redraw()
                self.view.session_changed()

        self.mcp_task = asyncio.create_task(coroutine)
        # A done callback also handles cancellation before the coroutine starts.
        self.mcp_task.add_done_callback(finished)
        # Publish MCP task metadata before flipping `activity.busy` so clients see
        # `enabling_defaults` before `busy: true` and never flash a turn spinner.
        self.view.session_changed()
        if not beside_turn:
            self.activity.status = status
        self.activity.busy = True

    def cancel_mcp(self) -> None:
        """Cancel only the in-flight MCP task without interrupting any running model turn."""
        if self.mcp_task is not None and not self.mcp_task.done():
            self.mcp_task.cancel()

    def hold_later_steering(self) -> None:
        if self.steering_before_mcp is None:
            self.steering_before_mcp = self.prompts.steering()

    def cancels(self) -> str:
        """How to abandon MCP work, which Ctrl+C stops along with any turn."""
        return (
            "Ctrl+C cancels it and the running turn." if self.turn_running() else "Ctrl+C cancels."
        )

    def start_mcp_enable(self, name: str, *, save: bool = False, quiet: bool = False) -> None:
        if not quiet:
            self.view.note(
                f"Enabling MCP '{name}'. OAuth sign-in happens now if needed; "
                f"{self.cancels()} No model request is made."
            )
        self._mcp_errors.pop(name, None)
        self.start_mcp_task(
            name,
            self.enable_mcp(name, save=save, quiet=quiet),
            status=f"Enabling MCP '{name}' — complete browser sign-in if prompted…",
            cancelled=f"MCP '{name}' sign-in cancelled; server remains off.",
            names=(name,),
            quiet=quiet,
        )

    def start_mcp_enable_all(self, *, quiet: bool = False) -> None:
        """Enable every configured server not already on."""
        from pcode.mcp import configured_servers

        names = [
            name for name in sorted(configured_servers()) if name not in self.runtime.mcp.enabled
        ]
        if not names:
            if not quiet:
                self.view.note("Every configured MCP server is already enabled.")
            return
        if not quiet:
            self.view.note(
                f"Enabling MCP {', '.join(names)}. OAuth sign-in happens now if needed; "
                f"{self.cancels()} No model request is made."
            )
        for name in names:
            self._mcp_errors.pop(name, None)
        self.start_mcp_task(
            ", ".join(names),
            self.enable_mcp_each(names, quiet=quiet),
            status="Enabling all MCP servers — complete browser sign-in if prompted…",
            cancelled="MCP enable cancelled; servers not yet enabled remain off.",
            names=names,
            quiet=quiet,
        )

    def start_skill_mcp(self, skill: str, names) -> None:
        """Enable what `skill` declares before its prompt, which waits on MCP work."""
        from pcode.mcp import config_path, configured_servers

        state = getattr(self.runtime, "mcp", None)
        if state is None:
            return
        try:
            configured = configured_servers()
        except ValueError as error:
            self.view.error(str(error))
            return
        if unknown := [name for name in names if name not in configured]:
            self.view.warning(
                f"The {skill} skill asks for MCP {', '.join(unknown)}, "
                f"not configured in {config_path()}."
            )
        wanted = [name for name in names if name in configured and name not in state.enabled]
        if not wanted:
            return
        # Same rule as /mcp enable: one MCP change at a time.
        if self.mcp_task is not None:
            listed = " ".join(f"`/mcp enable {name}`" for name in wanted)
            self.view.warning(
                f"The {skill} skill asks for MCP {', '.join(wanted)}, which cannot be "
                f"enabled while another MCP change is in progress. Run {listed} after it."
            )
            return
        self.view.note(
            f"Enabling MCP {', '.join(wanted)} for the {skill} skill. "
            f"OAuth sign-in happens now if needed; {self.cancels()}"
        )
        self.start_mcp_task(
            ", ".join(wanted),
            self.enable_mcp_each(wanted, reason=f" for the {skill} skill"),
            status=f"Enabling MCP for the {skill} skill — complete sign-in if prompted…",
            cancelled=f"MCP sign-in for the {skill} skill cancelled; its prompt was not sent.",
            names=wanted,
        )

    def start_mcp_defaults(self) -> None:
        self.mcp_defaults_requested = False
        if self.conductor_mode or getattr(self.runtime, "mcp", None) is None:
            return
        from pcode.mcp import default_servers

        try:
            names = default_servers()
        except ValueError as error:
            self.view.error(str(error))
            return
        if not names:
            return
        self.start_mcp_task(
            "defaults",
            self.enable_mcp_defaults(names),
            status="Enabling default MCP servers…",
            cancelled="Default MCP enable cancelled; remaining servers stay off.",
            names=names,
            enabling_defaults=True,
        )

    def start_mcp_logout(self, name: str, *, quiet: bool = False) -> None:
        self.start_mcp_task(
            name,
            self.logout_mcp(name, quiet=quiet),
            status=f"Signing out of MCP '{name}'…",
            cancelled=f"MCP '{name}' sign-out cancelled.",
            names=(name,),
            quiet=quiet,
        )

    def start_compact(self, focus: str) -> None:
        from pcode.activity import SYSTEM_COMMAND_LABELS

        self.start_history_task(
            self.runtime.compact(focus),
            # Label the work instead of echoing "/compact <focus>", which
            # reads like the command was typed as part of a prompt.
            label=SYSTEM_COMMAND_LABELS["/compact"],
            detail=focus,
            status="Compacting context…",
            note="Compacting context with the current model. Ctrl+C cancels.",
            done=lambda result: result.description(),
            cancelled="Compaction cancelled; history unchanged.",
            failed="Compaction failed",
        )

    def start_summary(self, request) -> None:
        """Summarize a side thread beside whatever runs, then send it to the model.

        Like a side question it only reads the conversation, so it neither
        waits for a running turn nor holds prompts back; the summary is sent
        as steering once it is ready (see `summarize_thread`).
        """
        follows = self.check_bridge(request.thread, "summary")
        self.view.note(
            "Summarizing the side thread; the summary goes to the model when it is ready."
        )
        self._track_summary(self.summarize_thread(follows, request.instructions))

    def _track_summary(self, work) -> None:
        """Run `work`, which sends a side thread's summary, reporting how it ended."""

        def finished(task):
            self._summaries.discard(task)
            if task.cancelled():
                self.view.note("Side thread summary stopped; nothing was sent.")
            elif (error := task.exception()) is not None:
                self.view.error(error_message(error), title="Side thread summary failed")

        task = asyncio.create_task(work)
        self._summaries.add(task)
        task.add_done_callback(finished)

    def start_history_task(
        self, work, *, label, detail, status, note, done, cancelled, failed
    ) -> None:
        """Run work that rewrites the conversation's history, holding prompts back.

        Prompts typed meanwhile queue behind it on `compact_idle`, the way a
        turn would, so nothing reads the history while it changes. `done`
        turns the result into the closing note.
        """
        self.compact_idle.clear()
        self.activity.busy = True
        self.activity.status = status
        self.activity.start_prompt(label, kind="system", detail=detail)
        self.view.note(note)

        def finished(task):
            success = False
            try:
                result = task.result()
                self.view.note(done(result))
                self.activity.finish_prompt("done")
                success = True
            except asyncio.CancelledError:
                self.activity.finish_prompt("cancelled")
                self.view.warning(cancelled)
            except Exception as error:
                self.activity.finish_prompt("failed")
                self.view.error(error_message(error), title=failed)
            finally:
                if success:
                    self._persist_session_context()
                else:
                    self.clear_queue()
                self.compact_task = None
                self.refresh_busy()
                self.activity.status = ""
                self.compact_idle.set()
                self.view.redraw()
                self.view.session_changed()

        self.compact_task = asyncio.create_task(work)
        self.compact_task.add_done_callback(finished)

    # --- Jobs: a footer count, a watched tail, exits, and wake-ups ---

    async def watch_jobs(self) -> None:
        """Keep the job count current, and report exits once the turn is over.

        The count updates busy or idle and excludes completed jobs.
        Scrollback waits for idle, because a completion written mid-turn
        would land inside the model's streaming text.
        The model is told separately, at its next request, unless nothing
        is going to make one: then the job's notice starts the turn itself.
        Polling here costs one small file read per running job and
        replaces the model doing the same thing with `sleep`.
        """
        await self.ready.wait()
        self.adopt_jobs()
        while True:
            changed = False
            if not self.activity.busy and not self.activity.queued_prompts:
                changed = bool(self.report_finished_jobs())
                prompt = self.wake_prompt() if self.live_task is None else None
                if prompt is not None:
                    from pcode.job_notices import WAKE_SOURCE

                    self.submit(prompt, "wake", source=WAKE_SOURCE)
            # Refresh even while busy so the footer count stays current.
            if self.refresh_jobs() or changed:
                self.view.redraw()
            self._check_stalled_queue()
            await asyncio.sleep(1)

    def _check_stalled_queue(self, now: float | None = None) -> None:
        """Log once what holds messages that wait with nothing working.

        Queued messages start as soon as nothing holds them, so a minute of
        waiting with no turn, MCP work, compaction or sign-in running means a
        gate never reopened or `consume` is gone. Neither says so on its own;
        the session just reports busy forever.
        """
        now = time.monotonic() if now is None else now
        if not self.activity.queued_prompts or self.working():
            self._stalled_since = None
            self._stall_reported = False
            return
        if self._stalled_since is None:
            self._stalled_since = now
        if self._stall_reported or now - self._stalled_since < STALL_SECONDS:
            return
        self._stall_reported = True
        gates = ", ".join(
            f"{name}={'open' if getattr(self, name).is_set() else 'held'}"
            for name in ("ready", "command_idle", "mcp_idle", "compact_idle", "handoff_idle")
        )
        if not self.command_idle.is_set():
            # A slash command left waiting on the user (a picker) holds the
            # queue legitimately; say so rather than look like a hang.
            gates += " (a slash command is still running)"
        task = self._consume_task
        if task is None or task.done():
            where = "consume is not running"
        else:
            # The whole await chain, down to the Event it waits on: frames only.
            where = "consume waits at:\n" + asyncio.format_call_graph(task)
        logging.getLogger(__name__).warning(
            "%d queued message(s) have waited %ds with nothing running (%s); %s",
            len(self.activity.queued_prompts),
            now - self._stalled_since,
            gates,
            where,
        )

    def refresh_jobs(self) -> bool:
        """Recompute the job count and watched tail. Returns whether they changed.

        Count background, detached, adopted, and long-running waited jobs,
        skipping brand-new foreground waits so quick commands don't flash the
        badge. Completion notices stay pending until the turn ends or the idle
        watcher reports them.
        """
        registry = getattr(self.runtime, "jobs", None)
        if registry is None:
            return False
        registry.refresh()
        count = sum(_counts_as_active_job(registry, job) for job in registry.jobs.values())
        changed = count != self.activity.job_count
        self.activity.job_count = count
        return self._refresh_watched(registry) or changed

    def _refresh_watched(self, registry) -> bool:
        from pcode.shell import preview_text

        watched = self.activity.watched_job
        job = registry.get(watched) if watched else None
        if job is None or not job.running:
            self.activity.watched_job = ""
            return self._pin(None)
        tail, _ = registry.read_output(job, max_bytes=OUTPUT_TAIL_BYTES // 2)
        return self._pin(
            CommandOutput(WATCHED_PREFIX + job.id, job.command, preview_text(tail, final=True))
        )

    def _pin(self, event: CommandOutput | None) -> bool:
        """Show `event` as the watched job's preview, replacing the last one."""
        if event == self.pinned:
            return False
        if self.pinned is not None and (event is None or event.call_id != self.pinned.call_id):
            self.view.drop_output(self.pinned.call_id)
        self.pinned = event
        if event is not None:
            self.view.show_output(event)
        return True

    def adopt_jobs(self) -> None:
        """Take over what an earlier pcode left running, and say so."""
        registry = getattr(self.runtime, "jobs", None)
        adopted = registry.adopt_orphans() if registry is not None else []
        if adopted:
            self.view.note(
                f"Adopted {len(adopted)} job{'s' if len(adopted) != 1 else ''} "
                "still running from an earlier pcode; /jobs lists them."
            )
            for job in adopted:
                self.view.note(job.summary())

    def jobs_arguments(self) -> tuple[str, ...]:
        """Complete `stop`/`watch` against jobs still running this session knows about."""
        registry = getattr(self.runtime, "jobs", None)
        if registry is None:
            return ()
        registry.refresh()
        running = sorted(
            (job for job in registry.jobs.values() if job.running), key=lambda job: job.started_at
        )
        return (
            "unwatch",
            "stop all",
            *(f"stop {job.id}" for job in running),
            *(f"watch {job.id}" for job in running),
        )

    async def jobs(self, argument: str) -> None:
        """Browse, watch, or stop the shell jobs this session started.

        Jobs outlive the turn that started them and, deliberately, the session
        itself, so the only way to know what is still running is to ask. Bare
        `/jobs` opens the browser; the subcommands act without it.
        """
        registry = getattr(self.runtime, "jobs", None)
        if registry is None:
            raise ValueError("/jobs requires a live model session.")
        registry.refresh()
        action, _, target = argument.partition(" ")
        # `list` predates the browser; it still opens it rather than failing.
        if not action or action == "list":
            if not registry.jobs:
                self.view.note("No jobs have been started.")
                return
            await self.view.browse_jobs()
            return
        if action == "unwatch":
            self.watch_job(None)
            return
        if action == "watch":
            job = registry.get(target.strip())
            if job is None:
                raise ValueError(f"No job {target.strip()!r}. Run /jobs to browse them.")
            if not job.running:
                raise ValueError(f"[{job.id}] has finished; nothing to watch.")
            self.watch_job(job.id)
            self.view.note(f"Watching [{job.id}] {job.label()}; /jobs unwatch hides it.")
            return
        if action != "stop":
            raise ValueError("/jobs takes stop ID, stop all, watch ID, or unwatch.")
        target = target.strip()
        if target == "all":
            self.stop_jobs(None)
        elif registry.get(target) is not None:
            self.stop_jobs([target])
        else:
            raise ValueError(f"No job {target!r}. Run /jobs to browse them.")

    def watch_job(self, job_id: str | None) -> None:
        """Pin a running job's output tail into the preview, or unpin with None."""
        self.activity.watched_job = job_id or ""
        self.refresh_jobs()

    def stop_jobs(self, job_ids: list[str] | None) -> None:
        """Stop these jobs, or every running one for None, and say so in scrollback."""
        registry = self.runtime.jobs
        jobs = None if job_ids is None else [registry.get(job_id) for job_id in job_ids]
        stopped = registry.stop_all([job for job in jobs if job] if jobs is not None else None)
        for job in stopped:
            # Its exit notice now, like the model's own `stop_job`: Pcode.app settles
            # the job's Activity row from it, and the idle watcher won't repeat it.
            self.report_finished_jobs(job.id)
        if not stopped:
            self.view.note("Nothing was running.")
        # Now, not at the watcher's next tick: the rows answer this command.
        self.refresh_jobs()

    def manage_worker(self, action: str, worker_id: str, text: str = "") -> dict[str, object]:
        """Directly message, answer, or stop a delegated worker in this session."""
        from pcode.worker_channel import WorkerHub

        act = action.strip().lower()
        target = worker_id.strip()
        if act not in {"message", "answer", "stop"}:
            return {"ok": False, "message": f"Unknown worker action {action!r}."}
        if not target:
            return {"ok": False, "message": "worker_id is required."}

        hub: WorkerHub | None = None
        agent = getattr(self.runtime, "agent", None)
        root_cap = getattr(agent, "root_capability", None)
        for capability in getattr(root_cap, "capabilities", ()):
            if isinstance(candidate := getattr(capability, "hub", None), WorkerHub):
                hub = candidate
                break

        if hub is None:
            return {"ok": False, "message": "No worker hub is active in this session."}
        handle = hub.get(target)
        if handle is None:
            return {"ok": False, "message": f"Unknown worker {target!r}."}

        if act == "stop":
            if not handle.running:
                return {"ok": False, "message": f"Worker {handle.id} is already {handle.status}."}
            if handle.cancel is None:
                return {
                    "ok": False,
                    "message": (
                        f"Worker {handle.id} is not in the background"
                        " and cannot be stopped directly."
                    ),
                }
            handle.stop_requested = True
            handle.cancel()
            self.view.note(f"Stopping worker {handle.id}.")
            return {"ok": True, "message": f"Stopping worker {handle.id}."}

        body = text.strip()
        if not body:
            return {"ok": False, "message": f"{act.capitalize()} text is required."}

        if act == "answer":
            question = handle.question
            if question is None or question.answered.is_set():
                return {
                    "ok": False,
                    "message": f"Worker {handle.id} has no open question.",
                }
            question.answer = body
            question.delivered = True
            question.answered.set()
            self.view.note(f"Answered worker {handle.id}.")
            return {"ok": True, "message": f"Answered worker {handle.id}."}

        if not handle.running:
            return {"ok": False, "message": f"Worker {handle.id} is {handle.status}."}
        handle.inbox.append(body)
        self.view.note(f"Queued message for worker {handle.id}.")
        return {"ok": True, "message": f"Queued for worker {handle.id}."}

    # --- MCP servers ---

    def mcp_arguments(self) -> tuple[str, ...]:
        from pcode.mcp import configured_servers, default_servers

        state = getattr(self.runtime, "mcp", None)
        enabled = state.enabled if state else {}
        try:
            names = configured_servers()
            default_on = set(default_servers())
        except ValueError:
            names, default_on = {}, set()
        oauth = [
            name
            for name, raw in sorted(names.items())
            if isinstance(raw, dict) and raw.get("auth") == "oauth"
        ]
        disable = []
        for name in sorted(enabled.keys() | default_on):
            if name in enabled:
                disable.append(f"disable {name}")
            if name in names:
                disable.append(f"disable {name} --save")
        return (
            "list",
            *(("enable-all",) if names else ()),
            *(
                item
                for name in sorted(names)
                for item in (f"enable {name}", f"enable {name} --save")
                if not (item.endswith("--save") and name in default_on and name in enabled)
            ),
            *disable,
            *(f"logout {name}" for name in oauth),
        )

    def mcp(self, argument: str) -> None:
        from pcode.mcp import (
            active_profile_id,
            config_path,
            configured_servers,
            default_state,
            profile_defaults,
        )

        parts = argument.split()
        save = parts[-1:] == ["--save"]
        if save:
            parts = parts[:-1]
        state = getattr(self.runtime, "mcp", None)
        enabled = state.enabled if state else {}
        if not save and (not parts or parts == ["list"]):
            self.view.note(f"MCP config: {config_path()}")
            try:
                names = configured_servers()
            except ValueError as error:
                self.view.error(str(error))
                names = {}
            overrides = profile_defaults(active_profile_id())
            for name in sorted(names.keys() | enabled.keys()):
                status = "enabled" if name in enabled else "off"
                on, source = default_state(names.get(name), name, overrides)
                if on:
                    status += (
                        " (default on for this profile)"
                        if source == "profile"
                        else (" (default on)")
                    )
                elif source == "profile":
                    status += " (default off for this profile)"
                self.view.note(f"{name}: {status}")
            if not names and not enabled:
                self.view.note("No MCP servers configured. Add an mcpServers object here.")
            self.view.note(
                'MCP defaults to off unless a server sets "enabled": true. '
                "Use /mcp enable NAME, /mcp enable-all, /mcp disable NAME, or /mcp logout NAME. "
                "Add --save to enable or disable to change the default too."
            )
            return
        if (parts != ["enable-all"] or save) and (
            len(parts) != 2
            or parts[0] not in ({"enable", "disable"} if save else {"enable", "disable", "logout"})
        ):
            raise ValueError(
                "Usage: /mcp list | /mcp enable NAME [--save] | /mcp enable-all "
                "| /mcp disable NAME [--save] | /mcp logout NAME"
            )
        # Slash commands precede queued prompts, and queued and steering
        # messages wait for MCP work, so an enable + prompt submitted in one
        # input batch authenticates first. A running turn sees the change from
        # its next model request.
        if self.mcp_task is not None:
            raise ValueError("Another MCP change is still in progress. Wait for it, then retry.")
        if state is None:
            raise ValueError("MCP requires a live model. Start pcode with -m PROVIDER:MODEL.")
        if parts == ["enable-all"]:
            self.start_mcp_enable_all()
            return
        action, name = parts
        if action == "enable":
            if name not in enabled:
                self.start_mcp_enable(name, save=save)
                return
            self.view.note(f"MCP '{name}' is already enabled.")
        elif action == "logout":
            self.start_mcp_logout(name)
            return
        elif name in enabled or not save:
            state.disable(name)
            self._mcp_needs_sign_in.discard(name)
            self._mcp_errors.pop(name, None)
            self.view.note(
                f"MCP '{name}' disabled{self.mid_turn()}. Earlier results remain in history."
            )
            self.view.session_changed()
        if save:
            self.save_mcp_default(name, action == "enable")

    def save_mcp_default(self, name: str, enabled: bool) -> None:
        from pcode.mcp import save_default
        from pcode.profiles import active_profile_name

        try:
            path = save_default(name, enabled)
        except Exception as error:
            # Best effort after the change itself succeeded: never report it as a failure.
            self.view.warning(f"Could not save the MCP default ({error}); this applies only here.")
            return
        default = "on in every new conversation" if enabled else "off by default"
        if profile := active_profile_name():
            default += f" for profile {profile}"
        self.view.note(f"MCP '{name}' is now {default} ({path}).")
        self.view.session_changed()

    def _mcp_for_enable(self):
        # Default-on servers skip interactive OAuth, not later tool confirmations.
        state = self.runtime.mcp
        if self.interactive:
            state.confirm = getattr(self.view, "mcp_confirm", None)
        return state

    async def enable_mcp(self, name: str, *, save: bool = False, quiet: bool = False) -> None:
        """Authorize outside the model loop; publish only a successfully enabled server."""
        await self._mcp_for_enable().enable(name, workspace=self.workspace)
        self._mcp_needs_sign_in.discard(name)
        self._mcp_errors.pop(name, None)
        if not quiet:
            self.view.note(
                f"MCP '{name}' enabled for this conversation{self.mid_turn()}. "
                "Its tools can perform actions with the server's permissions. "
                "OAuth sign-ins are saved for future sessions; /mcp logout NAME forgets one."
            )
        if save:
            self.save_mcp_default(name, True)

    def set_mcp_enabled(self, name: str, enabled: bool) -> None:
        """Enable or disable one MCP server from Pcode.app's popover without scrollback noise."""
        from pcode import remote_profile

        name = name.strip()
        if not name:
            self.view.session_changed()
            return
        profile = remote_profile.active()
        if enabled and profile is not None and not profile.mcp:
            self.activity.flash("MCP is disabled in this remote session.")
            self.view.session_changed()
            return
        state = getattr(self.runtime, "mcp", None)
        if state is None:
            self.activity.flash("MCP requires a live model.")
            self.view.session_changed()
            return
        if self.mcp_task is not None:
            self.activity.flash("Another MCP change is still in progress.")
            self.view.session_changed()
            return
        if enabled:
            # Retrying an enabled server whose latest connection failed re-enables it cleanly.
            if name in state.enabled:
                unavailable = getattr(state, "unavailable", None)
                if unavailable and name in unavailable:
                    state.disable(name)
                else:
                    self._mcp_needs_sign_in.discard(name)
                    self._mcp_errors.pop(name, None)
                    self.view.session_changed()
                    return
            self.start_mcp_enable(name, quiet=True)
            return
        if name in state.enabled:
            state.disable(name)
        self._mcp_needs_sign_in.discard(name)
        self._mcp_errors.pop(name, None)
        self.view.session_changed()

    def set_mcp_default(self, name: str, enabled: bool) -> None:
        """Persist a server's default-on state from Pcode.app's native popover."""
        from pcode import remote_profile
        from pcode.mcp import save_default

        name = name.strip()
        if not name:
            self.view.session_changed()
            return
        if remote_profile.active() is not None:
            self.activity.flash("MCP defaults cannot be changed in a remote session.")
            self.view.session_changed()
            return
        try:
            save_default(name, enabled)
        except Exception as error:
            self.activity.flash(f"Could not save MCP default: {error}")
        self.view.session_changed()

    def mcp_logout_ui(self, name: str) -> None:
        """Sign out and disable an OAuth MCP server from Pcode.app's native popover."""
        from pcode import remote_profile

        name = name.strip()
        if not name:
            self.view.session_changed()
            return
        if remote_profile.active() is not None:
            self.activity.flash("MCP sign-ins cannot be changed in a remote session.")
            self.view.session_changed()
            return
        state = getattr(self.runtime, "mcp", None)
        if state is None:
            self.activity.flash("MCP requires a live model.")
            self.view.session_changed()
            return
        if self.mcp_task is not None:
            self.activity.flash("Another MCP change is still in progress.")
            self.view.session_changed()
            return
        self.start_mcp_logout(name, quiet=True)

    def enable_all_mcp_ui(self) -> None:
        """Enable every configured MCP server from Pcode.app's native popover."""
        from pcode import remote_profile

        profile = remote_profile.active()
        if profile is not None and not profile.mcp:
            self.activity.flash("MCP is disabled in this remote session.")
            self.view.session_changed()
            return
        state = getattr(self.runtime, "mcp", None)
        if state is None:
            self.activity.flash("MCP requires a live model.")
            self.view.session_changed()
            return
        if self.mcp_task is not None:
            self.activity.flash("Another MCP change is still in progress.")
            self.view.session_changed()
            return
        try:
            self.start_mcp_enable_all(quiet=True)
        except ValueError as error:
            self.activity.flash(str(error))
            self.view.session_changed()

    # --- Profile variables and secrets ---

    def profile_env_arguments(self) -> tuple[str, ...]:
        from pcode import profile_secrets
        from pcode.profiles import active_profile_id

        names = sorted(profile_secrets.load(active_profile_id()))
        return (
            "list",
            "set",
            *(f"set {name}" for name in names),
            *(f"unset {name}" for name in names),
            *(f"shell {name} {value}" for name in names for value in ("on", "off")),
        )

    async def profile_env(self, argument: str) -> None:
        """`/env`: the active profile's variables; values are typed masked, never shown."""
        from pcode import profile_secrets
        from pcode.profiles import active_profile_id, active_profile_name

        profile_id = active_profile_id()
        profile = active_profile_name() or "Default"
        parts = argument.split()
        if parts in ([], ["list"]):
            rows = profile_secrets.describe(profile_id)
            self.view.note(f"Profile {profile} variables: {profile_secrets.path(profile_id)}")
            states = {
                "active": "",
                "overridden": ", overridden by the environment",
                "inactive": ", from the next session",
            }
            for row in rows:
                seen = "visible to shell commands" if row["shell"] else "hidden from commands"
                self.view.note(f"{row['name']}: {seen}{states[row['state']]}")
            if not rows:
                self.view.note("No variables. Add one with /env set NAME (value typed masked).")
            return
        match parts:
            case ["set", name] | ["set", name, "--shell"]:
                profile_secrets.check_name(name)
                if self.working() or self.activity.queued_prompts:
                    raise ValueError(
                        "Wait for active work and queued messages to finish before /env set "
                        "(it opens a masked entry prompt)."
                    )
                value = await self.view.read_secret(
                    f"{name} ({profile})",
                    "Value: ",
                    "Saved owner-only in this profile; never shown again or sent to the model.",
                )
                if not value:
                    self.view.note("Nothing saved.")
                    return
                profile_secrets.set_variable(
                    profile_id, name, value, shell=True if len(parts) == 3 else None
                )
                done = f"{name} saved for profile {profile}"
            case ["unset", name]:
                if not profile_secrets.unset_variable(profile_id, name):
                    raise ValueError(f"No variable named {name} in profile {profile}.")
                done = f"{name} removed from profile {profile}"
            case ["shell", name, ("on" | "off") as value]:
                profile_secrets.set_shell(profile_id, name, value == "on")
                seen = "visible to" if value == "on" else "hidden from"
                done = f"{name} is now {seen} shell commands"
            case _:
                raise ValueError(
                    "Usage: /env [list] | /env set NAME [--shell] | /env unset NAME "
                    "| /env shell NAME on|off"
                )
        # pcode itself (providers, `${VAR}` in mcp.json) reads the environment
        # when it needs a value, so it sees the change now. The shell's
        # environment was fixed when the session started.
        profile_secrets.apply(profile_id)
        self.view.note(f"{done}. Shell commands see the change from the next session.")

    def mid_turn(self) -> str:
        """Says when an MCP change reaches a turn already running."""
        return ", from the running turn's next model request" if self.turn_running() else ""

    def _store_mcp_error(self, name: str, message: str) -> None:
        """Store an error for a configured or enabled server without leaking unknown RPC names."""
        from pcode.mcp import configured_servers

        state = getattr(self.runtime, "mcp", None)
        enabled = getattr(state, "enabled", None) or {}
        try:
            configured = configured_servers()
        except ValueError:
            configured = {}
        if name in configured or name in enabled:
            self._mcp_errors[name] = message
        self._mcp_needs_sign_in.discard(name)

    def report_mcp_error(self, name: str, error: Exception) -> None:
        """Keep MCP setup tracebacks even though no model turn was started."""
        from pcode.diagnostics import error_report
        from pcode.mcp import error_message, registration_message

        message = error_message(error)
        self._store_mcp_error(name, message)
        self.view.error(f"MCP '{name}' remains off: {message}")
        saved = getattr(self.runtime, "session", None)
        path = saved.record_error(error, run_id=f"mcp:{name}") if saved else None
        if path is not None:
            self.view.note(f"MCP diagnostics: {path}")
        elif not registration_message(error):
            # Registration tracebacks can contain arbitrary server response text.
            # --no-save and failed writes still need actionable frames, but must
            # not create a session or silently persist a separate diagnostics file.
            self.view.note(error_report(error))

    def _record_quiet_mcp_error(self, name: str, error: Exception) -> None:
        """Record an MCP failure for Pcode.app's popover without writing into the transcript."""
        from pcode.mcp import error_message

        message = error_message(error)
        self._store_mcp_error(name, message)
        saved = getattr(self.runtime, "session", None)
        if saved is not None:
            saved.record_error(error, run_id=f"mcp:{name}")
        first_line = message.splitlines()[0] if message else type(error).__name__
        self.activity.flash(f"MCP '{name}' failed: {first_line[:90]}")

    async def enable_mcp_each(
        self, names: list[str], *, reason: str = "", quiet: bool = False
    ) -> None:
        """Enable servers in order; one that fails stays off, the rest proceed."""
        for name in names:
            try:
                await self._mcp_for_enable().enable(name, workspace=self.workspace)
            except Exception as error:
                if quiet:
                    self._record_quiet_mcp_error(name, error)
                else:
                    self.report_mcp_error(name, error)
            else:
                self._mcp_needs_sign_in.discard(name)
                self._mcp_errors.pop(name, None)
                if not quiet:
                    self.view.note(f"MCP '{name}' enabled{reason}{self.mid_turn()}.")
            finally:
                self._mcp_enabling_names.discard(name)
                self.view.session_changed()

    async def enable_mcp_defaults(self, names: list[str]) -> None:
        """Enable `"enabled": true` servers, using saved sign-ins but never a browser.

        Successful default-on servers stay silent in the transcript (like loaded
        instructions, skills, and extensions): they are expected steady state and
        appear in Pcode.app's MCP indicator, the terminal footer, and `/mcp list`.
        """
        from pcode.mcp_oauth import SignInRequired

        for name in names:
            try:
                await self._mcp_for_enable().enable(
                    name, interactive=False, workspace=self.workspace
                )
            except SignInRequired:
                self._mcp_needs_sign_in.add(name)
                self._mcp_errors.pop(name, None)
                self.view.warning(f"MCP '{name}' needs a browser sign-in; run /mcp enable {name}.")
            except Exception as error:
                self.report_mcp_error(name, error)
            else:
                self._mcp_needs_sign_in.discard(name)
                self._mcp_errors.pop(name, None)
            finally:
                self._mcp_enabling_names.discard(name)
                self.view.session_changed()

    async def logout_mcp(self, name: str, *, quiet: bool = False) -> None:
        await self.runtime.mcp.forget(name)
        self._mcp_needs_sign_in.discard(name)
        self._mcp_errors.pop(name, None)
        if not quiet:
            self.view.note(
                f"MCP '{name}' signed out and disabled. The next /mcp enable {name} opens a "
                "browser. This does not revoke the server-side grant."
            )

    # --- Preferences the session saves (model, effort, autocompact) ---

    def set_conductor_context(self, context: dict | None = None) -> None:
        """Record the active UI scope/selection pushed by Pcode.app's Conductor overlay."""
        self.conductor_context = dict(context) if isinstance(context, dict) else None

    def persist_defaults(self, **updates: str | None) -> bool:
        if getattr(self, "conductor_mode", False) is True and "model" in updates:
            updates = dict(updates)
            updates["conductor_model"] = updates.pop("model")
        try:
            save_preferences(**updates)
        except OSError, ValueError:
            self.view.warning("Could not save defaults; this selection applies only here.")
            return False
        if model := (updates.get("model") or updates.get("conductor_model")):
            from pcode.preferences import record_recent_provider

            # Best effort: it only orders the /model list, recently used first.
            with suppress(OSError, ValueError):
                record_recent_provider(model)
        return True

    def forget_defaults(self, *keys: str) -> bool:
        from pcode.preferences import update_preferences

        try:
            update_preferences({}, remove=keys)
        except OSError, ValueError:
            self.view.warning("Could not update defaults; this change applies only here.")
            return False
        return True

    # --- History: compaction and continuing ---

    def compact(self, argument: str, *, before_queue: bool = False) -> None:
        if not self.model or not hasattr(self.runtime, "compact"):
            raise ValueError("/compact requires a live model session.")
        if not before_queue and (self.activity.busy or self.activity.queued_prompts):
            raise ValueError("/compact is unavailable while working. Cancel or wait, then retry.")
        self.start_compact(argument)

    def autocompact(self, argument: str) -> None:
        """`on`/`off` toggle; `200k` caps when it fires; `auto` drops the cap."""
        if not self.model or not hasattr(self.runtime, "auto_compact"):
            raise ValueError("/autocompact requires a live model session.")
        argument = argument.lower()
        # Allowed mid-turn: AutoCompaction reads both settings before each request.
        if argument:
            from pcode.compaction import effective_window
            from pcode.preferences import parse_token_count

            limit = None if argument in {"on", "off", "auto"} else parse_token_count(argument)
            enabling = argument == "on" or limit is not None
            if enabling and effective_window(self.runtime.agent.model) is None:
                raise ValueError(
                    "Unknown context window. Set PCODE_CONTEXT_WINDOW to the deployment's "
                    "token limit before enabling automatic compaction."
                )
            if argument == "auto":
                self.runtime.auto_compact_limit = None
                self.forget_defaults("autocompact_tokens")
            elif limit is not None:
                self.runtime.auto_compact_limit = limit
                self.persist_defaults(autocompact_tokens=str(limit))
            if enabling:
                # Setting a cap means you want compaction, so it also turns it on.
                self.runtime.auto_compact = True
                self.persist_defaults(autocompact="on")
            elif argument == "off":
                self.runtime.auto_compact = False
                self.persist_defaults(autocompact="off")
            self._persist_session_context()
        self.view.flash(
            f"Automatic compaction: {self.autocompact_state()}. "
            "Usage: /autocompact on|off|200k|auto"
        )

    def compact_cap(self) -> int | None:
        """The token cap automatic compaction honors right now, if any."""
        if not getattr(self.runtime, "auto_compact", False):
            return None
        return getattr(self.runtime, "auto_compact_limit", None)

    def autocompact_state(self) -> str:
        from pcode.context_usage import compact_tokens

        if not getattr(self.runtime, "auto_compact", False):
            return "off"
        cap = self.compact_cap()
        return f"on at {compact_tokens(cap)}" if cap else "on (auto threshold)"

    def continue_turn(self, argument: str, *, before_queue: bool = False) -> None:
        """Ask again from the settled checkpoint instead of typing "continue"."""
        if argument:
            raise ValueError("/continue takes no arguments.")
        if not self.model or not hasattr(self.runtime, "resend_prompt"):
            raise ValueError("/continue requires a live model session.")
        if not before_queue and (self.activity.busy or self.activity.queued_prompts):
            raise ValueError("/continue is unavailable while working. Cancel or wait, then retry.")
        previous = self.runtime.resend_prompt()
        self._cancel_auth_watch()
        # Sent idle, before any prompts now queued behind it: keep that order.
        self.prompts.put(previous, "continue", first=True)
        self.activity.start_prompt(previous)
        self.activity.busy = True

    # --- The session: its runtime, model, effort, extensions, and skills ---

    def register_skills(self) -> None:
        """Expose discovered SKILL.md assets as commands, skipping any collision."""
        from pcode.skills import discover_skills, skill_commands

        for name in self.skill_command_names:
            self.registry.unregister(name)
        self.skill_command_names = []
        for command in skill_commands(discover_skills(self.workspace), self.run_skill):
            names = (command.name, *command.aliases)
            # Bare names can collide with a built-in command; built-ins win, and
            # the prefixed form still reaches the skill.
            taken = [name for name in names if self.command_taken(name)]
            if command.name in taken:
                continue
            if taken:
                command = replace(
                    command, aliases=tuple(name for name in command.aliases if name not in taken)
                )
            self.registry.register(command)
            self.skill_command_names.append(command.name)

    def run_skill(self, skill, argument: str) -> None:
        from pcode.skills import skill_prompt

        if not self.model:
            raise ValueError(f"/skill:{skill.name} requires a live model session.")
        self.skill_requested = skill_prompt(skill, argument)
        if skill.mcp_servers:
            self.skill_mcp_requested = (skill.name, skill.mcp_servers)

    # --- Extensions and sub-agents ---

    def register_extension_commands(self) -> None:
        """Expose extension commands, replacing the previous load's; built-ins win."""
        for name in self.extension_command_names:
            self.registry.unregister(name)
        self.extension_command_names = []
        if self.extensions is None:
            return
        for extension in self.extensions.extensions:
            for command in extension.commands:
                names = (command.name, *command.aliases)
                if taken := [name for name in names if self.command_taken(name)]:
                    self.view.warning(
                        f"Extension {extension.name}: {', '.join(taken)} already exists; skipped."
                    )
                    continue
                self.registry.register(replace(command, handler=self.prompting(command)))
                self.extension_command_names.append(command.name)
        self.view.commands_changed()

    def prompting(self, command):
        """Send the text an extension command returns as a prompt, like a skill.

        A sync handler stays sync, so callers that never await still run it whole.
        """

        def request(result) -> None:
            if isinstance(result, str) and result.strip():
                if not self.model:
                    raise ValueError(f"{command.name} requires a live model session.")
                self.skill_requested = result
                self.skill_queued = True

        def run(argument: str):
            result = command.handler(argument)
            if not inspect.isawaitable(result):
                return request(result)

            async def finish() -> None:
                request(await result)

            return finish()

        return run

    def extension_arguments(self) -> tuple[str, ...]:
        """Complete `on`/`off` against the extensions this workspace discovered."""
        found = self.extensions.extensions if self.extensions else ()
        return (
            "list",
            *(f"on {e.name}" for e in found if not e.enabled),
            *(f"off {e.name}" for e in found if e.enabled),
        )

    def manage_extensions(self, argument: str) -> None:
        """`/extensions` lists what loaded; `on NAME` / `off NAME` change it and reload."""
        from pcode.ext import PROJECT_DIR, set_enabled, user_extension_dir
        from pcode.project_trust import is_trusted

        if not self.model:
            raise ValueError("/extensions requires a live model session.")
        parts = argument.split()
        if parts and parts != ["list"]:
            if len(parts) != 2 or parts[0] not in {"on", "off"}:
                raise ValueError("Usage: /extensions [list] | /extensions on|off NAME")
            action, name = parts
            if name == "sandbox" and action == "off":
                raise ValueError(
                    "The sandbox extension stays loaded; use `/sandbox off` for this session "
                    "or `/sandbox default off` for new sessions."
                )
            known = {e.name for e in self.extensions.extensions} if self.extensions else set()
            if name not in known:
                listing = f" Known: {', '.join(sorted(known))}" if known else ""
                raise ValueError(f"Unknown extension '{name}'.{listing}")
            # Refuse before writing, so the preference cannot drift from the session.
            self.reload("")
            set_enabled(name, action == "on")
            self.view.note(f"Extension '{name}' turned {action}; reloading.")
            return
        lines = self.extensions.report(self.workspace) if self.extensions else []
        if not lines:
            lines = ["No extensions found."]
        lines.append(f"User extensions: {user_extension_dir()}")
        lines.append(
            f"Project extensions ({PROJECT_DIR}): "
            + (
                "on (repository trusted)"
                if is_trusted(self.workspace)
                else "off; answer the launch prompt or /config set project_extensions on"
            )
        )
        lines.append("Turn one on or off with /extensions on|off NAME. Ask pcode to write one.")
        self.view.note("\n".join(lines))

    def _set_session_agent_policy(self, key: str, value: str | None) -> agent_policy.AgentPolicy:
        """Write or clear one key in this session's `agents.json`."""
        directory = self._session_directory_for_policy(create=value is not None)
        if directory is None:
            if value is None:
                return agent_policy.load_policy(None)
            raise ValueError(
                "Session sub-agent overrides require a saved session "
                "(saving is disabled; edit global agents.json instead)."
            )
        try:
            policy = agent_policy.set_session(directory, key, value)
        except OSError as error:
            raise ValueError(f"Could not save sub-agent settings: {error}") from error
        self.view.session_changed()
        return policy

    def _show_agents_model(self) -> None:
        """Show current worker model policy, effective target, and options."""
        eff = agent_policy.effective_worker_model(
            self._policy_session_model(),
            directory=self._session_directory_for_policy(create=False),
            team=self.team,
        )
        pol = eff.policy
        effective = (
            "none (delegation off)"
            if eff.source == "off"
            else f"{eff.model or 'session model'} ({eff.reason})"
            + (f" — blocked: {eff.blocked_reason}" if not eff.allowed else "")
        )
        pairing = agent_policy.pairing_for(self._lead_spec(), policy=pol)
        lines = [
            f"Sub-agent worker model: {pol.model} ({pol.sources.get('model', 'default')})",
            f"  Pairing for this lead: {pairing or 'none'}",
            f"  Effective: {effective}",
        ]
        if pol.invalid_allowed_models:
            lines.append("  Allowed models: malformed (delegation blocked until fixed)")
        elif pol.allowed_models:
            lines.append(f"  Allowed models: {', '.join(pol.allowed_models)}")
        same_detail = f" ({self.model})" if self.model else ""
        global_model = agent_policy.load_policy(None).model
        lines.append(f"  Options: same{same_detail} | inherit (global: {global_model}) | MODEL")
        lines.append(
            "  Add --save to pair MODEL with this lead for every session (same --save unpairs)."
        )
        lines.append(f"  {AGENTS_MODEL_USAGE}")
        self.view.note("\n".join(lines))

    def _show_agents_status(self) -> None:
        """Show effective sub-agent policy, overrides, routing, and config paths."""
        directory = self._session_directory_for_policy(create=False)
        worker_tokens = getattr(self.runtime, "worker_tokens", None)
        spent = (
            worker_tokens()
            if callable(worker_tokens) and getattr(self.runtime, "agent", None) is not None
            else None
        )
        active = sum(1 for w in self.activity.workers.items if w.running) or None
        lines = [
            agent_policy.format_policy_status(
                self._policy_session_model(),
                directory=directory,
                team=self.team,
                spent_tokens=spent,
                active_workers=active,
            )
        ]
        if legacy := subagent_models():
            lines.append(f"Legacy /subagents list: {', '.join(legacy)}")
        session_cfg = (
            agent_policy.session_policy_path(directory)
            if directory is not None
            else "(not saved yet)"
        )
        lines.extend(
            [
                f"Global config: {agent_policy.global_policy_path()}",
                f"Session config: {session_cfg}",
                "Overrides: /agents off|auto|prefer|inherit · "
                "/agents model same|inherit|MODEL [--save]",
            ]
        )
        self.view.note("\n".join(lines))

    async def manage_agents(self, argument: str) -> None:
        """`/agents` policy controls (`off|auto|prefer|inherit`, `model ...`, `status`)."""
        tokens = argument.split()
        action = tokens[0].lower() if tokens else "status"
        if action == "status":
            if len(tokens) > 1:
                raise ValueError("Usage: /agents status")
            self._show_agents_status()
            return
        if action in agent_policy.USAGE_VALUES:
            if len(tokens) != 1:
                raise ValueError(AGENTS_USAGE)
            self._set_session_agent_policy("usage", action)
            self.view.note(
                f"Sub-agents for this session: {action}. "
                "Use /agents inherit to follow global settings."
            )
            return
        if action == "inherit":
            if len(tokens) != 1:
                raise ValueError("Usage: /agents inherit")
            eff = self._set_session_agent_policy("usage", None)
            self.view.note(f"Sub-agents for this session: inherit (effective: {eff.usage}).")
            return
        if action != "model":
            raise ValueError(AGENTS_USAGE)
        save = "--save" in tokens[1:]
        values = [token for token in tokens[1:] if token != "--save"]
        if not values and not save:
            self._show_agents_model()
            return
        if len(values) != 1:
            raise ValueError(AGENTS_MODEL_USAGE)
        raw, lower = values[0], values[0].lower()
        if save:
            await self._save_agents_pairing(raw, lower)
            return
        if lower in ("inherit", "auto"):
            # `auto` was "no choice at this layer", which is just clearing the override.
            eff = self._set_session_agent_policy("model", None)
            alias = " (auto now means inherit)" if lower == "auto" else ""
            self.view.note(
                f"Sub-agent worker model for this session: inherit{alias} (effective: {eff.model})."
            )
            return
        if lower == "same":
            policy = self._set_session_agent_policy("model", lower)
            eff = agent_policy.effective_worker_model(
                self._policy_session_model(), policy=policy, team=self.team
            )
            if not eff.allowed and eff.source != "off":
                self.view.warning(eff.blocked_reason)
            detail = (
                " (delegation is off)"
                if eff.source == "off"
                else f" ({eff.model}, {eff.reason})"
                if eff.allowed and eff.model
                else ""
            )
            self.view.note(f"Sub-agent worker model for this session: {lower}{detail}.")
            return
        spec = self._agents_worker_spec(raw)
        self._set_session_agent_policy("model", spec)
        await self._warn_unknown_worker(spec)
        self.view.note(f"Sub-agent worker model for this session: {spec}.")

    def _agents_worker_spec(self, raw: str) -> str:
        """Validate a worker model for `/agents model`; a bare name takes the session provider."""
        from pcode.fallback_chains import get_chain, is_chain_spec, parse_chain_name
        from pcode.models import qualify_model

        session = self._policy_session_model()
        spec = agent_policy.validate_policy_value("model", qualify_model(raw, session))
        if spec in agent_policy.MODEL_MODES:
            raise ValueError(AGENTS_MODEL_USAGE)
        if is_chain_spec(spec) and get_chain(parse_chain_name(spec) or "") is None:
            raise ValueError(f"Unknown fallback chain: {spec}. List with /chain.")
        current = agent_policy.load_policy(self._session_directory_for_policy(create=False))
        allowed_ok, _, blocked_reason = agent_policy.check_model_allowed(
            current, spec, session=session
        )
        if not allowed_ok:
            raise ValueError(blocked_reason)
        return spec

    async def _warn_unknown_worker(self, spec: str) -> None:
        from pcode.fallback_chains import is_chain_spec

        if not is_chain_spec(spec) and "@" not in spec and self.model:
            known = set(await asyncio.to_thread(self.model_suggestions))
            if known and spec not in known:
                self.view.warning(f"Not in the /model catalog, so check the spelling: {spec}")

    async def _save_agents_pairing(self, raw: str, lower: str) -> None:
        """`/agents model MODEL|same --save`: pair (or unpair) a worker with this lead."""
        if self.team is not None:
            raise ValueError(
                f"This session runs the team {self.team.spec}; --save pairs a worker with one "
                "lead model. Switch /model to the lead model first, or edit the team with /team."
            )
        lead = self._lead_spec()
        if lead is None:
            raise ValueError(
                "Can't tell which lead model to pair with; pick one with /model first."
            )
        if lower in ("inherit", "auto"):
            raise ValueError(
                "Use /agents model MODEL --save to pair a worker, or same --save to unpair."
            )
        spec = None if lower == "same" else self._agents_worker_spec(raw)
        try:
            agent_policy.set_pairing(lead, spec)
        except OSError as error:
            raise ValueError(f"Could not save the worker pairing: {error}") from error
        # A session override would hide the pairing, so drop it.
        before = agent_policy.load_policy(self._session_directory_for_policy(create=False))
        had_override = before.sources.get("model") == "session"
        self._set_session_agent_policy("model", None)
        cleared = " Cleared this session's worker model override." if had_override else ""
        eff = agent_policy.effective_worker_model(
            self._policy_session_model(),
            directory=self._session_directory_for_policy(create=False),
            team=self.team,
        )
        if spec is None:
            self.view.note(
                f"Removed the worker pairing for {lead} "
                f"(workers now: {eff.model or 'session model'}, {eff.reason}).{cleared}"
            )
            return
        if not eff.allowed:
            self.view.warning(eff.blocked_reason)
        await self._warn_unknown_worker(spec)
        self.view.note(f"Saved pairing: when the lead is {lead}, workers use {spec}.{cleared}")

    def agents_completions(self, argument: str):
        """Tab completions for `/agents model ...` (top-level actions come from arguments)."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import latest_models
        from pcode.teams import single_models

        if " " not in argument:
            return
        words = argument.split()
        trailing = argument[-1].isspace()
        if not words or words[0].lower() != "model" or len(words) > (2 if trailing else 3):
            return
        fragment = "" if trailing else words[-1]
        needle = fragment.casefold()
        if len(words) == (2 if trailing else 3):
            if "--save".startswith(fragment) and "--save" not in words[1:2]:
                yield Completion(
                    "--save",
                    start_position=-len(fragment),
                    display_meta="Pair this worker with the current lead model in every session",
                )
            return
        for option, meta in (
            ("same", "Use this session's model for workers"),
            ("inherit", "Clear this session's worker model override"),
        ):
            if option.startswith(needle):
                yield Completion(option, start_position=-len(fragment), display_meta=meta)
        allowed: tuple[str, ...] = ()
        invalid_allowed = False
        agents_state = (getattr(self, "state", None) or {}).get("agents")
        if isinstance(agents_state, dict):
            allowed = tuple(
                m for m in agents_state.get("allowed_models") or () if isinstance(m, str) and m
            )
            invalid_allowed = bool(agents_state.get("invalid_allowed_models"))
        elif hasattr(self, "_session_directory_for_policy"):
            policy = agent_policy.load_policy(self._session_directory_for_policy(create=False))
            allowed, invalid_allowed = policy.allowed_models, policy.invalid_allowed_models
        if invalid_allowed:
            return
        if allowed:
            for spec in allowed:
                if needle in spec.casefold():
                    yield Completion(
                        spec, start_position=-len(fragment), display_meta="Allowed worker model"
                    )
            return
        for name, members in list_chains().items():
            entry = f"{CHAIN_PREFIX}{name}"
            if needle in entry.casefold():
                yield Completion(
                    entry, start_position=-len(fragment), display_meta=" -> ".join(members)
                )
        for model in latest_models(single_models(self.model_suggestions()), keep=self.model):
            if not model.startswith(CHAIN_PREFIX) and needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))

    async def subagents(self, argument: str) -> None:
        """`/subagents` lists the models delegate_task may pick; `MODEL ...` or `off` sets them."""
        from pcode.agent import subagent_menu

        names = list(dict.fromkeys(argument.split()))
        project = from_project("subagent_models")
        if not names:
            configured = subagent_models()
            if not configured:
                self.view.note(
                    "No sub-agent models: sub-agents run on the session's model. "
                    "/subagents MODEL [MODEL ...] lists others for delegate_task; it can also take "
                    "any provider:model name per delegation."
                )
                return
            menu, problems = await asyncio.to_thread(subagent_menu, configured)
            lines = [
                "Sub-agent models listed for delegate_task (without one, the session's model)"
                + (", set by this workspace's .pcode/preferences.json" if project else "")
                + ":",
                *(f"  {name}" for name in menu),
                *(f"Unavailable, left out: {problem}" for problem in problems),
                "/subagents MODEL [MODEL ...] replaces the list; /subagents off clears it.",
            ]
            self.view.note("\n".join(lines))
            return
        if not self.model:
            raise ValueError("/subagents requires a live model session.")
        if project:
            # A saved user choice would change nothing while the overlay decides.
            raise ValueError(
                "This workspace's .pcode/preferences.json sets subagent_models; change it "
                "with pcode config project set|unset subagent_models."
            )
        if names == ["off"]:
            names = []
        else:
            # Resolve before saving, so an unknown provider or a missing login is
            # refused here rather than silently left out of the menu.
            _, problems = await asyncio.to_thread(subagent_menu, names)
            if problems:
                raise ValueError("\n".join(problems))
        # Refuse before writing, so the preference cannot drift from the session.
        self.reload("")
        try:
            save_preferences(subagent_models=",".join(names))
        except (OSError, ValueError) as error:
            # The reload reads the saved list, so without it nothing would change.
            self.reload_requested = False
            raise ValueError(f"Could not save subagent_models: {error}") from error
        # Resolving checks only the provider and login, not the model id, and the
        # catalog is not exhaustive: flag what it does not know without refusing.
        known = set(await asyncio.to_thread(self.model_suggestions))
        if unknown := [name for name in names if name not in known]:
            self.view.warning(
                f"Not in the /model catalog, so check the spelling: {', '.join(unknown)}"
            )
        chosen = ", ".join(names) if names else "none; sub-agents run on the session's model"
        self.view.note(f"Sub-agent models: {chosen}. Reloading.")

    def model_list_completions(self, argument: str):
        """Complete the word being typed in `/subagents` from the /model catalog.

        Names already typed are not offered again, and `off` only as the first word.
        Only the newest version of each family (and the session's model) is
        offered; older names still work.
        """
        from prompt_toolkit.completion import Completion

        from pcode.models import latest_models
        from pcode.teams import single_models

        words = argument.split()
        fragment = words.pop() if words and not argument[-1].isspace() else ""
        if words[:1] == ["off"]:
            return
        if not words and "off".startswith(fragment):
            yield Completion(
                "off", start_position=-len(fragment), display_meta="Only the session's model"
            )
        needle = fragment.casefold()
        for model in latest_models(single_models(self.model_suggestions()), keep=self.model):
            if model not in words and needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))

    async def set_advisor(self, argument: str) -> None:
        """`/advisor` picks the advisor; `MODEL` or `off` sets it; `--save` makes it the default.

        The choice is recorded in the session, so resuming it (or moving it into
        a host) keeps it, even after the default changes; `--save` also makes it
        the default for new sessions. It reaches the next turn: the agent
        resolves its advisor once per turn.
        """
        from pcode.advisor import SETTING, native_id

        words = argument.split()
        save = SAVE_FLAG in words
        words = [word for word in words if word != SAVE_FLAG]
        if len(words) > 1:
            raise ValueError(ADVISOR_USAGE)
        if not self.model:
            raise ValueError("/advisor requires a live model session.")
        if words:
            name = words[0]
        else:
            name = await self.pick_model(self.advisor.name)
            if name is None:
                self.view.note(f"Advisor: {self.advisor.name or 'off'}. {ADVISOR_USAGE}")
                return
        if name == "off":
            name = None
        else:
            from pcode.agent import side_model

            # Resolve now, so an unknown provider or a missing login is refused
            # here rather than leaving every turn without its advisor.
            await asyncio.to_thread(side_model, name)
            known = set(await asyncio.to_thread(self.model_suggestions))
            if name not in known:
                # A Claude advisor can run inside the turn's own request, where
                # Anthropic fails every request over a name it does not know.
                if native_id(name) is not None:
                    raise ValueError(f"Not in the /model catalog: {name}. Check the spelling.")
                self.view.warning(f"Not in the /model catalog, so check the spelling: {name}")
        self.advisor.name = name
        self.advisor.chosen = True
        session = getattr(self.runtime, "session", None)
        if session is not None:
            # Recorded now, not only with the next turn: a restart before it keeps it.
            record_advisor(self.advisor, session.info)
            try:
                session.save_info(touch=False)
            except OSError as error:
                self.view.warning(f"Could not record the advisor in this session: {error}")
        saved = ""
        if save:
            if name is None:
                from pcode.preferences import load_user_preferences, profile_preferences_path

                if profile_preferences_path() is not None and SETTING in load_user_preferences():
                    stored = self.persist_defaults(**{SETTING: None})
                else:
                    stored = self.forget_defaults(SETTING)
            else:
                stored = self.persist_defaults(**{SETTING: name})
            if stored:
                saved = " Saved as the default."
                if from_project(SETTING):
                    saved += (
                        " This workspace's .pcode/preferences.json also sets advisor_model, "
                        "and wins at launch."
                    )
        chosen = f"{name} (next turn)" if name else "off"
        self.view.note(f"Advisor: {chosen}.{saved}")

    def advisor_completions(self, argument: str):
        """Complete `/advisor`: a model from the /model catalog or `off`, then `--save`."""
        from prompt_toolkit.completion import Completion

        from pcode.teams import single_models

        words = argument.split()
        fragment = words.pop() if words and not argument[-1].isspace() else ""
        if SAVE_FLAG not in words and fragment and SAVE_FLAG.startswith(fragment):
            yield Completion(
                SAVE_FLAG, start_position=-len(fragment), display_meta="Make it the default"
            )
        if [word for word in words if word != SAVE_FLAG] or fragment.startswith("-"):
            return
        if "off".startswith(fragment):
            yield Completion("off", start_position=-len(fragment), display_meta="No advisor")
        needle = fragment.casefold()
        for model in single_models(self.model_suggestions()):
            if needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))

    def reload(self, argument: str) -> None:
        if argument:
            raise ValueError("/reload takes no arguments.")
        self._check_reloadable()
        if self.activity.busy or self.activity.queued_prompts:
            raise ValueError("/reload is unavailable while working. Cancel or wait, then retry.")
        self.reload_requested = True

    def _check_reloadable(self) -> None:
        if not self.model or not hasattr(self.runtime, "replace_agent"):
            raise ValueError("/reload requires a live model session.")

    def request_extension_reload(self) -> None:
        """An extension's `request_reload`: now when idle, else once the running turn ends.

        Unlike a typed /reload, the extension has usually just changed what its
        `setup` contributes (`/browser attach`), so refusing mid-turn would
        only make the user retype it. The agent is never swapped under a
        request in flight: `consume` applies it between turns.
        """
        self._check_reloadable()
        if self.activity.busy or self.activity.queued_prompts:
            if not self.reload_pending:
                self.reload_pending = True
                self._extension_notice("Extensions reload once the running work finishes.", "info")
        else:
            self.reload_requested = True

    async def apply_pending_reload(self) -> None:
        """Run a reload an extension asked for mid-turn, now that no request is in flight."""
        if not self.reload_pending:
            return
        try:
            await self.reload_extensions()
        except Exception as error:
            self.view.error(error_message(error), title="Reload failed")

    async def reload_extensions(self) -> None:
        """Re-import every extension and rebuild the agent around the same conversation."""
        from pcode.agent import create_agent

        self.reload_requested = False
        self.reload_pending = False
        if not self.advisor.chosen:
            self.advisor.name = saved_advisor()
            self.advisor._native.clear()
        loaded = await asyncio.to_thread(self._load_extensions)
        # Construct first, so a failure leaves the previous agent in place.
        agent = await asyncio.to_thread(
            create_agent,
            self.model,
            self.workspace,
            loaded.capabilities,
            loaded.subagents,
            self.advisor,
        )
        apply_effort(agent, self.model, self.effort_for(self.model))
        apply_thinking(agent, self.model, self.activity.thinking_mode)
        self.extensions = loaded
        self.runtime.replace_agent(agent)
        await self.runtime.refresh_context()
        self.register_extension_commands()
        self.view.session_changed()
        count = len(loaded.extensions) - len(loaded.failed) - len(loaded.disabled)
        summary = f"Reloaded {count} extension{'s' if count != 1 else ''}"
        if loaded.disabled:
            summary += f", {len(loaded.disabled)} off"
        if loaded.failed:
            summary += f", {len(loaded.failed)} failed"
        # A changed tool list or instruction invalidates the cached prompt prefix.
        self.view.note(f"{summary}. The next request rebuilds the prompt cache.")
        for line in loaded.report(self.workspace):
            self.view.note("Extension " + line)

    def _extension_notice(self, text: str, level: str) -> None:
        """Route an extension's notice to the transcript from any thread."""
        show = {"warning": self.view.warning, "error": self.view.error}.get(level, self.view.note)
        loop = self._loop
        if (
            loop is not None
            and loop.is_running()
            and threading.current_thread() is not threading.main_thread()
        ):
            loop.call_soon_threadsafe(show, text)
        else:
            show(text)

    def _load_extensions(self, workspace: Path | None = None):
        from pcode.ext import ExtensionUI, load_extensions

        ui = ExtensionUI(
            self._extension_notice,
            self.request_extension_reload,
            browser_action=getattr(self.view, "browser_action", None),
            gui_action=getattr(self.view, "gui_action", None),
            confirm=getattr(self.view, "confirm", None),
            workspace_action=(
                getattr(self.view, "workspace_action", None) if self.conductor_mode else None
            ),
        )
        if self.conductor_mode:
            from pcode.conductor_tools import load_conductor_extensions

            return load_conductor_extensions(
                workspace or self.workspace,
                ui,
                session_dir=self.session_dir,
                context_provider=lambda: self.conductor_context,
            )
        return load_extensions(
            workspace or self.workspace,
            ui,
            session_dir=self.session_dir,
        )

    # --- Runtime and model switching ---

    def _create_runtime(self):
        """Import and construct the backend off the terminal's event loop."""
        from pcode.agent import create_agent
        from pcode.live import AgentRuntime

        self.extensions = self._load_extensions()
        # Off the loop: an /advisor typed while this runs is newer and wins.
        if self._saved_session is not None and not self.advisor.chosen:
            adopt_advisor(self.advisor, self._saved_session.info)
        agent_kwargs = {"conductor_mode": True} if self.conductor_mode else {}
        runtime = AgentRuntime(
            create_agent(
                self.model,
                self.workspace,
                self.extensions.capabilities,
                self.extensions.subagents,
                self.advisor,
                **agent_kwargs,
            ),
            self._saved_session,
            session_factory=self._create_session if self.save_sessions else None,
        )
        runtime.record_settings = self._record_settings
        runtime.team = self.team
        return runtime

    def _create_session(self, model: str | None = None):
        from pcode.sessions import SavedSession

        identity, self._session_id = self._session_id, None
        session = SavedSession.create(
            model or self.model, self.workspace, self.session_dir, identity=identity
        )
        if self.rate_limit_fallback_from or self.team:
            session.info.rate_limit_fallback_from = self.rate_limit_fallback_from
            self._record_settings(session.info)
            with suppress(OSError):
                session.save_info(touch=False)
        if self.worktree_owner and session.info.id != self.worktree_owner:
            from pcode.worktree import adopt

            # A `/new` session inherits the worktree made for this process.
            adopt(self.workspace, self.worktree_owner, session.info.id)
        if self.task_id:
            self._bind_task_to_session(self.task_id, session.info.id)
            self.task_id = None
        return session

    def bind_task(self, task_id: str) -> None:
        """Bind a local task to the current session, or remember it until one is created."""
        session = getattr(self.runtime, "session", None)
        if session is not None and getattr(session, "info", None) is not None:
            self._bind_task_to_session(task_id, session.info.id)
            if self.task_id and self.task_id != task_id:
                self._release_task_claim(self.task_id)
            self.task_id = None
        else:
            if self.task_id and self.task_id != task_id:
                self._release_task_claim(self.task_id)
            self.task_id = task_id

    def _release_task_claim(self, task_id: str) -> None:
        from pcode.tasks import TaskError, TaskStore

        try:
            TaskStore(self.workspace).release_claim(task_id)
        except OSError, TaskError:
            pass

    def _bind_task_to_session(self, task_id: str, session_id: str) -> None:
        from pcode.tasks import TaskError, TaskStore

        try:
            TaskStore(self.workspace).bind_session(task_id, session_id)
        except OSError, TaskError:
            pass

    def _mark_session_tasks_done(self, project: Path) -> None:
        session = getattr(self.runtime, "session", None)
        session_id = getattr(getattr(session, "info", None), "id", None)
        if not session_id:
            return
        from pcode.tasks import TaskError, TaskStore

        try:
            TaskStore(project).mark_done_for_session(session_id)
        except OSError, TaskError:
            pass

    async def warn_outdated(self) -> None:
        """Warn when PyPI has a newer release. Run as a background task: it may hit the network."""
        from pcode.update_check import check_in_background

        if notice := await check_in_background():
            self.view.warning(notice)

    async def switch_model(self, model: str) -> None:
        """Adopt a model now, even mid-turn: the turn's next request goes to it.

        A running turn follows the runtime's agent between requests (see
        `live.FollowAgent`), so the switch lands where steering does. The
        request in flight keeps its model; a `$MODEL` or `+EFFORT` turn keeps
        its own to the end.
        """
        # Read before the agent is built: the turn can end, or another start,
        # while it is.
        previous, running, borrowed = self.model, self.turn_running(), self.borrowed_turn
        await self.activate_model(model)
        if running and self.turn_running() and self.model != previous:
            self.view.note(
                f"This turn stays on {borrowed.model or previous}; the next one uses {model}."
                if borrowed is not None
                else f"The request in flight finishes on {previous}; the next one uses {model}."
            )

    async def _adopt_failover_model(
        self,
        model: str,
        *,
        from_spec: str,
        previous_model: str | None,
        previous_fallback: str | None,
        generation: int,
    ) -> None:
        """Promote a rate-limit fallback model into the session's active agent.

        Leaves the user's saved default preference (`preferences.json`) untouched while
        updating the live runtime, `session.json`, and UI so subsequent prompts go
        straight to the fallback model.
        """
        from pcode.agent import create_agent
        from pcode.live import AgentRuntime

        def rollback() -> None:
            if self._model_generation != generation:
                return
            self._pending_failover_model = None
            self.model = previous_model
            self.rate_limit_fallback_from = previous_fallback
            self.view.session_changed()

        try:
            if self.extensions is None:
                self.extensions = await asyncio.to_thread(self._load_extensions)
            capabilities = self.extensions.capabilities if self.extensions else ()
            subagents = self.extensions.subagents if self.extensions else ()
            agent_kwargs = {"conductor_mode": True} if self.conductor_mode else {}
            agent = await asyncio.to_thread(
                create_agent,
                model,
                self.workspace,
                capabilities,
                subagents,
                self.advisor,
                **agent_kwargs,
            )
        except Exception as error:  # noqa: BLE001 - adoption failure must not break a completed turn.
            if self._model_generation != generation:
                return
            rollback()
            self.view.warning(
                f"Could not switch session to fallback model {model}: {error_message(error)}"
            )
            return
        except BaseException:
            rollback()
            raise
        if self._model_generation != generation:
            retire = getattr(agent.model, "retire", None)
            if callable(retire):
                retire()
            return
        apply_effort(agent, model, self.effort_for(model))
        apply_thinking(agent, model, self.activity.thinking_mode)
        save = self.save_sessions or getattr(self.runtime, "session_factory", None) is not None
        factory = (lambda: self._create_session(model)) if save else None
        if isinstance(self.runtime, AgentRuntime):
            saved = self.runtime.session
            if saved is not None:
                prev_saved_model = saved.info.model
                prev_saved_fallback = saved.info.rate_limit_fallback_from
                prev_saved_served = saved.info.served_model
                saved.info.model = model
                saved.info.rate_limit_fallback_from = from_spec
                saved.info.served_model = None
                try:
                    saved.save_info()
                except OSError:
                    saved.info.model = prev_saved_model
                    saved.info.rate_limit_fallback_from = prev_saved_fallback
                    saved.info.served_model = prev_saved_served
            self.runtime.replace_agent(agent)
            self.runtime.session_factory = factory
            self._pending_failover_model = None
            await self.runtime.refresh_context()
        else:
            self._pending_failover_model = None
        if self._model_generation != generation:
            return
        self.model = model
        self.rate_limit_fallback_from = from_spec
        self._persist_session_context()
        self.view.session_changed()

    async def activate_model(self, model: str) -> None:
        """Run the conversation on `model` from its next request.

        A `team:NAME` runs it on the team's lead and makes the team the
        session's; any other model drops the team.
        """
        from pcode.agent import create_agent
        from pcode.live import AgentRuntime
        from pcode.teams import is_team_spec, resolve_team

        if is_team_spec(model):
            if self.conductor_mode:
                raise ValueError(
                    "Conductor uses a single model; model teams are for project sessions."
                )
            team = await asyncio.to_thread(resolve_team, model)
            model = team.lead
        else:
            team = None
        recovering = self.startup_error is not None
        starting = recovering or (self.starts_on_model and not self.model)
        if model == self.model and not recovering and self._pending_failover_model is None:
            self._model_generation += 1
            was_fallback = self.rate_limit_fallback_from is not None
            team_changed = team != self.team
            self.rate_limit_fallback_from = None
            if was_fallback and isinstance(self.runtime, AgentRuntime):
                saved = self.runtime.session
                if saved is not None and saved.info.rate_limit_fallback_from is not None:
                    saved.info.rate_limit_fallback_from = None
                    with suppress(OSError):
                        saved.save_info(touch=False)
            self._set_team(team)
            self._persist_model(model)
            if was_fallback or team_changed:
                self.view.session_changed()
                self.view.note(self._model_note(model))
            else:
                self.view.note(f"Already using {team.spec if team else model}.")
            return
        if starting and self.extensions is None:
            self.extensions = await asyncio.to_thread(self._load_extensions)
        # Construct first: a missing provider/login must leave the old session intact.
        capabilities = self.extensions.capabilities if self.extensions else ()
        subagents = self.extensions.subagents if self.extensions else ()
        agent_kwargs = {"conductor_mode": True} if self.conductor_mode else {}
        agent = await asyncio.to_thread(
            create_agent,
            model,
            self.workspace,
            capabilities,
            subagents,
            self.advisor,
            **agent_kwargs,
        )
        apply_effort(agent, model, self.effort_for(model))
        apply_thinking(agent, model, self.activity.thinking_mode)
        save = self.save_sessions or getattr(self.runtime, "session_factory", None) is not None
        factory = (lambda: self._create_session(model)) if save else None
        if recovering:
            await self._finish_startup(AgentRuntime(agent, self._saved_session))
        if isinstance(self.runtime, AgentRuntime):
            saved = self.runtime.session
            if saved is not None:
                previous_model = saved.info.model
                previous_fallback = saved.info.rate_limit_fallback_from
                previous_served = saved.info.served_model
                saved.info.model = model
                saved.info.rate_limit_fallback_from = None
                saved.info.served_model = None
                try:
                    saved.save_info()
                except OSError:
                    saved.info.model = previous_model
                    saved.info.rate_limit_fallback_from = previous_fallback
                    saved.info.served_model = previous_served
                    raise
            self.runtime.replace_agent(agent)
            self.runtime.session_factory = factory
        elif starting:
            await self._finish_startup(AgentRuntime(agent, session_factory=factory))
        else:
            self.runtime = AgentRuntime(agent, session_factory=factory)
        # Picking the first model (a task with none and no saved default) keeps it.
        if self.model is not None and model != self.model:
            self.session_effort = None
        self._model_generation += 1
        self._pending_failover_model = None
        self.rate_limit_fallback_from = None
        self.activity.failed_auth_provider = ""
        self._cancel_auth_watch()
        self.model = model
        self._set_team(team)
        await self.runtime.refresh_context()
        self._persist_session_context()
        self._persist_model(model)
        self.save_sessions = save
        if starting and not self.conductor_mode:
            self.mcp_defaults_requested = True
        if recovering:
            self.startup_error = None
            if self.resuming and not self.conversation_shown:
                # The state first, so a host's terminals know which journal to read.
                self.view.session_changed()
                self.view.replay_conversation()
                self.conversation_shown = True
        self.view.session_changed()
        self.view.note(f"{self._model_note(model)} Continuing the current conversation.")
        self.show_startup_context()
        self.warn_without_credentials()

    # --- Model teams ---

    def _set_team(self, team: "Team | None") -> None:
        """Make `team` the session's (None for none), recorded in its manifest at once."""
        self.team = team
        if hasattr(self.runtime, "team"):
            self.runtime.team = team
        session = getattr(self.runtime, "session", None)
        info = getattr(session, "info", None)
        value = team.as_dict() if team else None
        if info is None or getattr(info, "team", None) == value:
            return
        info.team = value
        with suppress(OSError):
            session.save_info(touch=False)

    def _record_settings(self, info) -> None:
        """Copy the session's /advisor and team choices into its manifest (`SessionInfo`)."""
        record_advisor(self.advisor, info)
        info.team = self.team.as_dict() if self.team else None

    def _persist_model(self, model: str) -> None:
        """Save `model` as the default, with the team (or none) beside it."""
        updates: dict[str, str | None] = {"model": model}
        # Conductor keeps its own model; teams are for project sessions.
        if not self.conductor_mode and (self.team or load_preferences().get("team")):
            updates["team"] = self.team.name if self.team else None
        self.persist_defaults(**updates)

    @property
    def served_model(self) -> str | None:
        """The model answering for this session when the provider swapped its own for it.

        Tied to the model it answered for, so choosing another clears it.
        """
        model, served = self._served
        return served if model == self.model else None

    def restore_served_model(self, info) -> None:
        """Take a saved session's `served_model`, if it was saved for the model in use."""
        self._served = (info.model, info.served_model)

    def _response_ended(self, event) -> None:
        """Show which model answered when it is not the session's, and when it is again."""
        from pcode.accounts import strip_profile
        from pcode.fallback_chains import is_chain_spec

        # A `$MODEL` turn runs on its own choice, which says nothing about the session's.
        if not self.model or not event.model or self.borrowed_turn is not None:
            return
        if not is_chain_spec(self.model):
            # A swap of the model /model just switched away from, still in flight.
            asked = f"{event.provider}:{event.requested}"
            if event.requested and asked != strip_profile(self.model):
                return
        served = f"{event.provider}:{event.model}" if event.requested else None
        # Checked apart from what is shown: a new session's file starts without it.
        saved = getattr(self.runtime, "session", None)
        if (
            saved is not None
            and saved.info.model == self.model
            and saved.info.served_model != served
        ):
            saved.info.served_model = served
            with suppress(OSError):
                saved.save_info(touch=False)
        if served != self.served_model:
            self._served = (self.model, served)
            self.view.session_changed()

    def _model_note(self, model: str) -> str:
        team = self.team
        if team is None:
            return f"Model: {model}."
        return f"Team {team.spec}: {team.lead} leads; workers run on {team.worker}."

    @staticmethod
    def _team_rows() -> list[dict[str, str]]:
        from pcode.teams import list_teams

        return [{"name": t.name, "lead": t.lead, "worker": t.worker} for t in list_teams().values()]

    def _adopt_startup_team(self) -> None:
        """Expand the team a session starts on, before its agent is built.

        A `team:NAME` model (`-m` or resolved from the saved `team` default by
        `default_startup_model`) runs on the team's lead. If a saved default
        team no longer exists on disk, it is dropped from defaults and falls
        back to the saved plain `model` with a warning. A resumed session on
        its saved model gets back the team snapshot it recorded; an explicit
        plain model (`-m <lead>` or task model) stays plain.
        """
        from pcode.teams import TEAM_PREFIX, Team, get_team, is_team_spec, parse_team_name

        model = self.model or ""
        if self.conductor_mode:
            if is_team_spec(model):
                raise ValueError(
                    "Conductor uses a single model; model teams are for project sessions."
                )
            self.team = None
            return
        if is_team_spec(model):
            name = parse_team_name(model) or ""
            team = get_team(name)
            if team is not None:
                self.model, self.team = team.lead, team
                return
            preferences = load_preferences()
            saved_team = str(preferences.get("team") or "").strip().removeprefix(TEAM_PREFIX)
            fallback = str(preferences.get("model") or "").strip()
            if saved_team == name and fallback and not is_team_spec(fallback):
                self.view.warning(
                    f"The saved team {TEAM_PREFIX}{name} no longer exists; starting on {fallback}."
                )
                self.persist_defaults(team=None)
                self.model, self.team = fallback, None
                return
            if saved_team == name:
                self.persist_defaults(team=None)
            raise ValueError(f"Unknown model team: {TEAM_PREFIX}{name}. List with /team.")
        saved = self._saved_session
        if self.resuming and saved is not None:
            self.team = Team.from_dict(saved.info.team) if saved.info.model == model else None
            return

    async def manage_teams(self, argument: str) -> None:
        """`/team`: list, add, show, remove, use, or leave model teams."""
        from pcode.teams import (
            TEAM_PREFIX,
            get_team,
            list_teams,
            remove_team,
            save_team,
            validate_team_name,
        )

        tokens = argument.split()
        action = tokens[0].lower() if tokens else "list"
        if action == "list":
            if len(tokens) > 1:
                raise ValueError("Usage: /team list")
            teams = list_teams()
            if not teams:
                self.view.note(
                    "No model teams configured. Add one with `/team add NAME LEAD WORKER`, "
                    "then pick it with `/model team:NAME` or `/team use NAME`."
                )
                return
            active = self.team.name if self.team else None
            lines = ["Model teams (lead -> worker; pick with /model team:NAME or /team use NAME):"]
            lines.extend(
                f"  {team.spec}: {team.lead} -> {team.worker}"
                + ("  (active)" if name == active else "")
                for name, team in teams.items()
            )
            self.view.note("\n".join(lines))
            return
        if action == "add":
            if len(tokens) != 4:
                raise ValueError("Usage: /team add NAME LEAD WORKER")
            name = tokens[1].removeprefix(TEAM_PREFIX)
            team = save_team(name, tokens[2], tokens[3])
            self._model_suggestions = None
            self.view.note(f"Saved model team {team.spec}: {team.lead} -> {team.worker}.")
            # The session on this team takes the new definition now; others
            # take it when they pick the team again.
            if self.team is not None and self.team.name == team.name and team != self.team:
                await self.switch_model(team.spec)
            else:
                self.view.session_changed()
            return
        if action == "show":
            if len(tokens) != 2:
                raise ValueError("Usage: /team show NAME")
            name = tokens[1].removeprefix(TEAM_PREFIX)
            team = get_team(name)
            if team is None:
                raise ValueError(f"Unknown model team: {TEAM_PREFIX}{name}. List with /team.")
            self.view.note(f"{team.spec}\n  Lead: {team.lead}\n  Worker: {team.worker}")
            return
        if action in ("remove", "rm", "delete"):
            if len(tokens) != 2:
                raise ValueError("Usage: /team remove NAME")
            name = tokens[1].removeprefix(TEAM_PREFIX)
            removed = remove_team(name)
            self._model_suggestions = None
            if not removed:
                self.view.note(f"No model team named {TEAM_PREFIX}{name}.")
                return
            note = f"Removed model team {TEAM_PREFIX}{name}."
            if self.team is not None and self.team.name == name:
                note += " This session keeps it until you pick another model."
            self.view.session_changed()
            self.view.note(note)
            return
        if action == "use":
            if len(tokens) != 2:
                raise ValueError("Usage: /team use NAME")
            name = validate_team_name(tokens[1].removeprefix(TEAM_PREFIX))
            await self.switch_model(TEAM_PREFIX + name)
            return
        if action == "off":
            if len(tokens) != 1:
                raise ValueError("Usage: /team off")
            if self.team is None:
                self.view.note("No model team is active.")
                return
            left = self.team
            self._set_team(None)
            if self.model and not self.rate_limit_fallback_from:
                self._persist_model(self.model)
            self.view.session_changed()
            self.view.note(f"Left team {left.spec}; staying on {self.model}.")
            return
        raise ValueError(
            "Usage: /team [list | add NAME LEAD WORKER | show NAME | remove NAME | use NAME | off]"
        )

    def team_completions(self, argument: str):
        """Tab completions for `/team` team names and model specs."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import latest_models
        from pcode.teams import list_teams, single_models

        if not argument or " " not in argument:
            # Top-level subcommands come from Command.arguments in SlashCompleter.
            return
        trailing = argument[-1].isspace()
        words = argument.split()
        action = words[0].lower()
        fragment = "" if trailing else words[-1]
        completed = words[1:] if trailing else words[1:-1]
        if action in ("show", "remove", "rm", "delete", "use", "add") and not completed:
            needle = fragment.removeprefix("team:").casefold()
            for name, team in list_teams().items():
                if needle in name.casefold():
                    yield Completion(
                        name,
                        start_position=-len(fragment),
                        display_meta=f"{team.lead} -> {team.worker}",
                    )
            return
        if action != "add" or len(completed) > 2:
            return
        needle = fragment.casefold()
        for name, members in list_chains().items():
            entry = f"{CHAIN_PREFIX}{name}"
            if needle in entry.casefold():
                yield Completion(
                    entry, start_position=-len(fragment), display_meta=" -> ".join(members)
                )
        for model in latest_models(single_models(self.model_suggestions()), keep=self.model):
            if not model.startswith(CHAIN_PREFIX) and needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))

    # --- Effort ---

    def effort_for(self, model: str | None) -> str | None:
        """The effort to build `model`'s agent with: this session's own, else the saved one."""
        if self.session_effort and (self.model is None or model == self.model):
            return self.session_effort
        return self._saved_effort(model)

    def _saved_effort(self, model: str | None) -> str | None:
        if self.conductor_mode:
            return load_preferences().get("conductor_effort") or "default"
        return effort_for(model)

    def reasoning_deadline(self) -> str:
        if self.current_effort() != "persistent" or not self.turn_running():
            return ""
        from pcode.compaction import reasoning_deadline

        if self.model.partition(":")[0].partition("@")[0] == "openai-codex":
            return self.runtime.context.codex_deadline
        cutoff = reasoning_deadline(self.runtime.context_history or ())
        if cutoff and cutoff["run_id"] == self.runtime.context.run_id:
            return cutoff["item"]["deadline"]
        return ""

    def current_effort(self) -> str:
        if not self.model:
            return "n/a"
        from pcode.preferences import current_effort, effort_setting

        if self._pending_failover_model is not None:
            if effort_setting(self.model, None) is None:
                return "n/a"
            return self.effort_for(self.model) or "default"
        return current_effort(getattr(self.runtime, "agent", None), self.model)

    def effort_arguments(self) -> tuple[str, ...]:
        return (*EFFORTS, "persistent") if supports_persistent(self.model) else EFFORTS

    def restart_effort(self) -> str | None:
        """Carry a session's fixed effort across host restart, never the opt-in."""
        if self.session_effort == "persistent":
            return self._effort_before_persistent
        return self.session_effort

    def persistent(self, argument: str) -> None:
        if not supports_persistent(self.model):
            self.view.flash("Persistent mode requires GPT-6.3 Astra on OpenAI or Codex.")
            return
        agent = getattr(self.runtime, "agent", None)
        if agent is None or self._pending_failover_model is not None:
            self.view.flash("Persistent mode is unavailable until the agent has started.")
            return
        current = self.current_effort()
        active = current == "persistent"
        enable = argument == "on" if argument else not active
        if enable != active:
            if enable:
                # Another session can change the saved effort while this one runs.
                self._effort_before_persistent = current
                self.session_effort = "persistent"
            else:
                self.session_effort = self._effort_before_persistent
                self._effort_before_persistent = None
            apply_effort(agent, self.model, self.effort_for(self.model) or "default")
        self.view.flash(f"Effort: {self.current_effort()} (this session only).")

    def effort(self, argument: str) -> None:
        value = argument.strip().lower()
        if value == "persistent":
            self.persistent("on")
            return
        agent = getattr(self.runtime, "agent", None)
        adopting = self._pending_failover_model is not None
        gated = (
            effort_setting(self.model, None) is None
            if adopting
            else (agent is not None and effort_setting(self.model, agent.model) is None)
        )
        usage = f"Usage: /effort {'|'.join(self.effort_arguments())}"
        if not value:
            self.view.flash(
                effort_unavailable(self.model)
                if gated
                else f"Effort: {self.current_effort()}. {usage}"
            )
            return
        if value not in EFFORTS:
            self.view.flash(usage)
            return
        if agent is None:
            self.view.flash("Effort is unavailable until the agent has started.")
            return
        # `default` clears a level saved before the model was known to be gated,
        # so it stays allowed where setting one does not.
        if gated and value != "default":
            self.view.flash(effort_unavailable(self.model))
            return
        # Replace rather than mutate: a request already sent keeps its settings,
        # and a running turn's next request reads the new ones. While failover
        # adoption is pending, `agent` still belongs to the previous model; the
        # saved effort is applied as soon as the adopted agent is built.
        if not adopting:
            apply_effort(agent, self.model, value)
            apply_thinking(agent, self.model, self.activity.thinking_mode)
        self.session_effort = None
        if not self.rate_limit_fallback_from:
            self.persist_defaults(model=self.model)
        # Per model: raising effort on one model must not raise it on the next.
        # In Conductor mode, keep effort independent of project session defaults.
        try:
            if self.conductor_mode:
                save_preferences(conductor_effort=value)
            else:
                save_model_effort(self.model, value)
        except OSError, ValueError:
            self.view.warning("Could not save defaults; this selection applies only here.")
        if gated:
            self.view.flash(f"Cleared the saved effort; {self.model} has no effort control.")
            return
        self.view.flash(f"Effort: {self.current_effort()} (next request).")

    def adjust_effort(self, direction: int) -> None:
        levels = ("low", "medium", "high", "xhigh")
        current = self.current_effort()
        if current == "persistent":
            if direction < 0:
                self.effort("xhigh")
            return
        # The provider default is unspecified; use medium as the starting point.
        index = levels.index(current) if current in levels else 1
        self.effort(levels[max(0, min(len(levels) - 1, index + direction))])

    # --- Session overviews ---

    def session_overview(self) -> list[tuple[str, str]]:
        """Label/value rows describing the live conversation.

        One source for the `/status` notes and popup, so the
        two can never drift into describing the same session differently.
        """
        if not self.model:
            return [
                ("Model", "none · tools: none · network: none"),
                ("Preview turns", str(self.runtime.turns)),
                ("Mode", "Canned replies only. Pick a model with /model for a real agent."),
            ]
        totals = self.runtime.totals
        saved = self.runtime.session
        # What the session is called leads: it is what tells sessions apart,
        # and below the overhead rows it falls off a short terminal.
        from pcode.trust import is_folder_trusted

        rows = [
            *([("Name", saved.info.name)] if saved and saved.info.name else []),
            *([("Title", saved.info.title)] if saved and saved.info.title else []),
            ("Model", self.model),
            *(
                [("Answering", f"{self.served_model} (swapped by the provider)")]
                if self.served_model
                else []
            ),
            *(
                [("Team", f"{self.team.spec}: {self.team.lead} → {self.team.worker}")]
                if self.team
                else []
            ),
            ("Effort", self.current_effort()),
            *([("Advisor", self.advisor.name)] if self.advisor.name else []),
            ("Sub-agents", self._agents_overview_value()),
            ("Workspace", str(self.workspace)),
            *(
                [("Trust", "untrusted (authority=none · /trust yes)")]
                if not is_folder_trusted(self.workspace)
                else []
            ),
            ("Turns", str(self.runtime.turns)),
            ("Tokens in/out", f"{self.runtime.input_tokens}/{self.runtime.output_tokens}"),
            # A cache read costs a fraction of an uncached token and a write costs
            # more than one, so the split is the part worth watching.
            (
                "Input cached read/write",
                f"{totals.cache_read}/{totals.cache_write} (uncached {totals.uncached_input})",
            ),
            ("Tools", "Coder tools enabled; no sandbox."),
            *self.overhead_overview(),
            (
                "Automatic compaction",
                self.autocompact_state() + " · /compact [focus] · /autocompact on|off|200k|auto",
            ),
        ]
        if saved:
            rows += [
                ("Session", saved.info.id),
                ("Saved in", str(saved.directory)),
                ("Started", saved.info.created[:16]),
                ("Updated", saved.info.updated[:16]),
            ]
        elif self.runtime.session_factory is not None:
            rows.append(("Session", "Will be saved after your first prompt."))
        else:
            rows.append(("Session", "Saving disabled; in memory only."))
        tree = getattr(self.runtime, "tree", None)
        if tree and tree.nodes:
            rows.append(("Branches", f"{len(tree.nodes)} turns in /tree"))
        mcp = getattr(self.runtime, "mcp", None)
        if enabled := sorted(getattr(mcp, "enabled", ()) or ()):
            rows.append(("MCP", ", ".join(enabled)))
        return rows + self.context_overview()

    def overhead_overview(self) -> list[tuple[str, str]]:
        """Attribute the fixed part of the prompt: instructions, assets, tool schemas.

        Read from the last request rather than re-derived, so the rows describe
        what the provider was actually sent. Nothing is available before the
        first request, where the alternative would be a parallel guess at a
        system prompt only the agent flow can resolve.
        """
        from pcode.context_breakdown import overhead_rows
        from pcode.context_usage import context_window
        from pcode.model_metadata import ContextWindowError

        parameters = getattr(self.runtime, "request_parameters", None)
        if parameters is None:
            return [("Prompt overhead", "Measured on the first model request.")]
        try:
            resolved = getattr(getattr(self.runtime, "agent", None), "model", None)
            window = context_window(resolved or self.model)
        except ContextWindowError:
            window = None
        if window and (cap := self.compact_cap()):
            # Measured against the budget compaction actually leaves, as the footer is.
            window = min(window, cap)
        return overhead_rows(parameters, window=window)

    # --- Slow command jobs ---

    def defer(self, label: str, detail: str, job: Callable[[], list[str]]) -> None:
        """Run a slow command's work under a system badge, or inline without a terminal.

        Handlers run on the terminal's event loop, so a job that takes seconds
        would freeze the screen with nothing to show for it. With a live
        terminal the work is picked up by the command loop, which paints a
        `◈ label ▸ detail` row (distinct from a model turn) and runs the job
        in a thread. The job returns lines for the transcript; a ValueError
        becomes the usual command error. A job started mid-turn leaves the
        turn's live row alone and says what it is doing in a notice instead.
        """
        if not self.interactive:
            self._report(job())
            return
        self.job_requested = (label, detail, job)

    def _report(self, lines: list[str]) -> None:
        """Show a job's lines as one note, so its own indentation sets the hierarchy."""
        if lines:
            self.view.note("\n".join(lines))

    async def perform_job(self) -> None:
        assert self.job_requested is not None
        label, detail, job = self.job_requested
        self.job_requested = None
        if self.activity.prompt_state == "running":
            await self._perform_job_alongside(label, detail, job)
            return
        self.activity.busy = True
        self.activity.start_prompt(label, kind="system", detail=detail)
        self.view.redraw()
        state = "failed"
        try:
            lines = await asyncio.to_thread(job)
            state = "done"
        except ValueError as error:
            self.view.error(str(error))
        else:
            self._report(lines)
        finally:
            self.activity.finish_prompt(state)
            self.activity.busy = bool(self.activity.queued_prompts)
            self.view.redraw()

    async def _perform_job_alongside(
        self, label: str, detail: str, job: Callable[[], list[str]]
    ) -> None:
        """Run a job beside a live turn without taking over or ending its row."""
        self.activity.flash(f"{label} \u25b8 {detail}\u2026" if detail else f"{label}\u2026")
        try:
            lines = await asyncio.to_thread(job)
        except ValueError as error:
            self.view.error(str(error))
        else:
            self._report(lines)
        finally:
            self.activity.notice = ""
            self.view.redraw()

    def usage(self, argument: str) -> None:
        from pcode.usage import usage_provider_for, usage_report

        arg = argument.strip()
        if arg == "all":
            target = None
        elif arg:
            target = arg
        else:
            target = usage_provider_for(self.model)
        self.defer("Checking usage", target or "", lambda: usage_report(target))

    # --- Worktrees ---

    def worktree(self, argument: str) -> None:
        from pcode import worktree

        action = argument or "status"
        if action == "list":
            self.view.note(worktree.listing(self.workspace) or "Not a git repository.")
            return
        if action == "clean":
            # Works from the mainline too, where the leftovers are most visible.
            self.defer("Cleaning worktrees", "", lambda: worktree.clean(self.workspace))
            return
        linked = worktree.describe(self.workspace)
        if linked is None:
            self.view.note(
                f"{self.workspace} is not a linked worktree. Start one with "
                "`pcode --worktree` or `/config set worktree on`."
            )
            return
        if action == "status":
            dirty = worktree.is_dirty(linked.path)
            count = worktree.unmerged_commits(linked)
            self.view.note(f"Worktree: {linked.path} (branch {linked.branch})")
            mainline = worktree.mainline_branch(linked.main)
            self.view.note(f"Mainline: {linked.main} ({mainline})")
            self.view.note(
                f"{count} unmerged commit{'s' if count != 1 else ''}"
                + (", uncommitted changes" if dirty else "")
            )
            return
        if action == "merge":
            # Allowed mid-turn: merge refuses a dirty tree, so it never runs
            # over uncommitted edits the model has in flight.
            self.defer("Merging worktree", linked.branch, lambda: [worktree.merge(linked)])
            return
        if self.activity.busy:
            raise ValueError("Wait for the current turn to finish before changing the worktree.")
        if action == "resolve":
            if not self.model:
                raise ValueError("/worktree resolve needs a live model session.")
            files = worktree.conflicted_files(linked.path)
            if not files:
                raise ValueError("No merge conflicts to resolve; run /worktree merge first.")
            # A prompt in command clothing, dispatched like a skill.
            self.skill_requested = worktree.resolve_prompt(linked, files)
        elif action == "remove":
            if worktree.unmerged_commits(linked):
                raise ValueError("Branch has unmerged commits; /worktree merge first.")

            def remove() -> list[str]:
                result = worktree.remove(linked)
                self.workspace_removed = True  # Not for the next turn to recreate.
                self._leave_worktree(linked)
                return [result, "This session's workspace no longer exists; /quit."]

            self.defer("Removing worktree", linked.branch, remove)
        elif action == "finish":
            # Refusals raise before anything is deleted, so the session stays put.
            def finish() -> list[str]:
                result = worktree.finish(linked)
                self.workspace_removed = True
                self._mark_session_tasks_done(linked.main)
                self._leave_worktree(linked)
                self.running = False
                return [f"\u2713 {result}"]

            self.defer("Finishing worktree", linked.branch, finish)

    def _leave_worktree(self, linked) -> None:
        """Point the saved session at the mainline so `pcode -c` still finds a directory."""
        session = getattr(self.runtime, "session", None)
        if session is None:
            return
        session.info.workspace = str(linked.main)
        try:
            session.save_info()
        except OSError:
            pass
        from pcode.sessions import forget_refs

        # Its review checkpoint was of the checkout just removed.
        forget_refs(session.info)

    # --- Startup and new conversations ---

    def show_startup_context(self) -> None:
        """Warn about extensions that failed to load, each only once.

        What did load (instructions, skills, extensions) is the same at every
        launch and lands wherever startup happens to finish, often mid-replay,
        so it lives in `/status` instead. A model switch re-runs this, hence
        the dedup.
        """
        if self.extensions is None:
            return
        for extension, line in zip(
            self.extensions.extensions, self.extensions.report(self.workspace), strict=True
        ):
            if not extension.enabled or extension.loaded:
                continue
            line = "Extension " + line
            if line not in self._startup_context_shown:
                self._startup_context_shown.add(line)
                self.view.warning(line)

    def context_overview(self) -> list[tuple[str, str]]:
        """`/status` rows for what this session loaded beyond pcode's defaults."""
        rows = []
        files = getattr(self.runtime, "instruction_files", None)
        if files is not None and (labels := files()):
            rows.append(("Instructions", ", ".join(labels)))
        if self.skill_command_names:
            rows.append(("Skills", ", ".join(self.skill_command_names)))
        if self.extensions is not None:
            # Shipped defaults are not news; /extensions lists everything.
            names = [
                extension.name
                for extension in self.extensions.extensions
                if extension.enabled and extension.loaded and extension.scope != "bundled"
            ]
            if names:
                rows.append(("Extensions", ", ".join(names)))
        return rows

    def warn_without_credentials(self) -> None:
        """Say so at startup, not on the first prompt.

        An `anthropic:` model without `ANTHROPIC_API_KEY` is built with
        `defer_model_check`, so its agent keeps the unresolved model string and
        the terminal opens looking healthy. Report it before the first prompt
        fails.
        """
        if not (self.model or "").startswith("anthropic:"):
            return
        agent = getattr(self.runtime, "agent", None)
        if agent is None or not isinstance(getattr(agent, "model", None), str):
            return
        from pcode.models import anthropic_credential_hint

        self.view.warning(
            "ANTHROPIC_API_KEY is not set, so prompts will fail. " + anthropic_credential_hint()
        )

    def rename(self, argument: str) -> None:
        """Name the saved session, so /resume can list and find it by that name.

        Bare, the conversation's own model is asked for a name in the background.
        """
        session = getattr(self.runtime, "session", None)
        if session is None:
            raise ValueError("Nothing is saved yet; /rename works after the first prompt.")
        from pcode.tool_display import plain

        # One line, no control characters, and short enough for a list row.
        name = plain(" ".join(plain(argument, None).split()), 80)
        if not name:
            self.start_rename(session)
            return
        # A name typed now wins over one still being asked for.
        self.cancel_rename()
        self._save_name(session, None if name == "-" else name)
        self.view.flash(f"Session named: {name}" if name != "-" else "Session name cleared.")

    def _save_name(self, session, name: str | None) -> None:
        session.info.name = name
        try:
            # A name is not activity: the session keeps its place and date in /resume.
            session.save_info(touch=False)
        except OSError as error:
            raise ValueError(f"Could not save the name: {error}") from error
        self.view.session_changed()

    def start_rename(self, session) -> None:
        """Ask the conversation's model to name `session`, beside whatever is running.

        In a task, not awaited: a command holds queued prompts back until it
        returns, and the answer can take as long as a model request does.
        """
        if not self.model:
            raise ValueError("No model to ask for a name. Usage: /rename NAME")
        if self.startup_pending or self.startup_error is not None:
            raise ValueError("The model can name this once the agent has started; /rename NAME")
        runtime = self.runtime
        # Mid-turn, the request in flight counts: it is what a side question sees.
        if not (getattr(runtime, "history", None) or getattr(runtime, "context_history", None)):
            raise ValueError("Nothing to name yet. Usage: /rename NAME")
        if self.rename_task is not None and not self.rename_task.done():
            self.view.flash("Already asking the model for a name.")
            return
        self.rename_task = asyncio.create_task(self._suggest_name(session))
        self.view.flash("Asking the model for a name…")

    async def _suggest_name(self, session) -> None:
        from pcode.aside import ASIDE_TIMEOUT_SECONDS, retire_reply
        from pcode.diagnostics import provider_context
        from pcode.error_report import error_message
        from pcode.session_naming import RENAME_REQUEST, clean_title

        try:
            # A side question's deadline: a stalled provider must not hold off
            # every later /rename, and a host's idle stop, for good.
            async with asyncio.timeout(ASIDE_TIMEOUT_SECONDS):
                options = (
                    await self.target_options(SideTarget())
                    if self._pending_failover_model is not None
                    else {}
                )
                # Sent as it is: the side question framing would ask for an answer.
                reply = await self.runtime.aside(
                    RENAME_REQUEST, framing=str, headless=True, **options
                )
        except Exception as error:  # noqa: BLE001 - nobody else is waiting to report it.
            # The warning is redacted as a turn's is, so the frames go where a turn's do.
            agent = getattr(self.runtime, "agent", None)
            ctx_model = (
                self.model
                if self._pending_failover_model is not None and self.model
                else (agent.model if agent is not None else None)
            )
            session.record_error(
                error,
                run_id="rename",
                provider_context=provider_context(ctx_model) if ctx_model is not None else None,
                detail="Session name request (/rename)",
            )
            reason = (
                f"no answer within {ASIDE_TIMEOUT_SECONDS}s"
                if isinstance(error, TimeoutError)
                else error_message(error)
            )
            self.view.warning(f"Could not name the session: {reason}")
            return
        retire_reply(reply)
        name = clean_title(reply.answer)
        if not name:
            self.view.warning("Could not name the session: the model gave no name.")
            return
        # /new and /resume cancel this; anything else that swapped it is not ours.
        if getattr(self.runtime, "session", None) is not session:
            return
        try:
            self._save_name(session, name)
        except ValueError as error:
            self.view.warning(str(error))
            return
        self.view.flash(f"Session named: {name}")
        self.view.redraw()

    def cancel_rename(self) -> bool:
        """Stop a bare /rename's request; whether one was running."""
        task = self.rename_task
        if task is None or task.done():
            return False
        task.cancel()
        return True

    def session_title(self) -> str:
        """What the session is called: its /rename name, else its asked-for title."""
        session = getattr(self.runtime, "session", None)
        if session is None:
            return ""
        return session.info.name or session.info.title or ""

    def rate_limit_notice(self, text: str) -> None:
        """Flash a `claude:` plan-usage change unless `claude_rate_limit_notices` is off."""
        if not self.running or self.superseded:
            return
        setting = SETTINGS["claude_rate_limit_notices"]
        if load_preferences().get("claude_rate_limit_notices", setting.default) != "on":
            return
        self.view.flash(text)

    def model_swap_warning(self, text: str) -> None:
        """Leave a warning in the transcript when another Claude model answered."""
        if self.running and not self.superseded:
            # A headless command counts a warning as its own failure (`/compact`).
            show = self.view.warning if self.turn_running() else self.view.note
            show(text)

    def start_naming(self, prompt: str | None = None) -> None:
        """Ask for a title in the background, once, for a saved session that has none.

        `prompt` is the session's first prompt when the caller has it; without
        one it is read from the journal.
        """
        from pcode.models import runs_own_loop

        session = getattr(self.runtime, "session", None)
        # Antigravity titles its own session (`AgentRuntime.title_notice`).
        if session is None or not self.model or runs_own_loop(self.model):
            return
        info = session.info
        if info.name or info.title or info.id in self._naming_tried:
            return
        if self.naming_task is not None and not self.naming_task.done():
            return
        setting = SETTINGS["session_naming"]
        if load_preferences().get("session_naming", setting.default) != "on":
            return
        self._naming_tried.add(info.id)
        self.naming_task = asyncio.create_task(self._name_session(session, self.model, prompt))

    def apply_provider_title(self, title: str) -> None:
        """Save a session title pushed by the model itself (`session_info_update`)."""
        from pcode.session_naming import clean_title

        session = getattr(self.runtime, "session", None)
        if session is None or session.info.name or session.info.title:
            return
        setting = SETTINGS["session_naming"]
        if load_preferences().get("session_naming", setting.default) != "on":
            return
        cleaned = clean_title(title)
        if not cleaned:
            return
        session.info.title = cleaned
        try:
            session.save_info(touch=False)
        except OSError:
            return
        self.view.session_changed()
        self.view.redraw()

    async def _name_session(self, session, model: str, prompt: str | None) -> None:
        import logging

        from pcode.session_naming import suggest_title
        from pcode.sessions import session_turns

        try:
            if not (prompt and prompt.strip()):
                turns = await asyncio.to_thread(
                    session_turns, session.info, session.directory.parent
                )
                prompt = next(
                    (turn.prompt for turn in turns or () if turn.prompt.strip() and not turn.side),
                    "",
                )
            if not prompt:
                return
            title = await suggest_title(model, prompt, workspace=self.workspace)
        except Exception as error:  # noqa: BLE001 - a title is never worth an error.
            logging.getLogger(__name__).debug("session title failed: %s", error)
            return
        # Renamed meanwhile. /new and /resume cancel this, so the session is still open.
        if not title or session.info.name or getattr(self.runtime, "session", None) is not session:
            return
        session.info.title = title
        try:
            session.save_info(touch=False)
        except OSError:
            return
        self.view.session_changed()
        self.view.redraw()

    def cancel_naming(self) -> None:
        """Another conversation is opening: its title and name requests go.

        Its title may be asked again; a name only when /rename asks.
        """
        if self.naming_task is not None and not self.naming_task.done():
            self.naming_task.cancel()
        self.cancel_rename()
        self._naming_tried.clear()
        if hasattr(self.runtime, "title_notice"):
            self.runtime.title_notice = lambda title: None

    def naming(self) -> bool:
        """Whether a title or name is being asked for."""
        return any(
            task is not None and not task.done() for task in (self.naming_task, self.rename_task)
        )

    async def stop_naming(self) -> None:
        """Cancel title and name requests and wait them out, before provider processes stop."""
        tasks = [task for task in (self.naming_task, self.rename_task) if task is not None]
        self.cancel_naming()
        await asyncio.gather(*tasks, return_exceptions=True)

    def new(self, argument: str) -> None:
        if argument:
            # The terminal takes `/new PROMPT` (runs_in_terminal); a script cannot.
            raise ValueError("/new PROMPT starts a background session from the terminal.")
        self.cancel_naming()
        self._clear_mcp_ui_state()
        self.runtime.reset()
        # A started task's effort was for its conversation, not the next one.
        if self.session_effort is not None:
            self.session_effort = None
            if (agent := getattr(self.runtime, "agent", None)) is not None and self.model:
                apply_effort(agent, self.model, self._saved_effort(self.model) or "default")
                apply_thinking(agent, self.model, self.activity.thinking_mode)
        # On the host too, not just this terminal's copy, so one attaching later agrees.
        self.activity.turn_outcome = ""
        self.activity.failed_auth_provider = ""
        self._cancel_auth_watch()
        self._served = (None, None)
        self.view.conversation_reset("New conversation")
        if not self.conductor_mode:
            self.view.note(
                "Context reset; MCP servers are off unless marked enabled. Screen cleared; "
                "input history is unchanged."
            )
            if self.model and self.runtime.session:
                self.view.note(f"Saving session: {self.runtime.session.info.id}")
            self.mcp_defaults_requested = True
        # The old conversation's name leaves the tab with it.
        self.view.session_changed()

    async def delete(self, argument: str) -> None:
        from pcode.host_protocol import forget_stopped
        from pcode.sessions import SessionError, delete_session

        session = getattr(self.runtime, "session", None)
        if session is None:
            raise ValueError("Nothing is saved yet; /delete removes a saved session.")
        identity = session.info.id
        root = session.directory.parent
        await self.stop_naming()
        self._clear_mcp_ui_state()
        self.runtime.reset()
        # Drain after reset so no newly-settled /btw starts recording to the old
        # session and any in-flight write finishes before the directory is removed.
        await self.side_records_settled()
        error: str | None = None
        try:
            await asyncio.to_thread(delete_session, identity, root)
        except (SessionError, OSError) as exc:
            error = str(exc)
        if error is None:
            forget_stopped(identity)
        # On the host too, not just this terminal's copy, so one attaching later agrees.
        self.activity.turn_outcome = ""
        self.activity.failed_auth_provider = ""
        self._cancel_auth_watch()
        self._served = (None, None)
        self.view.conversation_reset("New conversation")
        if error is not None:
            self.view.warning(f"Could not delete session {identity[:8]}: {error}")
        elif not self.conductor_mode:
            self.view.note(
                f"Deleted session {identity[:8]}. Context reset; MCP servers are off unless "
                "marked enabled. Screen cleared; input history is unchanged."
            )
        if not self.conductor_mode:
            self.mcp_defaults_requested = True
        # The old conversation's name leaves the tab with it.
        self.view.session_changed()

    async def select_model(self, argument: str) -> None:
        """Pick a model in the terminal, or switch directly when an argument is given."""
        target = argument.strip()
        if target:
            await self.switch_model(target)
            return
        model = await self.pick_model(
            self.team.spec if self.team else self.model,
            teams=not self.conductor_mode,
        )
        if model is not None:
            await self.switch_model(model)

    async def pick_model(self, current: str | None, *, teams: bool = False) -> str | None:
        """The /model picker over the reachable providers and configured chains.

        `teams` lists `team:NAME` entries first, for picking the session's model.
        """
        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import active_providers, model_catalog
        from pcode.teams import TEAM_PREFIX, list_teams

        providers = await asyncio.to_thread(active_providers, self.model)
        chains = await asyncio.to_thread(list_chains)
        chain_entries = [f"{CHAIN_PREFIX}{name}" for name in chains]
        if teams:
            names = await asyncio.to_thread(list_teams)
            chain_entries = [*(f"{TEAM_PREFIX}{name}" for name in names), *chain_entries]
        if not providers and not chain_entries:
            self.view.note(
                "No active model providers. Use /login to sign in, "
                "set ANTHROPIC_API_KEY, run codex login, or export another "
                "provider's API key (see docs/providers.md). "
                "If model_providers is set, check that it allows an active provider."
            )
            return None
        values = [*chain_entries, *model_catalog(providers, current)]
        picker_providers = set(providers) | {"chain"}
        if teams:
            picker_providers.add("team")
        return await self.view.choose_model(values, picker_providers, current)

    def model_command_completions(self, argument: str):
        """Complete `/model` arguments: `team:NAME` and `chain:NAME` entries, then the catalog."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.teams import is_team_spec, list_teams

        if " " in argument:
            return
        needle = argument.casefold()
        if not getattr(self, "conductor_mode", False):
            for team in list_teams().values():
                if needle in team.spec.casefold():
                    yield Completion(
                        team.spec,
                        start_position=-len(argument),
                        display_meta=f"{team.lead} -> {team.worker}",
                    )
        for name, members in list_chains().items():
            entry = f"{CHAIN_PREFIX}{name}"
            if needle in entry.casefold():
                yield Completion(
                    entry,
                    start_position=-len(argument),
                    display_meta=" -> ".join(members),
                )
        for model in self.model_suggestions():
            if (
                not model.startswith(CHAIN_PREFIX)
                and not is_team_spec(model)
                and needle in model.casefold()
            ):
                yield Completion(model, start_position=-len(argument))

    def manage_chains(self, argument: str) -> None:
        """`/chain`: list, add, show, or remove named model fallback chains."""
        from pcode.fallback_chains import (
            CHAIN_PREFIX,
            expand_failover_plan,
            get_chain,
            list_chains,
            remove_chain,
            save_chain,
        )
        from pcode.profiles import (
            DEFAULT_PROFILE_NAME,
            active_profile_fallback_models,
            active_profile_id,
            active_profile_name,
            set_profile_fallback_models,
        )

        tokens = argument.split()
        action = tokens[0].lower() if tokens else "list"
        if action == "list":
            if len(tokens) > 1:
                raise ValueError("Usage: /chain list")
            chains = list_chains()
            backups = active_profile_fallback_models()
            profile_label = active_profile_name() or DEFAULT_PROFILE_NAME
            if not chains and not backups:
                self.view.note(
                    "No fallback chains configured. "
                    "Add one with `/chain add NAME MODEL1 MODEL2 ...`, "
                    "then select it with `/model chain:NAME` or `$chain:NAME`, "
                    "or set rate-limit backups with `/chain backup set MODEL1 MODEL2 ...`."
                )
                return
            lines: list[str] = []
            if chains:
                lines.append(
                    "Fallback chains (use with /model chain:NAME, -m chain:NAME, or $chain:NAME):"
                )
                lines.extend(
                    f"  {CHAIN_PREFIX}{name}: {' -> '.join(members)}"
                    for name, members in chains.items()
                )
            if backups:
                if lines:
                    lines.append("")
                lines.append(f"Rate-limit backups ({profile_label}): {' -> '.join(backups)}")
            self.view.note("\n".join(lines))
            return
        if action in ("backup", "backups"):
            profile_id = active_profile_id()
            profile_label = active_profile_name() or DEFAULT_PROFILE_NAME
            if len(tokens) == 1:
                backups = active_profile_fallback_models()
                if not backups:
                    self.view.note(
                        f"No rate-limit backups configured for profile {profile_label}. "
                        "Set them with `/chain backup set MODEL1 [MODEL2 ...]` "
                        "or in Settings > Profiles."
                    )
                    return
                self.view.note(f"Rate-limit backups ({profile_label}): {' -> '.join(backups)}")
                return
            sub = tokens[1].lower()
            if sub == "clear":
                if len(tokens) != 2:
                    raise ValueError("Usage: /chain backup clear")
                set_profile_fallback_models(profile_id, [])
                self.view.note(f"Cleared rate-limit backups for profile {profile_label}.")
                return
            models = tokens[2:] if sub == "set" else tokens[1:]
            if not models:
                raise ValueError("Usage: /chain backup [set MODEL1 [MODEL2 ...] | clear]")
            saved = set_profile_fallback_models(profile_id, models)
            self.view.note(
                f"Saved rate-limit backups for profile {profile_label}: {' -> '.join(saved)}."
            )
            return
        if action == "add":
            if len(tokens) < 3:
                raise ValueError("Usage: /chain add NAME MODEL1 [MODEL2 ...]")
            name = tokens[1].removeprefix(CHAIN_PREFIX)
            models = tokens[2:]
            saved = save_chain(name, models)
            self._model_suggestions = None
            self.refresh_live_model()
            self.view.note(f"Saved fallback chain {CHAIN_PREFIX}{name}: {' -> '.join(saved)}.")
            return
        if action == "show":
            if len(tokens) != 2:
                raise ValueError("Usage: /chain show NAME")
            name = tokens[1].removeprefix(CHAIN_PREFIX)
            members = get_chain(name)
            if members is None:
                raise ValueError(f"Unknown fallback chain: {CHAIN_PREFIX}{name}. List with /chain.")
            lines = [f"{CHAIN_PREFIX}{name}: {' -> '.join(members)}"]
            try:
                expanded = expand_failover_plan(f"{CHAIN_PREFIX}{name}")
            except ValueError as error:
                lines.append(f"Warning: {error}")
            else:
                specs = [c.spec for c in expanded]
                if specs != members:
                    lines.append(f"Expanded order: {' -> '.join(specs)}")
            self.view.note("\n".join(lines))
            return
        if action in ("remove", "rm", "delete"):
            if len(tokens) != 2:
                raise ValueError("Usage: /chain remove NAME")
            name = tokens[1].removeprefix(CHAIN_PREFIX)
            removed = remove_chain(name)
            self._model_suggestions = None
            if removed:
                self.view.note(f"Removed fallback chain {CHAIN_PREFIX}{name}.")
            else:
                self.view.note(f"No fallback chain named {CHAIN_PREFIX}{name}.")
            return
        raise ValueError(
            "Usage: /chain [list | add NAME MODEL1 MODEL2 ... | show NAME | remove NAME | "
            "backup [set MODEL1 ... | clear]]"
        )

    def chain_completions(self, argument: str):
        """Tab completions for `/chain` subcommands, chain names, and model entries."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import latest_models

        if not argument or " " not in argument:
            # Top-level subcommands come from Command.arguments in SlashCompleter.
            return
        trailing = argument[-1].isspace()
        words = argument.split()
        action = words[0].lower()
        fragment = "" if trailing else words[-1]
        completed = words[1:] if trailing else words[1:-1]

        if action in ("show", "remove", "rm", "delete"):
            if completed:
                return
            needle = fragment.removeprefix(CHAIN_PREFIX).casefold()
            for name, members in list_chains().items():
                if needle in name.casefold():
                    yield Completion(
                        name,
                        start_position=-len(fragment),
                        display_meta=" -> ".join(members),
                    )
            return
        if action in ("backup", "backups"):
            if not completed:
                needle = fragment.casefold()
                for sub, desc in (
                    ("set", "Set ordered rate-limit backup models or chains"),
                    ("clear", "Clear this profile's rate-limit backups"),
                ):
                    if needle in sub:
                        yield Completion(sub, start_position=-len(fragment), display_meta=desc)
            if completed and completed[0].lower() == "clear":
                return
            used = set(completed[1:] if completed and completed[0].lower() == "set" else completed)
            needle = fragment.casefold()
            for name, members in list_chains().items():
                entry = f"{CHAIN_PREFIX}{name}"
                if entry not in used and needle in entry.casefold():
                    yield Completion(
                        entry,
                        start_position=-len(fragment),
                        display_meta=" -> ".join(members),
                    )
            from pcode.teams import single_models

            for model in latest_models(single_models(self.model_suggestions()), keep=self.model):
                if (
                    not model.startswith(CHAIN_PREFIX)
                    and model not in used
                    and needle in model.casefold()
                ):
                    yield Completion(model, start_position=-len(fragment))
            return
        if action == "add":
            if not completed:
                # Completing the new/existing chain name.
                needle = fragment.casefold()
                for name, members in list_chains().items():
                    if needle in name.casefold():
                        yield Completion(
                            name,
                            start_position=-len(fragment),
                            display_meta=" -> ".join(members),
                        )
                return
            # Completing model specs (after `add NAME`).
            used = set(completed[1:])
            needle = fragment.casefold()
            for name, members in list_chains().items():
                if name == completed[0]:
                    continue
                entry = f"{CHAIN_PREFIX}{name}"
                if entry not in used and needle in entry.casefold():
                    yield Completion(
                        entry,
                        start_position=-len(fragment),
                        display_meta=" -> ".join(members),
                    )
            from pcode.teams import single_models

            for model in latest_models(single_models(self.model_suggestions()), keep=self.model):
                if (
                    not model.startswith(CHAIN_PREFIX)
                    and model not in used
                    and needle in model.casefold()
                ):
                    yield Completion(model, start_position=-len(fragment))

    def manage_accounts(self, argument: str) -> None:
        """`/accounts`: list, reorder, rename, or remove multi-account profiles."""
        from pcode.accounts import (
            DEFAULT_PROFILE,
            all_configured_accounts,
            configured_profiles,
            remove_profile,
            rename_profile,
            reorder_profiles,
        )

        tokens = argument.split()
        action = tokens[0].lower() if tokens else "list"
        if action == "list":
            if len(tokens) > 2:
                raise ValueError("Usage: /accounts [list [PROVIDER]]")
            if len(tokens) == 2:
                provider = tokens[1]
                profiles = configured_profiles(provider)
                if not profiles:
                    self.view.note(
                        f"No configured accounts for {provider}. "
                        f"Add one with `/login {provider}@PROFILE`."
                    )
                    return
                formatted = ", ".join(
                    f"{idx}. {p}{' (default)' if p == DEFAULT_PROFILE else ''}"
                    for idx, p in enumerate(profiles, start=1)
                )
                self.view.note(f"Accounts for {provider}: {formatted}")
                return
            accounts = all_configured_accounts()
            if not accounts:
                self.view.note(
                    "No configured multi-account profiles. "
                    "Add one with `/login PROVIDER@PROFILE` "
                    "(e.g. `/login openai-codex@work` or `/login anthropic@personal`), "
                    "then use `PROVIDER@PROFILE:MODEL` or `PROVIDER@*:MODEL`."
                )
                return
            lines = [
                "Configured accounts by provider (in rotation order for PROVIDER@*:MODEL):",
                *(
                    f"  {provider}: "
                    + ", ".join(
                        f"{idx}. {p}{' (default)' if p == DEFAULT_PROFILE else ''}"
                        for idx, p in enumerate(profiles, start=1)
                    )
                    for provider, profiles in accounts.items()
                ),
                "Use `/accounts order PROVIDER P1 P2 ...`, `/accounts rename PROVIDER OLD NEW`, "
                "or `/accounts remove PROVIDER@PROFILE`.",
            ]
            self.view.note("\n".join(lines))
            return
        if action == "order":
            if len(tokens) < 3:
                raise ValueError("Usage: /accounts order PROVIDER PROFILE1 [PROFILE2 ...]")
            provider = tokens[1]
            new_order = reorder_profiles(provider, tokens[2:])
            self.refresh_live_model(changed_provider=provider, failover_only=True)
            self.view.note(f"Account rotation order for {provider}: {' -> '.join(new_order)}.")
            return
        if action == "rename":
            if len(tokens) != 4:
                raise ValueError("Usage: /accounts rename PROVIDER OLD NEW")
            provider, old_name, new_name = tokens[1], tokens[2], tokens[3]
            rename_profile(provider, old_name, new_name)
            self.refresh_live_model(changed_provider=provider, failover_only=True)
            self.view.note(
                f"Renamed account profile {provider}@{old_name} to {provider}@{new_name}."
            )
            return
        if action in ("remove", "rm", "delete", "logout"):
            if len(tokens) == 2 and "@" in tokens[1]:
                provider, _, profile = tokens[1].partition("@")
            elif len(tokens) == 3:
                provider, profile = tokens[1], tokens[2]
            else:
                raise ValueError("Usage: /accounts remove PROVIDER@PROFILE")
            removed = remove_profile(provider, profile)
            if removed:
                self.refresh_live_model(
                    changed_provider=provider, changed_profile=profile, failover_only=True
                )
                self.view.note(f"Removed account profile {provider}@{profile}.")
            else:
                self.view.note(f"No stored profile {provider}@{profile} to remove.")
            return
        raise ValueError(
            "Usage: /accounts [list [PROVIDER] | order PROVIDER P1 P2 ... | "
            "rename PROVIDER OLD NEW | remove PROVIDER@PROFILE]"
        )

    def accounts_completions(self, argument: str):
        """Tab completions for `/accounts` subcommands, providers, and profiles."""
        from prompt_toolkit.completion import Completion

        from pcode.accounts import all_configured_accounts, configured_profiles

        if not argument or " " not in argument:
            return
        trailing = argument[-1].isspace()
        words = argument.split()
        action = words[0].lower()
        fragment = "" if trailing else words[-1]
        completed = words[1:] if trailing else words[1:-1]
        accounts = all_configured_accounts()

        if action in ("remove", "rm", "delete", "logout"):
            if not completed:
                needle = fragment.casefold()
                for provider, profiles in accounts.items():
                    for profile in profiles:
                        target = f"{provider}@{profile}"
                        if needle in target.casefold():
                            yield Completion(target, start_position=-len(fragment))
            return
        if action == "list":
            if not completed:
                needle = fragment.casefold()
                for provider in accounts:
                    if needle in provider.casefold():
                        yield Completion(provider, start_position=-len(fragment))
            return
        if action in ("order", "rename"):
            if not completed:
                needle = fragment.casefold()
                for provider in accounts:
                    if needle in provider.casefold():
                        yield Completion(provider, start_position=-len(fragment))
                return
            provider = completed[0]
            if action == "rename" and len(completed) >= 2:
                return
            used = set(completed[1:])
            needle = fragment.casefold()
            for profile in configured_profiles(provider):
                if profile not in used and needle in profile.casefold():
                    yield Completion(profile, start_position=-len(fragment))

    def login_completions(self, argument: str):
        """Complete `PROVIDER@` suggestions for `/login PROVIDER@PROFILE`."""
        from prompt_toolkit.completion import Completion

        from pcode.accounts import API_KEY_PROVIDERS

        if " " in argument or not argument:
            return
        if "@" not in argument:
            candidates = sorted({"openai-codex", *API_KEY_PROVIDERS})
            needle = argument.casefold()
            for provider in candidates:
                entry = f"{provider}@"
                if entry.casefold().startswith(needle) and entry != argument:
                    yield Completion(
                        entry,
                        start_position=-len(argument),
                        display_meta="Add named profile",
                    )

    async def initialize_runtime(self) -> None:
        """Build the agent (off the event loop) and restore a resumed conversation."""
        self._loop = asyncio.get_running_loop()
        self._adopt_startup_team()
        if self._needs_runtime:
            # A cancelled to_thread await does not stop its thread. Keep ownership
            # until it finishes so a late-created runtime cannot leak on exit.
            task = asyncio.create_task(asyncio.to_thread(self._create_runtime))
            try:
                runtime = await asyncio.shield(task)
            except asyncio.CancelledError:
                try:
                    runtime = await task
                except Exception:
                    pass
                else:
                    runtime.close()
                raise
            agent = getattr(runtime, "agent", None)
            if agent is not None:
                apply_effort(agent, self.model, self.effort_for(self.model))
                apply_thinking(agent, self.model, self.activity.thinking_mode)
            await self._finish_startup(runtime)
        elif self.resuming:
            await self.runtime.restore()
            self._show_repair_notice(self.runtime)
            self.restore_side_threads()

    def _live_model_refresh_target(
        self,
        *,
        changed_provider: str | None = None,
        changed_profile: str | None = None,
        failover_only: bool = False,
    ) -> tuple[object, str, bool] | None:
        """Return `(agent, model_spec, is_failover)` when `agent.model` should be rebuilt."""
        agent = getattr(self.runtime, "agent", None)
        current = self.model or ""
        if agent is None or not current:
            return None
        from pcode.accounts import account_provider, parse_model_spec
        from pcode.fallback_chains import FailoverModel, is_chain_spec

        parsed = parse_model_spec(current)
        is_failover = (
            is_chain_spec(current) or parsed.is_wildcard or isinstance(agent.model, FailoverModel)
        )
        matches_single = False
        if not failover_only and not is_failover and changed_provider is not None:
            same_provider = account_provider(parsed.provider) == account_provider(changed_provider)
            if same_provider:
                if changed_profile is None:
                    matches_single = parsed.profile is None
                else:
                    matches_single = parsed.profile == changed_profile
        if not is_failover and not matches_single:
            return None
        return agent, current, is_failover

    def _apply_rebuilt_model(self, agent, rebuilt) -> None:
        previous = agent.model
        agent.model = rebuilt
        if previous is not rebuilt:
            retire = getattr(previous, "retire", None)
            if callable(retire):
                retire()

    def refresh_live_model(
        self,
        *,
        changed_provider: str | None = None,
        changed_profile: str | None = None,
        failover_only: bool = False,
    ) -> None:
        """Rebuild the live agent's model after account/chain changes."""
        target = self._live_model_refresh_target(
            changed_provider=changed_provider,
            changed_profile=changed_profile,
            failover_only=failover_only,
        )
        if target is None:
            return
        agent, current, is_failover = target
        from pcode.agent import resolve_model

        try:
            rebuilt = resolve_model(current)
        except Exception as error:
            if is_failover:
                self.view.warning(
                    f"Active model {current} could not be refreshed ({error}); "
                    "switch models with /model or add an account."
                )
            return
        self._apply_rebuilt_model(agent, rebuilt)

    async def refresh_live_model_async(
        self,
        *,
        changed_provider: str | None = None,
        changed_profile: str | None = None,
        failover_only: bool = False,
    ) -> None:
        """Async variant of `refresh_live_model` for `/login` and `/logout`."""
        target = self._live_model_refresh_target(
            changed_provider=changed_provider,
            changed_profile=changed_profile,
            failover_only=failover_only,
        )
        if target is None:
            return
        agent, current, is_failover = target
        from pcode.agent import resolve_model

        try:
            rebuilt = await asyncio.to_thread(resolve_model, current)
        except Exception as error:
            if is_failover:
                self.view.warning(
                    f"Active model {current} could not be refreshed ({error}); "
                    "switch models with /model or add an account."
                )
            return
        self._apply_rebuilt_model(agent, rebuilt)

    async def _finish_startup(self, runtime) -> None:
        """Adopt the first runtime: at launch, or from /model after launch failed."""
        self.runtime = runtime
        self._clear_mcp_ui_state()
        self._needs_runtime = False
        self.register_extension_commands()
        if self.resuming:
            await runtime.restore()
            self._show_repair_notice(runtime)
            saved = getattr(runtime, "session", None)
            if (
                saved is not None
                and self.rate_limit_fallback_from is None
                and saved.info.model == self.model
            ):
                self.rate_limit_fallback_from = saved.info.rate_limit_fallback_from
            if saved is not None:
                self.restore_served_model(saved.info)
            self._persist_session_context(only_if_missing=True, ignore_startup_pending=True)
            self.restore_side_threads()
            self._seen_stopped_host()
        if self.reload_pending and self.model and hasattr(runtime, "replace_agent"):
            await self.apply_pending_reload()

    def _show_repair_notice(self, runtime) -> None:
        """Say so when resuming rebuilt a crash-damaged history store."""
        session = getattr(runtime, "session", None)
        if notice := getattr(session, "repair_notice", None):
            self.view.warning(notice)
            session.repair_notice = None

    def _seen_stopped_host(self) -> None:
        """A resumed session is open here, so /attach stops listing its stopped host."""
        from pcode.host_protocol import forget_stopped

        session = getattr(self.runtime, "session", None)
        if session is not None:
            forget_stopped(session.info.id)

    # --- Resuming another saved conversation in this process ---

    async def resume_session(self, identity: str) -> None:
        from pydantic_ai.exceptions import UserError

        from pcode.agent import create_agent, is_unknown_model
        from pcode.live import AgentRuntime
        from pcode.sessions import SavedSession
        from pcode.worktree import leave_worktree

        current = getattr(self.runtime, "session", None)
        if current is not None and current.info.id == identity:
            self.view.note("This session is already active.")
            return
        saved = SavedSession.open(identity, self.session_dir, fork_if_open=True)
        try:
            if self.conductor_mode:
                saved_ws = Path(saved.info.workspace).resolve()
                if saved_ws != self.workspace.resolve():
                    raise ValueError(
                        "Conductor can only resume Conductor conversations for this profile; "
                        "open project sessions from the sidebar or use ask_host/send_to_host."
                    )
            await self._restore_resumed_workspace(saved.info)
            target = self._resume_workspace(saved.info)
            # A session from another worktree gets that worktree's extensions
            # and skills; the same workspace keeps what is already loaded.
            extensions = self.extensions
            if target != self.workspace:
                extensions = await asyncio.to_thread(self._load_extensions, target)
            capabilities = extensions.capabilities if extensions else ()
            subagents = extensions.subagents if extensions else ()
            retired = None
            agent_kwargs = {"conductor_mode": True} if self.conductor_mode else {}
            try:
                agent = create_agent(
                    saved.info.model, target, capabilities, subagents, self.advisor, **agent_kwargs
                )
            except UserError as error:
                # A provider pcode has since dropped (meridian:) leaves the
                # conversation stranded; carry it on with the model in use now.
                if not is_unknown_model(error) or not self.model:
                    raise
                retired = saved.info.model
                agent = create_agent(
                    self.model, target, capabilities, subagents, self.advisor, **agent_kwargs
                )
                saved.info.model = self.model
                saved.info.rate_limit_fallback_from = None
            apply_effort(agent, saved.info.model, self._saved_effort(saved.info.model))
            apply_thinking(agent, saved.info.model, self.activity.thinking_mode)
            runtime = AgentRuntime(agent, saved)
            await runtime.restore()
            await runtime.refresh_context()
        except BaseException:
            saved.abandon()
            raise
        # Keep the current conversation intact until recovery has succeeded.
        # Its title request ends first: the session it would save to is closing.
        await self.stop_naming()
        if target != self.workspace:
            # The worktree being left is tidied like at exit, but nobody is
            # asked: unmerged work stays put with a note on how to get back.
            leave_worktree(
                self.workspace,
                current,
                ask=None,
                notify=self.view.note,
                owner=self.worktree_owner,
                session_dir=self.session_dir,
            )
        # Side questions settled so far belong in the session being left.
        await self.side_records_settled()
        close = getattr(self.runtime, "close", None)
        if close is not None:
            close()
        if target != self.workspace:
            self._switch_workspace(target, extensions)
        self.runtime = runtime
        self._clear_mcp_ui_state()
        if adopt_advisor(self.advisor, saved.info):
            self.view.note(f"Advisor: {self.advisor.name or 'off'} (chosen in this session).")
        self._seen_stopped_host()
        self.restore_side_threads()
        self.session_effort = None  # a task's effort belongs to the conversation left
        self._model_generation += 1
        self._pending_failover_model = None
        self.model = saved.info.model
        self.rate_limit_fallback_from = (
            None if retired is not None else saved.info.rate_limit_fallback_from
        )
        self.restore_served_model(saved.info)
        from pcode.teams import Team

        # A session on a retired model carries on without its team.
        self._set_team(Team.from_dict(saved.info.team) if retired is None else None)
        self._persist_session_context(only_if_missing=True)
        self.session_dir = saved.directory.parent
        self.activity.prompt = ""
        self.activity.prompt_kind = "user"
        self.activity.prompt_detail = ""
        self.activity.turn_outcome = ""
        self.activity.failed_auth_provider = ""
        self._cancel_auth_watch()
        self.view.replay_conversation()
        self._show_repair_notice(runtime)
        if retired is not None:
            try:
                saved.save_info()
            except OSError:
                pass  # Unsaved, the next resume just falls back again.
            self.view.warning(
                f"{retired} is no longer available; continuing this conversation on "
                f"{saved.info.model}. /model picks another."
            )
        self.mcp_defaults_requested = True

    async def restore_workspace(self, *, show_status: bool = True) -> None:
        """Recreate this session's worktree if it was deleted from elsewhere.

        Otherwise every turn, side questions included, fails on the missing
        directory (`WorkspaceGuard`) until the session is resumed somewhere
        else. A side question passes `show_status=False`: the status line is
        the main turn's.
        """
        async with self._restoring_workspace:
            if self.workspace.is_dir() or self.workspace_removed:
                return
            session = getattr(self.runtime, "session", None)
            if session is not None and session.info.workspace != str(self.workspace):
                return  # Repointed on purpose (it was left or removed here).
            from pcode.worktree import restore

            info = session.info if session is not None else None
            owners = (self.worktree_owner, *self._session_ids(info))
            if show_status:
                self.activity.status = "Recreating workspace…"
            try:
                note = await asyncio.to_thread(restore, self.workspace, owners, io.StringIO())
            finally:
                if show_status:
                    self.activity.status = "Waiting for model…"
            if note:
                self.view.note(f"Workspace {note}")

    @staticmethod
    def _session_ids(info) -> tuple[str, ...]:
        """A session and the one it was copied from: both may tidy its worktree."""
        return () if info is None else (info.id, info.forked_from or "")

    async def _restore_resumed_workspace(self, info) -> None:
        """Recreate a resumed session's deleted worktree, if it is this repository's.

        A foreign one is left for `_resume_workspace` to refuse.
        """
        from pcode.worktree import repo_scope, restore, session_scope

        target = Path(info.workspace).resolve()
        if target.is_dir():
            return
        if target != self.workspace and session_scope(info) != repo_scope(self.workspace):
            return
        note = await asyncio.to_thread(restore, target, self._session_ids(info), io.StringIO())
        if note:
            self.view.note(f"Session workspace {note}")

    def _resume_workspace(self, info) -> Path:
        """Where a resumed session works: its own directory, if this repository's.

        Another worktree of the same repository is fine (the session browser
        lists them), another repository is not: the conversation's paths,
        instructions, and extensions would all be wrong there.

        A worktree removed from outside the session that owned it leaves no
        directory to go back to. The conversation is still worth resuming, so
        continue it here when this is the same repository.
        """
        from pcode.sessions import SessionError
        from pcode.worktree import repo_scope, session_scope

        target = Path(info.workspace).resolve()
        if target == self.workspace:
            return target
        if not target.is_dir():
            if session_scope(info) != repo_scope(self.workspace):
                raise SessionError(
                    f"Session workspace no longer exists: {target}. It belonged to another "
                    "repository, so this one cannot continue it."
                )
            self.view.note(
                f"Session workspace {target} no longer exists; continuing in {self.workspace}."
            )
            return self.workspace
        if repo_scope(target) != repo_scope(self.workspace):
            raise SessionError("Workspace differs; refusing cross-repo resume.")
        return target

    def _switch_workspace(self, workspace: Path, extensions) -> None:
        """Rebind everything keyed on the workspace to another worktree.

        The agent is the caller's to replace; this covers what the app itself
        derives from the path: extension commands, skill commands, and the
        status line (whose branch watcher picks the new path up on its own).
        Project preferences and trust are per repository, so they stay.
        """
        self.workspace = workspace
        self.workspace_removed = False
        self.extensions = extensions
        self.register_extension_commands()
        for name in self.skill_command_names:
            self.registry.unregister(name)
        self.register_skills()
        self.view.commands_changed()
        self.view.note(f"Workspace: {workspace}")

    # --- Side questions (/btw) and conversation branches (/tree) ---

    def aside_settled(self, aside) -> None:
        self.record_aside(aside)
        if aside.status == "answered":
            self.view.aside_answered(aside)
            # The user asked the thread to send itself (`send_to_host` to self).
            if summary := getattr(aside.reply, "summary", ""):
                if aside.fanout and aside.fanout in self._fanouts_summarized:
                    self.view.note(
                        f"Another model already sent this side question's summary; "
                        f"{aside.label or 'this one'}'s was not sent."
                    )
                else:
                    if aside.fanout:
                        self._fanouts_summarized.add(aside.fanout)
                    self._track_summary(self.send_side_summary(aside, summary))
            return
        if aside.status == "cancelled":
            self.view.note("Side question stopped.")
        else:
            on = f" on {aside.label}" if aside.label else ""
            self.view.warning(f"Side question{on} {aside.status}. {aside.error}".strip())
            saved = getattr(self.runtime, "session", None)
            if saved is not None and (saved.directory / "errors.log").exists():
                self.view.note(f"Diagnostics: {saved.directory / 'errors.log'}")
        # Not just a redraw: an attached terminal mirrors the status, and would
        # otherwise count a stopped or failed question as running forever.
        self.view.aside_changed(aside)

    def record_aside(self, aside) -> None:
        """Journal a settled side question as a branch of the conversation tree.

        In the background, since a question settles from a callback; see
        `AgentRuntime.record_aside`. A thread whose questions were not
        recorded still works here, but is gone once the session closes.
        """
        record = getattr(self.runtime, "record_aside", None)
        if record is None:
            return
        root = (self.asides.thread(aside.thread) or [aside])[0]

        async def run():
            async with self._side_lock:
                try:
                    aside.recorded = await record(aside, root.conversation)
                except Exception as error:
                    # The answer is still on screen; only its journal entry is lost.
                    with suppress(Exception):
                        self.record_aside_failure(aside, error)
                    return
            if aside.recorded:
                # A terminal attached to a host learns it can be followed up.
                self.view.aside_changed(aside)

        task = asyncio.create_task(run())
        self._side_records.add(task)
        task.add_done_callback(self._side_records.discard)

    async def side_records_settled(self) -> None:
        """Wait until every settled side question is in the journal."""
        if self._side_records:
            await asyncio.gather(*self._side_records, return_exceptions=True)

    def restore_side_threads(self) -> None:
        """Read the conversation's side threads back from its tree into `/btw`.

        After a resume: each recorded question returns as it settled, read,
        and a follow-up continues from its saved history (`side_reply`).
        """
        from time import monotonic

        if self.conductor_mode:
            return
        tree = getattr(self.runtime, "tree", None)
        if tree is None:
            return
        conversation = getattr(self.runtime, "conversation_id", "")
        restored = []
        for node in tree.nodes.values():
            side = node.side
            if not side:
                continue
            status = side.get("status") or {"completed": "answered"}.get(node.status, node.status)
            aside = Aside(
                question=node.prompt,
                id=node.id,
                model=side.get("model", ""),
                label=side.get("label", ""),
                effort=side.get("effort", ""),
                status=status,
                answer=node.response,
                activity="",
                error=side.get("error", ""),
                read=True,
                thread=side.get("thread") or node.id,
                conversation=conversation,
                parent=node.parent,
                bridged=side.get("kept", ""),
                recorded=True,
                session_id=side.get("session_id", ""),
            )
            if aside.thread == aside.id:
                aside.base = node.parent
            aside.finished = monotonic()
            aside.started = aside.finished - float(side.get("elapsed") or 0)
            restored.append(aside)
        for aside in self.asides.restore(restored):
            self.view.aside_changed(aside)

    async def side_reply(self, follows: Aside, *, resolve_model: bool = True) -> SideReply:
        """What a follow-up to `follows` continues from: its reply, else its saved node."""
        if (held := follows.reply) is not None:
            # A journaled reply released its messages; it is the same reply
            # (model and all) with them read back, so it replaces the held one.
            reply = await held.restored()
            if follows.reply is held:
                follows.reply = reply
            if (
                resolve_model
                and self._pending_failover_model is not None
                and follows.model == ""
                and reply.model is None
            ):
                chosen = await self.target_options(SideTarget(effort=follows.effort))
                model = chosen.get("model")
                conv_fn = getattr(self.runtime, "_model_conversation", None)
                conversation_id = (
                    conv_fn(model, "btw")
                    if callable(conv_fn)
                    else getattr(self.runtime, "conversation_id", "")
                )
                return SideReply(
                    answer=reply.answer,
                    messages=reply.messages,
                    conversation_id=conversation_id,
                    model=model,
                    settings=chosen.get("settings"),
                )
            return reply
        messages = await self.runtime.side_history(follows.id)
        chosen = (
            await self.target_options(SideTarget(follows.model, follows.effort))
            if resolve_model
            and (follows.model or follows.effort or self._pending_failover_model is not None)
            else {}
        )
        return SideReply(
            answer=follows.answer,
            messages=messages,
            conversation_id=follows.session_id or getattr(self.runtime, "conversation_id", ""),
            model=chosen.get("model"),
            settings=chosen.get("settings"),
        )

    async def _apply_aside_request(self, request) -> None:
        if request is None:
            return
        if request.action == "merge":
            await self.merge_thread(request.thread)
        else:
            self.start_summary(request)

    async def aside(self, argument: str) -> None:
        """`/btw [$MODEL[+EFFORT] | +EFFORT ...] QUESTION` asks beside the turn.

        Bare `/btw` reads the answers.
        """
        if self.conductor_mode:
            raise ValueError("/btw is not supported in Conductor.")
        models, question = parse_models(argument)
        if not question:
            if not self.asides.items:
                raise ValueError(
                    "No side threads yet. Start one with /side or /btw QUESTION; "
                    "it runs beside the conversation without interrupting it."
                )
            await self._apply_aside_request(await self.view.read_asides())
            return
        if not self.model:
            raise ValueError("/btw needs a model; this is a local UI preview.")
        if self.startup_pending or self.startup_error is not None:
            raise ValueError("/btw is unavailable until the agent has started.")
        for target in models:
            self.check_effort(target)
        started = await self.start_aside(question, models)
        if isinstance(started, list) and started:
            await self._apply_aside_request(await self.view.read_asides(thread=started[-1].thread))

    def qualified(self, target: SideTarget) -> SideTarget:
        """`target` with a bare model name put under this session's provider.

        Done before anything else reads the name (an `ask_host` model), so a bare name for the
        conversation's own model shares its cache and its effort is judged on
        the real provider. See `pcode.models.qualify_model`; `side_model`
        applies the same rule and its fallback to anything still bare.
        """
        from dataclasses import replace

        from pcode.models import qualify_model

        if not target.model:
            return target
        return replace(target, model=qualify_model(target.model, self.model))

    def check_effort(self, target: SideTarget) -> None:
        """Refuse an effort the way /effort refuses it, before anything starts.

        Rather than asking at an effort the provider would reject. The
        conversation's own model is judged on the object /effort judges, so
        one command cannot accept what the other refuses; another model is
        judged on its name, which is all that is known before `side_model`
        resolves it.
        """
        if not target.effort:
            return
        agent = getattr(self.runtime, "agent", None)
        name = target.model or self.model
        resolved = (
            getattr(agent, "model", None)
            if name == self.model and self._pending_failover_model is None
            else None
        )
        if effort_setting(name, resolved) is None:
            raise ValueError(effort_unavailable(name))

    async def target_options(self, target: SideTarget) -> dict:
        """How a run asks `target`: `AgentRuntime.aside`/`stream` keyword arguments.

        Another model is resolved now, so a bad name fails before anything is
        sent. The conversation's own model needs nothing, or, at another
        effort, its settings with that effort applied, taken now so a later
        /effort cannot reach a run already asked. While a mid-turn rate-limit
        failover is awaiting adoption (`_pending_failover_model`), `self.model`
        has already moved on while `self.runtime.agent` still holds the
        pre-failover model, so resolve `self.model` explicitly instead of
        reusing that stale agent.
        """
        from pcode.agent import side_model, with_effort

        if target.model not in ("", self.model):
            resolved = await asyncio.to_thread(side_model, target.model, target.effort, self.model)
            return {"model": resolved}
        if self._pending_failover_model is not None and self.model:
            resolved = await asyncio.to_thread(
                side_model,
                self.model,
                target.effort or self.effort_for(self.model) or "",
                self.model,
            )
            return {"model": resolved}
        if not target.effort:
            return {}
        agent = self.runtime.agent
        return {
            "settings": with_effort(self.model, agent.model, agent.model_settings, target.effort)
        }

    async def start_aside(
        self, question: str, models: list[SideTarget] | None = None
    ) -> list[Aside]:
        """Run a side question in the background, on the context available now.

        With `models`, one side question starts per target. The conversation's
        own model takes the default path, which shares its prompt cache; every
        other one is resolved first, so a bad name fails the command before
        anything starts. An effort on the conversation's own model stays on
        that path, with the effort applied to its settings for that question.
        """
        models = models or [SideTarget()]
        options = [await self.target_options(target) for target in models]
        labels = model_labels(models)
        tree = getattr(self.runtime, "tree", None)
        fanout = uuid4().hex if len(models) > 1 else ""
        started: list[Aside] = []
        for target, chosen in zip(models, options):
            started.append(
                self.asides.start(
                    question,
                    self._aside_work(question, chosen),
                    model=target.model,
                    label=labels[target],
                    effort=target.effort,
                    conversation=getattr(self.runtime, "conversation_id", ""),
                    base=tree.active if tree is not None else None,
                    fanout=fanout,
                )
            )
        return started

    def _aside_work(
        self,
        question: str,
        options: dict,
        target: SideTarget | None = None,
        follows: Aside | None = None,
    ):
        """The background run for one side question, streaming into its record.

        `target` is resolved in the run, so a follow-up naming a model it
        cannot use fails in its thread, where it was asked. So is what a
        follow-up to `follows` continues from, read back from its node when
        the thread came from the journal.
        """

        async def work(aside):
            from pcode.aside import retire_reply

            def report(answer: str, activity: str) -> None:
                self.asides.update(aside, answer=answer, activity=activity)

            await self.restore_workspace(show_status=False)
            chosen = options
            temporary_after = None
            try:
                if follows is not None:
                    after_reply = await self.side_reply(follows, resolve_model=target is None)
                    if after_reply is not follows.reply:
                        temporary_after = after_reply
                    chosen = {**chosen, "after": after_reply}
                if target is not None:
                    chosen = {**chosen, **await self.target_options(target)}
                result = await self.runtime.aside(question, report=report, **chosen)
            except BaseException:
                retire_reply(temporary_after)
                if follows is not None and follows.reply is not None:
                    # Read back for this run; journaled, so let it go again.
                    follows.reply = follows.reply.released()
                raise
            retire_reply(temporary_after, keep=result)
            return result

        return work

    def follow_up_aside(self, thread: str, question: str) -> None:
        """Ask `question` as a follow-up in a side question's thread.

        It continues from the thread's newest answer, on the model and effort
        that answered it unless the question holds a `$MODEL[+EFFORT]`
        or `+EFFORT` of its own, as `/btw` does; see `AgentRuntime.aside`.
        Raises `ValueError` when there is nothing to continue yet, or the
        target is unusable, which the viewer shows as is.
        """
        models, question = parse_models(question)
        if len(models) > 1:
            raise ValueError("A follow-up asks one model; start a new /btw to ask several.")
        follows = self.asides.follows(thread)
        target = self.follow_up_target(follows, models[0]) if models else None
        options = {}
        if target is not None:
            options["fresh"] = True
        self.asides.start(
            question,
            self._aside_work(question, options, target, follows),
            model=target.model if target else follows.model,
            label=model_labels([target])[target] if target else follows.label,
            effort=target.effort if target else follows.effort,
            thread=thread,
            parent=follows.id,
        )

    def follow_up_target(self, follows: Aside, target: SideTarget) -> SideTarget | None:
        """Where a follow-up naming `target` runs, read against its thread; `None` stays put.

        A bare `+EFFORT` keeps the thread's model, and naming the
        conversation's model means it, not whatever the thread is on. Naming
        exactly where the thread already runs changes nothing, so the follow-up
        keeps the thread's cache rather than starting a new session.
        """
        model = target.model or follows.model
        target = SideTarget("" if model == self.model else model, target.effort)
        stale_home = (
            follows.model == ""
            and follows.reply is not None
            and follows.reply.model is None
            and (
                self._pending_failover_model is not None
                or (
                    follows.reply.agent is not None
                    and follows.reply.agent is not getattr(self.runtime, "agent", None)
                )
            )
        )
        if not stale_home and (target.model, target.effort) == (follows.model, follows.effort):
            return None
        self.check_effort(target)
        return target

    def check_bridge(self, thread: str, action: str = "merge") -> Aside:
        """The answer a thread would be brought into the conversation from.

        Raises `ValueError` saying why it cannot be yet: like forking in
        /tree, a merge moves the conversation and so waits for the running
        turn, and a thread from another conversation has nowhere here to go.
        A summary goes as a message, so it never waits.
        """
        if action == "merge" and (self.activity.busy or self.activity.queued):
            raise ValueError("Merging into the conversation waits for the running turn")
        follows = self.asides.follows(thread)
        root = self.asides.thread(thread)[0]
        tree = getattr(self.runtime, "tree", None)
        if (
            tree is None
            or root.conversation != getattr(self.runtime, "conversation_id", None)
            or (root.base is not None and root.base not in tree.nodes)
        ):
            raise ValueError("This thread was asked in another conversation")
        return follows

    async def keep_thread(self, thread: str, action: str, instructions: str = "") -> None:
        """Bring a side thread into the conversation from the /btw thread view.

        `action` is "merge" or "summary", as the viewer's `Bridge` says; a
        `ValueError` says why it cannot be yet.
        """
        if action == "merge":
            self.check_bridge(thread, action)
            # Outside the command queue, so hold prompts back the way a
            # history task does: none may start on the tree while it moves.
            self.compact_idle.clear()
            try:
                await self.merge_thread(thread)
            finally:
                self.compact_idle.set()
        elif action == "summary":
            self.start_summary(Bridge(thread, "summary", instructions))
        else:
            raise ValueError(f"Unknown way to keep a side thread: {action}")

    async def merge_thread(self, thread: str) -> None:
        """Continue the conversation from a side thread, which is already a branch of it."""
        from pcode.diagnostics import strip_controls

        follows = self.check_bridge(thread)
        await self.side_records_settled()
        if not follows.recorded:
            raise ValueError("This thread is not in the conversation tree, so it cannot be merged")
        root = self.asides.thread(thread)[0]
        moved = await self.runtime.merge_aside(follows.id, root.base)
        if not moved:
            self.view.note(
                "This side thread is a branch in /tree where it was asked, and the "
                "conversation has moved on since, so it stays where it is. /tree switches to it."
            )
            return
        follows.bridged = "merged"
        self.view.aside_changed(follows)
        tree = self.runtime.tree
        steps = [
            tree.nodes[identity]
            for identity in tree.path(follows.id)
            if tree.nodes[identity].side.get("thread") == thread
        ]
        for node in steps:
            self.view.user(strip_controls(node.prompt))
            self.view.show_events((Message(strip_controls(node.response)),))
        count = f"{len(steps)} side question{'s' if len(steps) > 1 else ''}"
        self.view.note(
            f"Merged {count} into the conversation, which continues from the last answer."
        )
        self.view.session_changed()

    async def summarize_thread(self, follows: Aside, instructions: str) -> None:
        """Summarize `follows`'s thread and send the summary to the model.

        Sent as steering: it joins a running turn at its next request, or
        starts one when the session is idle, so the model acts on it without
        the user having to say so.
        """
        from pcode.aside import retire_reply

        with self.activity.waiting("Summarizing side thread"):
            reply = None
            try:
                reply = await self.side_reply(follows)
                summary = await self.runtime.summarize_aside(reply, instructions)
            finally:
                if reply is not None and reply is not follows.reply:
                    retire_reply(reply)
                if follows.reply is not None:
                    # Read back for the summary; journaled, so let it go again.
                    follows.reply = follows.reply.released()
        await self.send_side_summary(follows, summary)

    async def send_side_summary(self, follows: Aside, summary: str) -> None:
        """Send `summary` of `follows`'s thread to the model and mark the thread summarized."""
        # Its node may still be on its way to the journal, where the mark goes.
        await self.side_records_settled()
        try:
            # /new or /resume while it was written leaves it nowhere to go.
            self.check_bridge(follows.thread, "summary")
        except ValueError as error:
            self.view.warning(f"Side thread summary not sent: {error}.")
            return
        # The model reads it as a plain message; the transcript marks it with
        # `source="side"` so it renders with the side-thread header and tint.
        self.submit(summary_message(summary), "steering", source="side")
        follows.bridged = "summarized"
        if follows.recorded:
            self.runtime.mark_side(follows.id, "summarized")
        self.view.aside_changed(follows)

    def aside_completions(self, argument: str):
        """Complete the `$MODEL` word being typed in a prompt or `/btw` from the /model catalog.

        After a `+`, bare or ending a `$MODEL` word, the /effort levels complete.
        """
        from prompt_toolkit.completion import Completion

        effort = effort_fragment(argument)
        if effort is not None:
            for level in EFFORTS:
                if level.startswith(effort.casefold()):
                    yield Completion(
                        level, start_position=-len(effort), display=EFFORT_MARK + level
                    )
            return
        fragment = model_fragment(argument)
        if fragment is None:
            return
        from pcode.teams import single_models

        needle = fragment.casefold()
        for model in single_models(self.model_suggestions()):
            if needle in model.casefold():
                yield Completion(
                    MODEL_MARK + model,
                    start_position=-(len(fragment) + len(MODEL_MARK)),
                    display=model,
                )

    def model_suggestions(self) -> list[str]:
        """The /model picker's catalog plus configured teams and chains, kept briefly.

        Teams lead; a choice that needs one model (`$MODEL`, /advisor, chain
        members) leaves them out with `teams.single_models`.
        """
        from time import monotonic

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import active_providers, model_catalog
        from pcode.teams import TEAM_PREFIX, list_teams

        cached = self._model_suggestions
        if cached is None or cached[0] != self.model or monotonic() - cached[1] > 30:
            teams = [f"{TEAM_PREFIX}{name}" for name in list_teams()]
            chains = [f"{CHAIN_PREFIX}{name}" for name in list_chains()]
            models = [*teams, *chains, *model_catalog(active_providers(self.model), self.model)]
            cached = self._model_suggestions = (self.model, monotonic(), models)
        return cached[2]

    def record_aside_failure(self, aside, error: BaseException) -> None:
        """Keep a failed side question's frames beside the session's turn failures.

        The viewer shows only the error summary, and nothing about a side
        question is journaled, so without this its traceback is simply lost.
        """
        from pcode.diagnostics import provider_context

        saved = getattr(self.runtime, "session", None)
        if saved is None:
            return
        agent = getattr(self.runtime, "agent", None)
        ctx_model = (
            aside.model
            or (self.model if self._pending_failover_model is not None and self.model else None)
            or (agent.model if agent is not None else None)
        )
        saved.record_error(
            error,
            run_id=f"aside {aside.id}",
            provider_context=provider_context(ctx_model) if ctx_model is not None else None,
            detail=f"Side question ({aside.status}"
            + (f" on {aside.model}" if aside.model else "")
            + (f" at {aside.effort} effort" if aside.effort else "")
            + f"): {aside.question}",
        )

    async def navigate_tree(self, identity: str | None, edit: bool = False) -> str:
        if self.activity.busy or self.activity.queued:
            raise ValueError("/tree is unavailable while working or messages are queued.")
        draft = await self.runtime.navigate(identity, edit=edit)
        self._persist_session_context()
        self.activity.turn_outcome = ""
        self.activity.failed_auth_provider = ""
        self._cancel_auth_watch()
        self.view.show_branch()
        self.view.note(
            "Context switched; previous branches are kept. File changes and tool effects "
            "are not undone."
        )
        return draft

    def command_failed(self, name: str, error: Exception) -> None:
        """Report a slash command that raised, with frames saved for diagnosis."""
        from pcode.diagnostics import home_relative, stale_install

        self.view.error(error_message(error, unexpected=f"{name} failed"))
        if hint := stale_install():
            self.view.warning(hint)
        saved = getattr(self.runtime, "session", None)
        if saved is not None and (path := saved.record_error(error, run_id=name)):
            self.view.note(f"Diagnostics: {home_relative(path)}")
        self.view.session_changed()
