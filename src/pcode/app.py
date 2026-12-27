"""Compose the terminal with either the offline preview or a real Coder agent."""

import argparse
import asyncio
import os
import re
import shlex
import signal
import subprocess
import sys
from collections.abc import Awaitable, Callable
from contextlib import (
    ExitStack,
    aclosing,
    suppress,
)
from functools import partial
from pathlib import Path

from prompt_toolkit.application import get_app
from prompt_toolkit.styles import DynamicStyle
from rich.cells import cell_len
from rich.console import Console
from rich.rule import Rule
from rich.text import Text

from pcode import glyphs, terminal_color
from pcode.app_restart import AppRestart
from pcode.app_spawn import SPAWN_MODES
from pcode.cli import ask, restore_stdin
from pcode.commands import Command, CommandRegistry, DeferredDescriptions
from pcode.completion import SHELLS as COMPLETION_SHELLS
from pcode.completion import complete_with
from pcode.config import (
    IMMEDIATE_SETTINGS,
    config_argument_descriptions,
    config_arguments,
    configure,
)
from pcode.config import USAGE as CONFIG_USAGE
from pcode.controller import (
    SessionController,
    background_prompt,
    bare_agents,
    delivered_job,
)
from pcode.conversation_pickers import ConversationPickers
from pcode.drafts import Drafts, default_dir
from pcode.error_report import error_message, workspace_gone
from pcode.host_watch import HostWatch
from pcode.library_log import install as install_library_log
from pcode.message_queue import HANDOFF_TAG
from pcode.popups import Popups, PopupSuperseded
from pcode.preferences import (
    ANTHROPIC_THINKS_BY_DEFAULT,
    COMMAND_MODES,
    GOOGLE_PROVIDERS,
    OPENAI_PROVIDERS,
    SETTINGS,
    SYNTAX_THEMES,
    THINKING_KEYS,
    THINKING_MODES,
    canonical,
    hints_preference,
    load_preferences,
    parse_height,
    preference_count,
    save_preferences,
    thinking_mode_preference,
    thinking_settings,
    tool_rows_preference,
)
from pcode.prefix_keys import PrefixKeys, shortcut_label
from pcode.runtime import (
    Message,
    PlanUpdated,
    PreviewRuntime,
    RunWarning,
    ToolSummary,
)
from pcode.session_connection import (
    Previous,
    SessionConnection,
    State,
    TerminalActions,
)
from pcode.session_hosts import SessionHosts, stopped_session
from pcode.session_pickers import SessionActions, SessionPickers
from pcode.side_threads import SideThreads
from pcode.stream_display import PrintedReply, present_events, present_stream_event
from pcode.terminal_chrome import TerminalChrome
from pcode.theme import (
    THEMES,
    ambiguous_wide,
    replay_pending_input,
    take_initial_cursor_row,
    terminal_background,
)
from pcode.tool_display import plain, recorded_exit_code
from pcode.typed_input import TypedInput
from pcode.ui import (
    WATCHED_PREFIX,
    Activity,
    TerminalOutput,
    Transcript,
    create_prompt,
)
from pcode.worktree import (
    SESSION_WORKTREE_PREFIX,
    WORKTREES_DIR,
    leave_worktree,
    session_scope,
)


def location_label(workspace: Path, branch: str) -> str:
    """Compact `path@branch` for the footer.

    A session worktree repeats itself three times (`…/.worktrees/pcode-abc123`
    plus branch `pcode-abc123`), so collapse it to the repository it belongs to
    and let the branch name the checkout: `~/p/pcode@abc123`.
    """
    path, label = workspace, branch
    if branch and path.name == branch and path.parent.name == WORKTREES_DIR:
        path = path.parent.parent
        label = branch.removeprefix(SESSION_WORKTREE_PREFIX) or branch
    try:
        relative = path.relative_to(Path.home())
        directory = "~" if relative == Path(".") else f"~/{relative}"
    except ValueError:
        directory = str(path)
    if not label or label == path.name:
        return directory
    return f"{directory}@{label}"


BRANCH_POLL_SECONDS = 30
"""Safety net for a checkout made outside this session; turns refresh it directly."""


def restore_signal_handler(loop, signum: int, previous) -> None:
    """Undo `loop.add_signal_handler(signum, ...)`, putting `previous` back.

    `remove_signal_handler` resets the default action on the way, which for
    SIGUSR2 kills the process should one land just then, and blocking it here
    covers this thread alone. So `previous` goes straight over the loop's
    handler and only the loop's record of it is dropped: asyncio's Unix loop
    keeps that in `_signal_handlers`. Any other loop takes the public route,
    with the signal held off on this thread at least.
    """
    blocked = signal.pthread_sigmask(signal.SIG_BLOCK, {signum})
    try:
        handlers = getattr(loop, "_signal_handlers", None)
        if not isinstance(handlers, dict) or signum not in handlers:
            loop.remove_signal_handler(signum)
            signal.signal(signum, previous)
            return
        signal.signal(signum, previous)
        del handlers[signum]
        if not handlers:  # As `remove_signal_handler`: the loop's wakeup fd goes too.
            with suppress(ValueError, OSError):
                signal.set_wakeup_fd(-1)
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, blocked)


def _controller_attribute(name: str) -> property:
    """A session attribute on the terminal's controller; the controller says which can be set."""
    return property(
        lambda self: getattr(self.controller, name),
        lambda self, value: setattr(self.controller, name, value),
    )


def start_below(app, row: int) -> None:
    """Have the editor's first frame begin at `row`, under what is on screen already."""
    if not app.output.responds_to_cpr:
        return
    total_rows = app.output.get_size().rows
    if total_rows > 0:
        app.renderer._min_available_height = max(0, total_rows - min(total_rows, row) + 1)


def activity_from_preferences() -> Activity:
    """The live panel, as the saved settings have it."""
    return Activity(
        show_activity=load_preferences().get("show_activity", "on") == "on",
        show_tasks=load_preferences().get("show_tasks", "on") == "on",
        autohide_tasks=load_preferences().get("autohide_tasks", SETTINGS["autohide_tasks"].default)
        == "on",
        attach_tasks=load_preferences().get("attach_tasks", SETTINGS["attach_tasks"].default)
        == "on",
        attach_activity=load_preferences().get(
            "attach_activity", SETTINGS["attach_activity"].default
        )
        == "on",
        task_style=load_preferences().get("task_style", SETTINGS["task_style"].default),
        frame_style=load_preferences().get("frame_style", SETTINGS["frame_style"].default),
        tool_glyphs=load_preferences().get("tool_glyphs", SETTINGS["tool_glyphs"].default),
        tool_max_rows=tool_rows_preference(),
        tool_linger_seconds=preference_count("tool_linger_seconds"),
        tasks_max_height=parse_height(load_preferences().get("tasks_max_height")),
        tasks_min_rows=preference_count("tasks_min_rows"),
        tasks_min_columns=preference_count("tasks_min_columns"),
        show_hints=hints_preference(),
        thinking_mode=thinking_mode_preference(),
    )


class PreviewApp:
    def __init__(
        self,
        theme: str | None = None,
        console: Console | None = None,
        *,
        model: str | None = None,
        workspace: Path | None = None,
        runtime=None,
        saved_session=None,
        save: bool = False,
        session_dir: Path | None = None,
        resume: bool = False,
        initial_prompt: str | None = None,
        session_id: str | None = None,
        task_id: str | None = None,
        session_effort: str | None = None,
        host=None,
    ) -> None:
        terminal_color.configure(load_preferences().get("color_depth"))
        self.activity = activity_from_preferences()
        self.preview = PreviewRuntime()
        # Where turns stream, and the editor; set once the prompt exists.
        self.output: TerminalOutput | None = None
        self.prompt_session = None
        glyph_setting = load_preferences().get("glyphs", SETTINGS["glyphs"].default)
        self.transcript = Transcript(
            console or Console(color_system=terminal_color.rich_color_system()),
            theme or load_preferences().get("theme", SETTINGS["theme"].default),
            activity=self.activity,
            probe_width=console is None and glyph_setting == "auto",
            probe_cursor=console is None and not os.environ.get("PROMPT_TOOLKIT_NO_CPR"),
            probe_capabilities=console is None,
        )
        self.popups = Popups(
            self.transcript,
            output=lambda: self.output,
            prompt=lambda: self.prompt_session,
            appearance=lambda: self.chrome.appearance,
            follow_appearance=self.follow_appearance,
        )
        # Which process runs the session, and the controller this terminal shows.
        self.connection = SessionConnection(
            self.transcript,
            self.activity,
            self.popups,
            prompt=lambda: self.prompt_session,
            terminal=TerminalActions(
                view=self,
                show=self.show_session,
                redraw=self.redraw,
                run_next=self.run_next,
                sandbox_enabled=self._sandbox_enabled,
                watch_hosts=lambda: self.host_watch.start(),
                offer_draft=self.offer_fork_draft,
            ),
            runtime=runtime or self.preview,
        )
        self.host_watch = HostWatch(self.connection)
        self.chrome = TerminalChrome(self.transcript, self.activity, self.connection)
        self.controller.task_id = task_id
        self.controller.effort.start_at(session_effort)
        self.controller.session_model.start_on(
            model, saved_session.info if saved_session is not None else None
        )
        self.initial_prompt = initial_prompt
        # Consumed by the first saved session so it shares its ID with the
        # worktree created for it; later `/new` sessions get their own.
        self._session_id = session_id
        self.worktree_owner = session_id
        self.resuming = resume
        self.save_sessions = save or saved_session is not None
        self.workspace = (workspace or Path.cwd()).resolve()
        self.branch = ""
        self.session_dir = saved_session.directory.parent if saved_session else session_dir
        self._saved_session = saved_session
        self.controller.set_comparison(
            saved_session.info.comparison if saved_session is not None else None
        )
        # A `pcode.remote.HostLaunch`: the conversation runs in a session host
        # and this terminal attaches to it once its event loop is up.
        self._host_launch = host
        self._needs_runtime = bool(model and runtime is None and host is None)
        self._startup_pending = self._needs_runtime or resume or host is not None
        # What the running command's handler asked `run_command` to await (`run_next`).
        self.next_step: partial | None = None
        # How this terminal came to show its host ("Switched to session …").
        self._attach_note: str | None = None
        agent = getattr(self.runtime, "agent", None)
        if agent is not None and model:
            self.controller.effort.tune(agent, model)
        if console is None:
            # The editor's own terminal, which the startup probe has measured.
            ascii_wanted = glyphs.wanted(glyph_setting, wide=ambiguous_wide())
            glyphs.apply(ascii_wanted)
            glyphs.apply_nerd(
                glyphs.wanted_nerd(glyph_setting, ascii_on=ascii_wanted or glyphs.active())
            )
        self.running = True
        self.registry = CommandRegistry()
        self.side_threads = SideThreads(
            self.transcript,
            self.activity,
            self.popups,
            self.connection,
            self.registry,
            prompt=lambda: self.prompt_session,
            redraw=self.redraw,
        )
        self.typed = TypedInput(
            self.transcript,
            self.popups,
            self.connection,
            self.side_threads,
            prompt=lambda: self.prompt_session,
            cancel=self.cancel,
        )
        self.session_hosts = SessionHosts(
            self.transcript,
            self.activity,
            self.popups,
            self.connection,
            prompt=lambda: self.prompt_session,
        )
        self.app_restart = AppRestart(
            self.connection, self.session_hosts, prompt=lambda: self.prompt_session
        )
        self.conversation_pickers = ConversationPickers(
            self.transcript,
            self.activity,
            self.popups,
            prompt=lambda: self.prompt_session,
            controller=lambda: self.controller,
        )
        self.session_pickers = SessionPickers(
            self.transcript,
            self.activity,
            self.popups,
            prompt=lambda: self.prompt_session,
            controller=lambda: self.controller,
            actions=SessionActions(
                active_session_id=self.connection.active_session_id,
                check_leaving=self.connection.check_leaving,
                open_saved_session=self.session_hosts.open_saved_session,
                start_host_session=self.session_hosts.start_host_session,
                submit=lambda text: self.connection.submit(text, self.typed.send_mode),
                apply_config=self.apply_config,
            ),
        )
        self._mcp_prompts: dict[str, asyncio.Task] = {}
        self._secret_prompts: dict[str, asyncio.Task] = {}
        self._mirrored: set[str] = set()
        for command in (
            *self._app_commands(),
            *self._inspect_commands(),
            *self._commands_of_session(
                "/btw",
                "/agents",
                "/model",
                "/chain",
                "/effort",
                "/persistent",
                "/advisor",
                "/mcp",
                "/env",
                "/login",
                "/logout",
                "/accounts",
                "/extensions",
                "/subagents",
                "/reload",
                "/new",
                "/delete",
            ),
            *self._session_commands(),
            *self._commands_of_session(
                "/compact",
                "/autocompact",
                "/jobs",
                "/continue",
                "/worktree",
            ),
            *self._display_commands(),
        ):
            self.registry.register(command)
        # Skills (and, once the runtime exists, extension commands) come after.
        self.controller.register_skills()
        self.commands_changed()

    @property
    def controller(self) -> SessionController:
        """The session shown: `/attach` and a move into a host swap it."""
        return self.connection.controller

    # The session's state, through the controller that owns it. The model, its team and
    # its fallback are read-only: `controller.session_model` changes them.
    runtime = _controller_attribute("runtime")
    model = _controller_attribute("model")
    rate_limit_fallback_from = _controller_attribute("rate_limit_fallback_from")
    team = _controller_attribute("team")
    auto = _controller_attribute("auto")
    workspace = _controller_attribute("workspace")
    session_dir = _controller_attribute("session_dir")
    save_sessions = _controller_attribute("save_sessions")
    resuming = _controller_attribute("resuming")
    extensions = _controller_attribute("extensions")
    asides = property(lambda self: self.controller.side_questions.asides)
    running = _controller_attribute("running")
    _startup_pending = _controller_attribute("startup_pending")
    _startup_error = _controller_attribute("startup_error")
    skill_command_names = _controller_attribute("skill_command_names")
    _session_id = _controller_attribute("_session_id")
    worktree_owner = _controller_attribute("worktree_owner")
    _saved_session = _controller_attribute("_saved_session")
    _needs_runtime = _controller_attribute("_needs_runtime")

    def current_effort(self) -> str:
        return self.controller.current_effort()

    def adjust_effort(self, direction: int) -> None:
        self.controller.adjust_effort(direction)

    # SessionView: what the controller shows. See pcode.controller.SessionView.

    def user(self, text: str, *, source: str = "") -> None:
        self.transcript.user(text, source=source)

    def note(self, text: str) -> None:
        self.transcript.note(text)

    def retained_note(self, text: str) -> None:
        self.transcript.retained_note(text)

    def flash(self, text: str) -> None:
        self.transcript.flash(text)

    def warning(self, text: str) -> None:
        self.transcript.warning(text)

    def error(self, text: str, *, title: str = "Error") -> None:
        self.transcript.error(text, title=title)

    def cancelled(self) -> None:
        self.transcript.cancelled()

    def tool_result(self, event) -> None:
        self.transcript.tool_result(event)

    def shell_result(
        self, command: str, output: str, *, failed: bool, elapsed_seconds: float
    ) -> None:
        self.transcript.shell_result(
            command, output, failed=failed, elapsed_seconds=elapsed_seconds
        )

    def session_changed(self) -> None:
        pass  # In this process the footer reads the controller directly.

    def plan_changed(self, items: list[dict]) -> None:
        pass  # The task list follows the turn's `PlanUpdated` events instead.

    def commands_changed(self) -> None:
        """Mirror the session's commands (skills and extensions come and go) in the editor's."""
        owned = self.controller.registry
        for name in self._mirrored - {command.name for command in owned.commands}:
            self.registry.unregister(name)
        for command in owned.commands:
            if self.registry.find(command.name) is not command:
                self.registry.replace(command)
        self.registry.target_completer = owned.target_completer
        self._mirrored = {command.name for command in owned.commands}

    def _commands_of_session(self, *names: str) -> list[Command]:
        """The session's own commands, which `/help` lists among the terminal's."""
        return [self.controller.registry.find(name) for name in names]

    def conversation_reset(self, title: str) -> None:
        """A new conversation: clear the screen and the live panel, and say so."""
        self.activity.reset()
        self.conversation_pickers.forget_changes()
        self.transcript.clear()
        self.transcript.print(Rule(title, style="pcode.muted"))
        self.reconcile_terminal()

    def replay_conversation(self) -> None:
        # A host that loaded its conversation after this terminal attached
        # draws it now, under the note that said how it got here.
        self.replay(note=self._attach_note if self.hosted else None)

    def preview_reply(self, text: str) -> None:
        """No model: answer from the canned preview runtime."""
        self.handle(text)

    def show_events(self, events) -> None:
        self.transcript.events(tuple(events))

    def show_branch(self) -> None:
        """Redraw the conversation after /tree moved it to another branch."""
        self.activity.reset()
        if self.runtime.session:
            self.replay()
            return
        from pcode.diagnostics import strip_controls

        tree = self.runtime.tree
        with self.transcript.restore():
            for node_id in tree.path(tree.active):
                node = tree.nodes[node_id]
                self.transcript.user(strip_controls(node.prompt))
                if node.response:
                    self.transcript.events((Message(strip_controls(node.response)),))
        self.activity.plan = tree.nodes[tree.active].plan if tree.active else []

    def aside_changed(self, aside) -> None:
        self.side_threads.changed(aside)

    def aside_answered(self, aside) -> None:
        self.side_threads.answered(aside)

    async def read_asides(self, thread: str | None = None):
        return await self.side_threads.read(thread)

    def redraw(self) -> None:
        if self.output is not None:
            self.output.app.invalidate()

    def turn_started(
        self,
        text: str,
        *,
        echo: bool,
        continuation: bool = False,
        continue_kind: str = "",
        source: str = "",
    ) -> None:
        self.activity.tools.clear()
        self.activity.forget_calls()
        self.activity.cache_note = ""
        if echo:
            self.output.begin_turn(text, source=source)
        self.chrome.progress.turn_started()

    def turn_event(self, event) -> None:
        self.chrome.progress.turn_event()
        present_stream_event(
            event,
            output=self.output,
            transcript=self.transcript,
            activity=self.activity,
            present=self.present_events,
        )

    def turn_retry(self, text: str) -> None:
        # Separate abandoned partial text/thinking from the next attempt.
        self.output.finish_thinking(complete=True)
        self.output.finish()
        self.chrome.progress.turn_retry()
        self.activity.plan_preview = None
        self.activity.edit_previews.clear()
        self.transcript.note(text)
        self.output.app.invalidate()

    def reconcile_terminal(self) -> None:
        """Bring the title and pane session in line now, not at the next slow tick.

        Cheap: an item whose state has not changed writes nothing.
        """
        self.chrome.reconciler.tick()

    def turn_ended(self) -> None:
        self.chrome.progress.turn_ended()
        # A first turn names the session; /rename and /resume are turns too.
        self.reconcile_terminal()
        self.activity.edit_previews.clear()
        # A watched job is not the turn's; its preview stays pinned.
        for key in [k for k in self.activity.command_outputs if not k.startswith(WATCHED_PREFIX)]:
            del self.activity.command_outputs[key]
        self.activity.plan_preview = None
        self.transcript.settle_tools()
        self.output.end_turn()
        # Drop whatever the turn left running.
        self.activity.tools.clear()
        self.activity.workers.end_turn()

    def finish_text(self) -> None:
        if self.output is not None:
            self.output.finish()

    def show_output(self, event) -> None:
        self.activity.command_outputs.pop(event.call_id, None)
        self.activity.command_outputs[event.call_id] = event

    def drop_output(self, call_id: str) -> None:
        self.activity.command_outputs.pop(call_id, None)
        self.redraw()

    def restart_to_retry(self) -> bool:
        return False  # Running here, only the user can restart it.

    async def after_turn(self) -> None:
        await self.output.flush()
        if not self.running:
            self.output.app.exit()
            return
        self.connection.queue_idle_move()
        # A turn (or a shell command) is the usual reason the branch moved, so
        # read it here rather than polling fast enough to catch one.
        if await asyncio.to_thread(self.refresh_branch):
            self.output.app.invalidate()

    async def _initialize_runtime(self) -> None:
        await self.controller.initialize_runtime()

    def command_started(self, tag) -> None:
        self.popups.command_started(tag)

    def command_finished(self) -> None:
        self.popups.command_finished()

    async def choose_model(self, values, providers, current):
        auto = self.controller.auto_choice() if "auto" in values else None
        return await self.session_pickers.choose_model(values, providers, current, auto)

    async def browse_jobs(self) -> None:
        await self.conversation_pickers.browse_jobs()

    async def read_secret(self, title: str, prompt: str, detail: str = "") -> str | None:
        """Masked single-line secret popup; returns the value, or None when dismissed."""
        from pcode.secret_ui import SecretPrompt

        output, session = self.output, self.prompt_session
        if output is None or session is None:
            return None
        try:
            async with self.popups.open(overlay=False) as surface:
                dialog = SecretPrompt(
                    title,
                    prompt,
                    detail=detail,
                    input=surface.input,
                    output=surface.output,
                    style=session.app.style,
                )
                return await dialog.run()
        except PopupSuperseded:
            return None

    async def share_secret(self, request: dict) -> dict | None:
        from pcode.secret_ui import SecretPrompt

        output, session = self.output, self.prompt_session
        if output is None or session is None:
            return {"status": "unavailable"}
        detail = [request.get("reason", ""), f"For {request['uses']}. The model never sees it."]
        if saved := bool(request.get("has_saved")):
            detail.append("Leave it empty to use the value saved in this profile.")
        token = request.get("token", "")
        if token:
            self._secret_prompts[token] = asyncio.current_task()
        try:
            async with self.popups.open(overlay=False) as surface:
                dialog = SecretPrompt(
                    f"Share {request['name']} with the agent",
                    "Value: ",
                    detail="\n".join(filter(None, detail)),
                    allow_empty=saved,
                    can_save=bool(request.get("can_save")),
                    input=surface.input,
                    output=surface.output,
                    style=session.app.style,
                )
                value = await dialog.run()
        except PopupSuperseded:
            value = None
        finally:
            self._secret_prompts.pop(token, None)
        if value is None:
            return {"status": "declined"}
        if not value.strip():
            return {"status": "saved"}
        return {"status": "shared", "value": value, "save": dialog.save}

    def dismiss_secret(self, token: str) -> None:
        if task := self._secret_prompts.get(token):
            task.cancel()

    async def mcp_confirm(self, server: str, message: str, token: str = "") -> str:
        from pcode.mcp_ui import confirm

        output, session = self.output, self.prompt_session
        if output is None or session is None:
            return "cancel"
        title = f"MCP request: {server}"
        if token:
            self._mcp_prompts[token] = asyncio.current_task()
        try:
            async with self.popups.open(title=title) as surface:
                return await confirm(title, message, surface, session.app.style)
        except PopupSuperseded:
            return "cancel"
        finally:
            if token:
                self._mcp_prompts.pop(token, None)

    def mcp_dismiss(self, token: str) -> None:
        if task := self._mcp_prompts.get(token):
            task.cancel()

    async def confirm(
        self,
        title: str,
        message: str,
        detail: str = "",
        allow_label: str = "Allow",
        deny_label: str = "Deny",
        code: str = "",
    ) -> bool:
        """Two-choice confirmation sheet; returns False when dismissed or non-interactive."""
        output, session = self.output, self.prompt_session
        if output is None or session is None:
            return False
        from pcode.pick_ui import PickItem

        # Reason first, then the exact command, then secondary detail.
        header = "\n".join(part for part in (message, code, detail) if part)
        # Put Deny first so an accidental Enter never approves an unsandboxed command.
        items = [
            PickItem(id="deny", label=deny_label),
            PickItem(id="allow", label=allow_label),
        ]
        try:
            async with self.popups.open(layout="sheet", title=title, pick=True) as surface:
                picked = await surface.pick(
                    items,
                    title=title,
                    header=header,
                    style=session.app.style,
                )
        except PopupSuperseded:
            return False
        return picked is not None and picked.id == "allow"

    async def browser_action(self, action: str, params: dict | None = None) -> dict:
        return {"ok": False, "error": "The browser requires Pcode.app."}

    async def gui_action(self, action: str, params: dict | None = None) -> dict:
        from pcode.gui_sandbox import gui_unavailable

        return gui_unavailable()

    async def workspace_action(self, action: str, params: dict | None = None) -> dict:
        return {"ok": False, "detached": True, "error": "Workspace control requires Pcode.app."}

    def _app_commands(self) -> tuple[Command, ...]:
        return (
            Command(
                "/help",
                "List commands and keyboard shortcuts",
                self.help,
                aliases=("/commands",),
                group="App",
            ),
            Command(
                "/config",
                "Browse saved settings, or use list / diff / get KEY / set KEY VALUE / unset KEY",
                self.config,
                free_arguments=True,
                argument_provider=config_arguments,
                argument_descriptions=DeferredDescriptions(config_argument_descriptions),
                group="App",
            ),
            Command(
                "/bind",
                "List, set, or reset prompt keybindings; bind KEY /command [args]",
                self.bind,
                free_arguments=True,
                argument_completer=self.complete_bind,
                group="App",
            ),
            Command(
                "/unbind",
                "Disable a prompt binding; /bind reset KEY restores its default",
                self.unbind,
                free_arguments=True,
                group="App",
            ),
            Command("/quit", "Exit pcode", self.quit, aliases=("/exit",), group="App"),
        )

    def prompt_bindings(self):
        bindings = getattr(self.prompt_session, "command_bindings", None)
        if bindings is None:
            raise ValueError("Keybindings require an interactive prompt.")
        return bindings

    def bind(self, argument: str) -> None:
        try:
            result = self.prompt_bindings().manage(argument)
        except OSError as error:
            raise ValueError(f"Could not access keybindings: {error}") from None
        self.transcript.note(result)
        self.prompt_session.app.invalidate()

    def unbind(self, argument: str) -> None:
        try:
            result = self.prompt_bindings().manage(argument, unbind=True)
        except OSError as error:
            raise ValueError(f"Could not access keybindings: {error}") from None
        self.transcript.note(result)
        self.prompt_session.app.invalidate()

    def complete_bind(self, argument: str):
        bindings = getattr(self.prompt_session, "command_bindings", None)
        return bindings.complete(argument) if bindings is not None else ()

    def config(self, argument: str) -> None:
        if not argument.strip():
            self.run_next(self.session_pickers.browse_config)
            return
        self.transcript.note(self.apply_config(shlex.split(argument)))

    def apply_config(self, args: list[str]) -> str:
        """One write and immediate-layout path for commands and the browser."""
        try:
            result = configure(args)
        except OSError as error:
            raise ValueError(f"Could not access global defaults: {error}") from None
        # Layout-only settings apply at once rather than on the next launch.
        preferences = load_preferences()
        self.activity.attach_tasks = (
            preferences.get("attach_tasks", SETTINGS["attach_tasks"].default) == "on"
        )
        self.activity.attach_activity = (
            preferences.get("attach_activity", SETTINGS["attach_activity"].default) == "on"
        )
        self.activity.tasks_max_height = parse_height(preferences.get("tasks_max_height"))
        self.activity.tasks_min_rows = preference_count("tasks_min_rows")
        self.activity.tasks_min_columns = preference_count("tasks_min_columns")
        self.activity.task_style = preferences.get("task_style", SETTINGS["task_style"].default)
        self.activity.frame_style = preferences.get("frame_style", SETTINGS["frame_style"].default)
        self.activity.tool_glyphs = preferences.get("tool_glyphs", SETTINGS["tool_glyphs"].default)
        self.activity.tool_max_rows = tool_rows_preference()
        self.activity.tool_linger_seconds = preference_count("tool_linger_seconds")
        self.activity.show_hints = hints_preference()
        self.transcript.live_edits = (
            preferences.get("live_edits", SETTINGS["live_edits"].default) == "on"
        )
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()
        edits = args[1:] if args[:1] == ["project"] else args
        if len(edits) >= 2 and edits[0] in ("set", "unset") and edits[1] in IMMEDIATE_SETTINGS:
            result = result.replace("Applies on next launch.", "Layout settings apply immediately.")
        return result

    def _display_commands(self) -> tuple[Command, ...]:
        return (
            Command(
                "/show-activity",
                "Activity panel (thinking, tool calls, tasks, commands): on / off; bare toggles",
                self.show_activity,
                ("on", "off"),
                group="Display",
            ),
            Command(
                "/show-tasks",
                "Task list in the activity panel: on / off; bare toggles",
                self.show_tasks,
                ("on", "off"),
                group="Display",
            ),
            Command(
                "/autohide-tasks",
                "Hide the task list when a turn ends: on / off; bare toggles",
                self.autohide_tasks,
                ("on", "off"),
                group="Display",
            ),
            Command(
                "/show-thinking",
                "Where thinking shows: off / activity-panel / scrollback; bare cycles",
                self.show_thinking,
                THINKING_MODES,
                # The handler also takes the values' old names.
                free_arguments=True,
                group="Display",
            ),
            Command(
                "/show-edits",
                "Edit diffs and previews in scrollback: on / off; bare toggles",
                self.show_edits,
                ("on", "off"),
                group="Display",
            ),
            Command(
                "/show-commands",
                "Where shell command output shows: off / activity-panel / scrollback; bare cycles",
                self.show_commands,
                COMMAND_MODES,
                # The handler also takes the values' old names.
                free_arguments=True,
                group="Display",
            ),
            Command(
                "/group-tools",
                "Fold runs of tool calls into one scrollback line: on / off; bare toggles",
                self.group_tools,
                ("on", "off"),
                group="Display",
            ),
            Command(
                "/expand-command",
                "Show the running command whole in the activity panel: on / off; bare toggles",
                self.expand_command,
                ("on", "off"),
                group="Display",
            ),
            Command(
                "/theme",
                "Set the palette: dark / light / auto; bare toggles dark/light",
                self.theme,
                THEMES,
                group="Display",
            ),
            Command(
                "/syntax",
                "Set the code, menu and prompt style for the active palette",
                self.syntax,
                SYNTAX_THEMES,
                group="Display",
            ),
            Command(
                "/theme-preview",
                "Sample output plus every syntax style and how to select one",
                self.theme_preview,
                group="Display",
            ),
            Command(
                "/redraw",
                "Rebuild scrollback at the current width and display settings",
                lambda _: self.transcript.regenerate(),
                group="Display",
            ),
        )

    def set_show_activity(self, shown: bool) -> None:
        self.activity.show_activity = shown
        self.persist_defaults(show_activity="on" if shown else "off")
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()

    @staticmethod
    def toggle_argument(command: str, argument: str, current: bool) -> bool:
        """Resolve `on`/`off`, or flip `current` when the argument is empty."""
        if not argument:
            return not current
        if argument not in ("on", "off"):
            raise ValueError(f"Usage: {command} [on|off]")
        return argument == "on"

    def show_activity(self, argument: str) -> None:
        activity = self.activity
        if argument:
            shown = self.toggle_argument("/show-activity", argument, activity.show_activity)
            # `on` means on screen now, even in a pane below the size thresholds.
            activity.tasks_unhidden = shown and activity.screen_small
            if shown:
                activity.tasks_autohidden = False
        else:
            # Bare acts on what is on screen, like Ctrl+O: in a small pane it
            # overrides the size rule rather than saving the panel as off.
            shown = activity.toggle_panel()
        self.set_show_activity(shown)
        state = "on" if activity.show_activity else "off"
        if activity.show_activity and activity.tasks_too_big:
            state += " (hidden in this pane: see tasks_min_rows and tasks_min_columns)"
        self.transcript.flash(
            f"Activity panel: {state}. Usage: /show-activity [on|off] ({self.shortcut('o')})"
        )

    def show_tasks(self, argument: str) -> None:
        """`/show-tasks [on|off]`: the task list alone, inside the activity panel."""
        activity = self.activity
        # The list's own switch, so a hidden panel or a small pane cannot pin it on.
        listed = activity.show_tasks and not activity.tasks_autohidden
        shown = self.toggle_argument("/show-tasks", argument, listed)
        activity.show_tasks = shown
        activity.tasks_autohidden = False
        self.persist_defaults(show_tasks="on" if shown else "off")
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()
        state = "on" if shown else "off"
        if shown and not activity.panel_shown:
            state += " (the activity panel is hidden: /show-activity)"
        self.transcript.flash(f"Show tasks: {state}. Usage: /show-tasks [on|off]")

    def autohide_tasks(self, argument: str) -> None:
        enabled = self.toggle_argument("/autohide-tasks", argument, self.activity.autohide_tasks)
        self.activity.autohide_tasks = enabled
        if not enabled:
            self.activity.tasks_autohidden = False
        self.persist_defaults(autohide_tasks="on" if enabled else "off")
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()
        state = "on" if enabled else "off"
        self.transcript.flash(
            f"Auto-hide tasks after each turn: {state}. Usage: /autohide-tasks [on|off]"
        )

    def show_edits(self, argument: str) -> None:
        shown = self.toggle_argument("/show-edits", argument, self.transcript.show_edits)
        self.transcript.show_edits = shown
        self.persist_defaults(show_edits="on" if shown else "off")
        self.transcript.regenerate()
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()
        self.transcript.flash(
            f"Show edits: {'on' if shown else 'off'}. Usage: /show-edits [on|off] "
            f"({self.shortcut('z')})"
        )

    def group_tools(self, argument: str) -> None:
        grouped = self.toggle_argument("/group-tools", argument, self.transcript.group_tools)
        self.transcript.group_tools = grouped
        self.persist_defaults(group_tools="on" if grouped else "off")
        self.transcript.regenerate()
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()
        self.transcript.flash(
            f"Group tools: {'on' if grouped else 'off'}. Usage: /group-tools [on|off] "
            f"({self.shortcut(']')})"
        )

    def expand_command(self, argument: str) -> None:
        """`/expand-command [on|off]`: the current command whole in the tool rows."""
        activity = self.activity
        activity.expand_command = self.toggle_argument(
            "/expand-command", argument, activity.expand_command
        )
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()
        state = "on" if activity.expand_command else "off"
        self.transcript.flash(
            f"Expand command: {state}. Usage: /expand-command [on|off]; /tools shows every call"
        )

    def set_thinking_mode(self, mode: str) -> None:
        scrollback = self.activity.show_thinking
        self.activity.thinking_mode = mode
        self.controller.set_thinking(mode)
        self.persist_defaults(show_thinking=mode)
        # Only scrollback's own thinking needs the transcript rebuilt.
        if self.activity.show_thinking != scrollback:
            self.transcript.regenerate()
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()

    def show_thinking(self, argument: str) -> None:
        """`/show-thinking [off|activity-panel|scrollback]`; the bare command cycles."""
        argument = canonical("show_thinking", argument)
        if argument and argument not in THINKING_MODES:
            raise ValueError(f"Usage: /show-thinking [{'|'.join(THINKING_MODES)}]")
        if not argument:
            current = self.activity.thinking_mode
            modes = THINKING_MODES
            index = modes.index(current) if current in modes else -1
            argument = modes[(index + 1) % len(modes)]
        self.set_thinking_mode(argument)
        lines = [
            f"Thinking: {argument}. Usage: /show-thinking [{'|'.join(THINKING_MODES)}]; "
            f"bare cycles ({self.shortcut('t')})"
        ]
        model = self.model or ""
        provider = model.split(":", 1)[0]
        if provider in THINKING_KEYS:
            wanted = thinking_settings(model, None, argument)
            display = wanted.get("anthropic_thinking", {}).get("display")
            if display == "updates":
                lines.append("Asks for progress updates between tool calls from the next request.")
            elif wanted:
                lines.append("Asks for thinking summaries from the next request.")
            else:
                lines.append("Asks for no readable thinking from the next request.")
            if provider == "anthropic":
                # Only scrollback turns thinking on, and only where it was off.
                if wanted and not ANTHROPIC_THINKS_BY_DEFAULT.search(model):
                    lines.append("This model only thinks when asked: more latency and tokens.")
            elif wanted and provider in OPENAI_PROVIDERS:
                lines.append("An unverified OpenAI organisation is refused summaries; use off.")
            elif (
                provider in GOOGLE_PROVIDERS
                and not wanted
                and (effort := self.current_effort()) not in ("default", "n/a")
            ):
                # A Gemini level owns the setting and always returns summaries.
                lines[-1] = (
                    f"Effort {effort} still returns thinking summaries; /effort default stops them."
                )
        self.transcript.flash("\n".join(lines))

    def _sandbox_enabled(self) -> bool:
        if self.hosted:
            info = getattr(self.controller, "state", {}).get("sandbox")
            return bool(info.get("enabled")) if isinstance(info, dict) else False
        from pcode import sandbox

        return sandbox.is_enabled()

    def _mcp_enabled_count(self) -> int:
        if self.hosted:
            info = getattr(self.controller, "state", {}).get("mcp")
            if not isinstance(info, dict):
                return 0
            servers = info.get("servers")
            if not isinstance(servers, list):
                return 0
            return sum(1 for item in servers if isinstance(item, dict) and item.get("enabled"))
        mcp = getattr(self.runtime, "mcp", None)
        enabled = getattr(mcp, "enabled", None)
        return len(enabled) if isinstance(enabled, dict) else 0

    def _folder_untrusted(self) -> bool:
        if self.hosted:
            info = getattr(self.controller, "state", {}).get("trust")
            return (not bool(info.get("trusted", True))) if isinstance(info, dict) else False
        from pcode.trust import is_folder_trusted

        return not is_folder_trusted(self.workspace)

    def set_show_commands(self, mode: str) -> None:
        mirrored = self.transcript.command_scrollback
        self.transcript.command_mode = mode
        self.persist_defaults(show_commands=mode)
        # Reproject retained results as well as future completions.
        if self.transcript.command_scrollback != mirrored:
            self.transcript.regenerate()
        if self.transcript.output is not None:
            self.transcript.output.app.invalidate()

    def show_commands(self, argument: str) -> None:
        """`/show-commands [off|activity-panel|scrollback]`; the bare command cycles."""
        usage = f"Usage: /show-commands [{'|'.join(COMMAND_MODES)}]"
        # `on` is what `scrollback` was called before there were three modes.
        argument = canonical("show_commands", argument)
        if argument and argument not in COMMAND_MODES:
            raise ValueError(usage)
        if not argument:
            current = self.transcript.command_mode
            argument = COMMAND_MODES[(COMMAND_MODES.index(current) + 1) % len(COMMAND_MODES)]
        self.set_show_commands(argument)
        self.transcript.flash(f"Commands: {argument}. {usage}; bare cycles ({self.shortcut('g')})")

    def shortcut(self, key: str) -> str:
        """How this session's prompt spells shortcut ``key``, e.g. Ctrl+O."""
        bindings = getattr(self.prompt_session, "command_bindings", None)
        if bindings is not None:
            return bindings.action_label(key)
        shortcuts = getattr(self.prompt_session, "shortcuts", None)
        return shortcuts.label(key) if shortcuts is not None else shortcut_label(key)

    def persist_defaults(self, **updates: str) -> None:
        try:
            save_preferences(**updates)
        except OSError, ValueError:
            self.transcript.warning("Could not save defaults; this selection applies only here.")

    def forget_defaults(self, *keys: str) -> None:
        from pcode.preferences import update_preferences

        try:
            update_preferences({}, remove=keys)
        except OSError, ValueError:
            self.transcript.warning("Could not update defaults; this change applies only here.")

    def _inspect_commands(self) -> tuple[Command, ...]:
        return (
            Command(
                "/status",
                "Show model, workspace, session, and context usage",
                self.status,
                group="Inspect",
            ),
            Command(
                "/tools",
                "Browse tool calls and results; 'failed' or 'edits' narrows them",
                self.tools,
                ("failed", "edits"),
                group="Inspect",
            ),
            Command(
                "/diffs",
                "Git diff of this worktree's branch, or of files edited this session",
                self.diffs,
                group="Inspect",
            ),
            Command(
                "/links",
                "Pick a URL from this conversation and open it in the browser",
                self.links,
                group="Inspect",
            ),
            Command(
                "/copy",
                "Choose a response to copy, or a quote or code block from it",
                self.copy,
                group="Inspect",
            ),
            Command(
                "/paste-image",
                "Save the clipboard's image and add its path to the prompt",
                self.paste_image,
                group="Inspect",
            ),
            Command(
                "/tree",
                "Browse the conversation tree and fork from any point",
                self.select_tree,
                group="Inspect",
            ),
        )

    def tools(self, argument: str) -> None:
        self.run_next(self.conversation_pickers.inspect_tools, argument)

    def diffs(self, argument: str) -> None:
        if argument:
            raise ValueError("Usage: /diffs")
        self.run_next(self.conversation_pickers.browse_diffs)

    def links(self, argument: str) -> None:
        if argument:
            raise ValueError("Usage: /links")
        self.run_next(self.conversation_pickers.choose_link)

    def copy(self, argument: str) -> None:
        if argument:
            raise ValueError("Usage: /copy")
        self.run_next(self.conversation_pickers.choose_copy)

    def paste_image(self, argument: str) -> None:
        """Save the clipboard's image and name it in the draft, which sends it along.

        Terminals paste text only, so the picture is read from the system
        clipboard and kept as a file; the prompt carries its path like any other.
        """
        if argument:
            raise ValueError("Usage: /paste-image")
        self.run_next(self._paste_image)

    async def _paste_image(self) -> None:
        """Read the clipboard off the loop: helpers can take seconds on a large image."""
        from pcode.clipboard import image
        from pcode.prompt_images import paste, reference

        data, why = await asyncio.to_thread(image)
        if data is None:
            self.transcript.warning(
                f"{why}. Save the image to a file and put its path in the prompt."
            )
            return
        path, unsendable = await asyncio.to_thread(paste, data)
        if unsendable:
            # Said now, not when the turn starts and finds it cannot be sent.
            self.transcript.warning(f"The pasted image is too large to send: {unsendable}.")
            return
        if self.prompt_session is not None:
            buffer = self.prompt_session.default_buffer
            before = buffer.text[: buffer.cursor_position]
            space = "" if not before or before[-1].isspace() else " "
            buffer.insert_text(f"{space}{reference(path)} ")
            self.prompt_session.app.invalidate()
        self.transcript.flash(f"Pasted an image: {reference(path)}")
        if self.controller.image_input() is False:
            self.transcript.warning(
                f"{self.controller.model} does not accept images. "
                "Switch with /model before sending, or it gets a note in the image's place."
            )

    def help(self, argument: str) -> None:
        self.transcript.help(self.registry, self.shortcut)

    def present_events(self, events) -> None:
        present_events(
            events,
            activity=self.activity,
            transcript=self.transcript,
            edits=self.conversation_pickers.edits,
        )

    def theme_preview(self, argument: str) -> None:
        self.present_events(self.preview.demo())
        self.transcript.syntax_gallery()

    def theme(self, argument: str) -> None:
        """Pick and save a palette; bare `/theme` flips it for this session only.

        Saving the flip would pin every later session to it, and with it turn
        off following the terminal's light/dark switches.
        """
        theme = argument or ("light" if self.transcript.resolved_theme == "dark" else "dark")
        self.transcript.theme = theme
        if not argument:
            message = f"{theme} for this session; /theme {theme} saves it"
        else:
            self.persist_defaults(theme=theme)
            message = theme
        if theme == "auto":
            message += f" ({self.transcript.resolved_theme})"
            if self.chrome.appearance is not None:
                # The detected value may be stale; the answer repaints if it differs.
                self.chrome.appearance.refresh()
        self.transcript.flash(f"Theme: {message}.")
        self.transcript.regenerate()

    def follow_appearance(self, detected: str) -> None:
        """The terminal reported its appearance; repaint what follows it.

        Always invalidates the editor: shaded frames mix from the reported
        background even when the theme stays (another dark profile), or under
        a fixed `/theme`. A mode 2031 flip carries no color, so it asks for
        one; the OSC 11 answer records a matching theme, so this asks once.
        """
        reported = terminal_background()
        appearance = self.chrome.appearance
        if appearance is not None and (reported is None or reported[1] != detected):
            appearance.refresh()
        if detected != self.transcript.detected_theme:
            self.transcript.detected_theme = detected
            if self.transcript.theme == "auto":
                self.transcript.regenerate()
        if self.prompt_session is not None:
            self.prompt_session.app.invalidate()

    def syntax(self, argument: str) -> None:
        """Choose the Pygments style for code, the completion menu and the prompt.

        Each palette keeps its own style, so switching to the other palette and
        back restores the style picked for it rather than the last one set.
        """
        palette = self.transcript.resolved_theme
        if argument:
            SETTINGS[f"syntax_{palette}"].validate(f"syntax_{palette}", argument)
            self.transcript.syntax_themes[palette] = argument
            self.persist_defaults(**{f"syntax_{palette}": argument})
        self.transcript.flash(f"Syntax ({palette}): {self.transcript.syntax_themes[palette]}.")
        self.transcript.regenerate()

    def status(self, argument: str) -> None:
        """Popup in the interactive editor; plain notes wherever there is no editor."""
        if argument:
            raise ValueError("Usage: /status")
        if self.transcript.output is not None:
            self.run_next(self.session_pickers.show_session_info)
            return
        for label, value in self.controller.overview.rows():
            self.transcript.note(f"{label}: {value}")

    def _session_commands(self) -> tuple[Command, ...]:
        return (
            Command(
                "/resume",
                "Browse and search saved sessions to resume",
                self.select_session,
                group="Session",
            ),
            Command(
                "/import",
                "Continue a Claude Code, Antigravity, Grok Build or Codex session here",
                self.import_session,
                group="Session",
            ),
            Command(
                "/todo",
                "Add a backlog task, or browse the task board: start, open, edit, finish",
                self.todo,
                free_arguments=True,
                group="Session",
            ),
            self.controller.registry.find("/rename"),
            Command(
                "/attach",
                "Show a running session here, leaving this one running if it is in a "
                "host: HOST | - (the previous one); bare lists them",
                self.switch,
                aliases=("/switch",),
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/fork",
                "Copy this conversation into a background session in its own worktree; "
                "with PROMPT it works on that and this terminal stays here",
                self.fork,
                free_arguments=True,
                group="Session",
            ),
            Command(
                "/restart",
                "Restart this background session's host on the pcode installed now, "
                "continuing a running turn; all: every host on older code",
                self.restart,
                arguments=("all",),
                group="Session",
            ),
            Command(
                "/stop",
                "End this background session's host and quit, as any exit does",
                self.connection.stop_host,
                group="Session",
            ),
            Command(
                "/detach",
                "Quit, leaving this session's background host running; "
                "a session running here moves into a host instead",
                self.connection.detach,
                group="Session",
            ),
        )

    def select_session(self, argument: str) -> None:
        self.run_next(self.session_pickers.choose_session)

    def import_session(self, argument: str) -> None:
        self.run_next(self.session_pickers.choose_outside_session)

    def todo(self, argument: str) -> None:
        """`/todo TEXT` adds to Backlog immediately; bare `/todo` opens the task board picker."""
        text = argument.strip()
        if not text:
            self.run_next(self.session_pickers.browse_todos)
            return
        from pcode.tasks import TaskError, TaskStore

        try:
            task = TaskStore(self.workspace).create(text)
        except (OSError, TaskError) as error:
            raise ValueError(str(error)) from None
        self.transcript.flash(f"Added to backlog ({task.id}): {task.title}")

    # Session hosts: the conversation runs in another process (`pcode.host`)
    # and this terminal only renders it, so it can leave and come back.

    @property
    def hosted(self) -> bool:
        return self.connection.hosted

    def switch(self, argument: str) -> None:
        """`/attach` (once `/attach`): show another running session in this terminal."""
        if not self.model and not self.hosted:
            raise ValueError("/attach needs a model; this is a local UI preview.")
        argument = argument.strip()
        if argument.split(maxsplit=1)[:1] == ["new"]:
            # Host IDs are hex, so this was only ever the old `/switch new`.
            raise ValueError(
                f"Starting a session is /new PROMPT now (or {self.shortcut('n')} in the "
                "/attach list)."
            )
        if argument == "-" and self.connection.previous == Previous():
            raise ValueError("No previous session in this terminal yet; /attach lists them all.")
        self.connection.check_leaving("/attach")
        self.run_next(self.session_hosts.switch_session, argument)

    def new_in_background(self, prompt: str) -> None:
        """`/new PROMPT`: a new session works on it in a host; this terminal stays here."""
        if not self.model:
            raise ValueError("/new PROMPT needs a model; this is a local UI preview.")
        self.run_next(self.session_hosts.start_host_session, prompt)

    def fork(self, argument: str) -> None:
        if not self.model:
            raise ValueError("/fork needs a model; this is a local UI preview.")
        if self.connection.active_session_id() is None:
            raise ValueError(
                "Nothing to fork yet: a session is saved with its first prompt. "
                "/new PROMPT starts another beside it."
            )
        prompt = argument.strip()
        # With a prompt the copy works in the background; this terminal stays.
        if not prompt:
            self.connection.check_leaving("/fork")
        self.run_next(self.session_hosts.fork_session, prompt)

    def offer_fork_draft(self, draft: str) -> bool:
        """Put the prompt a fork left unanswered in the editor, if nothing is typed there."""
        session = self.prompt_session
        if not draft or session is None or session.default_buffer.text:
            return False
        session.default_buffer.text = draft
        session.default_buffer.cursor_position = len(draft)
        return True

    def restart(self, argument: str) -> None:
        if argument == "all":
            self.run_next(self.session_hosts.restart_stale_hosts)
            return
        if argument:
            raise ValueError("Usage: /restart [all]")
        if not self.hosted:
            raise ValueError("/restart restarts a session host; quit and relaunch for new code.")
        # Mid-turn too: the host stops the turn at its checkpoint, and its
        # successor continues it ahead of anything queued.
        self.run_next(self.session_hosts.restart_host)

    async def show_session(
        self, controller, welcome: dict, note: str, *, preserve_welcome: bool = False
    ) -> None:
        """Draw the hosted session this terminal has just turned to, then what it does next.

        `note` says how it got here; `preserve_welcome` keeps the welcome banner
        over a conversation with nothing in it.
        """
        if forked := welcome.get("forked_from"):
            note += f" · continuing a copy of {forked}"
            if not welcome.get("fork_requested"):
                note += ", which was open elsewhere"
        if self.offer_fork_draft(welcome.get("draft", "")):
            note += f" · {FORK_DRAFT_NOTE}"
        self._attach_note = note
        self.activity.reset()
        self.chrome.progress.switched()
        self.reconcile_terminal()
        self.conversation_pickers.forget_changes()
        for name, value in welcome["activity"].items():
            controller.apply_field(name, value)
        self.commands_changed()
        try:
            self._draw_settled(controller.runtime.session, welcome, note, preserve_welcome)
        finally:
            # Whatever could not be drawn, what the host does next is.
            await controller.start(welcome)
            if controller.startup_pending:
                self.activity.begin_startup("Starting agent")
            elif self.activity.startup_label:
                self.activity.finish_startup(ok=controller.startup_error is None)
            self.host_watch.start()
            self.redraw()

    def _draw_settled(self, journal, welcome: dict, note: str, preserve_welcome: bool) -> None:
        """The conversation up to the running turn, under `note`."""
        end = welcome["settled_end"] if welcome["settled_end"] is not None else 0
        if preserve_welcome and (journal is None or not journal.transcript_records(end)):
            # Brand-new hosted session: keep the welcome banner in scrollback
            # rather than clearing the screen to draw a single attach note.
            if journal is not None:
                self.activity.plan = journal.latest_plan()
            self.activity.tools.clear()
            self.transcript.retained_note(note)
        elif journal is not None:
            self.replay(journal, note=note, end=end)
        else:
            with self.transcript.restore():
                self.transcript.retained_note(note)

    def session_ended(self) -> None:
        self.connection.session_ended()

    def select_tree(self, argument: str) -> None:
        self.run_next(self.conversation_pickers.choose_tree)

    def agents(self, argument: str) -> None:
        if not self.activity.workers.items:
            self.transcript.note("No sub-agents yet. They appear once the model delegates a task.")
            return
        self.run_next(self.conversation_pickers.read_workers)

    def replay(self, saved=None, *, note: str | None = None, end: int | None = None) -> None:
        """Redraw a saved conversation. `saved` names one the runtime does not hold yet.

        `end` stops at that journal offset: a host sends the rest as it happened.
        """
        from pcode.diagnostics import strip_controls
        from pcode.job_notices import WAKE_SOURCE

        saved = saved or self.runtime.session
        self.activity.plan = saved.latest_plan()
        # Reopening never leaves tools running. Settled results belong to the
        # transcript, including hidden command payloads needed by later toggles.
        self.activity.tools.clear()
        with self.transcript.restore():
            self.transcript.retained_note(note or f"Resumed {saved.info.id}")
            if saved.forked_from:
                self.transcript.retained_note(forked_note(saved))
            for record in saved.transcript_records(end):
                kind = record["kind"]
                if kind in ("turn_started", "steering"):
                    # A job wake-up's notice stays out, as it does live: the
                    # job's own `JobFinished` row already says what it holds.
                    if record["prompt"] and record.get("source") != WAKE_SOURCE:
                        self.transcript.user(
                            strip_controls(record["prompt"]),
                            source=record.get("source") or "",
                        )
                elif kind in ("Thinking", "thinking_partial"):
                    self.transcript.thinking(strip_controls(record["text"]).rstrip("\n") + "\n\n")
                elif kind == "CacheBust":
                    continue  # Kept in the journal; live runs show it in the footer.
                elif kind == "RunWarning":
                    self.transcript.events((RunWarning(strip_controls(record["text"])),))
                elif kind == "EditCompleted":
                    from pcode.edits import change_from_record

                    self.transcript.edit(change_from_record(record))
                elif kind in {"ToolSummary", "JobFinished"}:
                    result = record.get("result")
                    self.transcript.tool_result(
                        ToolSummary(
                            record["name"],
                            strip_controls(record["detail"]),
                            record.get("failed", False),
                            record.get("call_id", ""),
                            record.get("elapsed_seconds"),
                            strip_controls(record.get("error", "")),
                            strip_controls(record.get("command", "")),
                            result=strip_controls(result) if isinstance(result, str) else None,
                            outcome=record.get("outcome", ""),
                            parent_call_id=record.get("parent_call_id", ""),
                            purpose=strip_controls(record.get("purpose", "")),
                            execution=record.get("execution", ""),
                            exit_code=recorded_exit_code(record.get("exit_code")),
                        )
                    )
                elif kind in ("Message", "partial"):
                    self.transcript.events((Message(strip_controls(record["markdown"])),))
                    if kind == "partial":
                        self.transcript.warning("[Partial output from an interrupted run]")

    def quit(self, argument: str) -> None:
        self.running = False

    def refresh_branch(self) -> bool:
        """Read only Git metadata; called off the UI thread, never during rendering.

        Reports whether the branch moved, so an unchanged one costs no repaint.
        """
        previous = self.branch
        try:
            result = subprocess.run(
                ["git", "-C", str(self.workspace), "symbolic-ref", "--quiet", "--short", "HEAD"],
                capture_output=True,
                text=True,
                timeout=1,
            )
            if result.returncode == 1:  # Detached HEAD: show its short commit instead.
                result = subprocess.run(
                    ["git", "-C", str(self.workspace), "rev-parse", "--short", "HEAD"],
                    capture_output=True,
                    text=True,
                    timeout=1,
                )
            self.branch = plain(result.stdout.strip(), limit=None) if result.returncode == 0 else ""
        except OSError, subprocess.TimeoutExpired:
            self.branch = ""
        return self.branch != previous

    def toolbar(self):
        from pcode.btw_view import current

        width = get_app().output.get_size().columns
        location = plain(location_label(self.workspace, self.branch), limit=None)
        model = self.model if self.model else "preview"
        if self.model and self.team is not None:
            worker = self.team.worker
            if ":" in worker and not worker.startswith("chain:"):
                worker = worker.partition(":")[2]
            model = f"{self.model} → {worker}"
        if self.model and self.auto is not None:
            model = f"Auto · {model}"
        if self.model and (effort := self.current_effort()) != "n/a":
            model += f" ({effort})"
            if effort == "persistent" and (deadline := self.controller.reasoning_deadline()):
                model += f" until {deadline}"
        # Read left to right and cut from the right: the path leads, then send
        # mode and live activity, then metadata, with the help hint last.
        btw = current(self.activity)
        btw_model_override = False
        if btw:
            newest = btw[-1]
            if newest.model:
                model = newest.label or newest.model
                btw_model_override = True
            elif newest.effort:
                model = f"{self.model} ({newest.effort})" if self.model else newest.effort
                btw_model_override = True
            segments = [("btw", "btw reply")]
        else:
            once = " (once)" if self.typed.send_mode_once else ""
            segments = [("mode", f"{self.typed.next_send_mode}{once}")]
        if self._sandbox_enabled():
            segments.extend([("sep", " · "), ("activity", "sandbox")])
        if mcp_count := self._mcp_enabled_count():
            segments.extend([("sep", " · "), ("activity", f"mcp {mcp_count}")])
        if self._folder_untrusted():
            segments.extend([("sep", " · "), ("untrusted", "untrusted")])
        if self._startup_pending:
            segments.extend([("sep", " · "), ("activity", "starting")])
        # No "working" label: the status on the editor's top border already says so.
        if self.activity.busy:
            if self.activity.queued:
                steering = self.activity.queued_modes.count("steering")
                queued = self.activity.queued - steering
                if steering:
                    segments.extend([("sep", " · "), ("activity", f"{steering} steering pending")])
                if queued:
                    segments.extend([("sep", " · "), ("activity", f"{queued} queued")])
        if count := self.activity.job_count:
            label = "job" if count == 1 else "jobs"
            segments.extend([("sep", " · "), ("activity", f"{count} {label}")])
        # Side questions are not "working": they neither block input nor end the
        # turn, so they get their own counter rather than the activity label.
        if running := self.asides.running:
            segments.extend([("sep", " · "), ("activity", f"{running} btw running")])
        if unread := self.asides.unread:
            segments.extend([("sep", " · "), ("activity", f"{unread} btw ready")])
        served = self.controller.served_model
        fallback_active = bool(self.rate_limit_fallback_from or served) and not btw_model_override
        if fallback_active and served:
            # The model answering leads; the one chosen follows, with its effort.
            model = f"{served}, not {model}"
        model_role = "model-fallback" if fallback_active else "model"
        model_text = f"↳ {model}" if fallback_active else model
        segments.extend([("sep", " · "), (model_role, plain(model_text, limit=None))])
        context = self.controller.context_label()
        # Colorize the token counts distinctly from the " · " and "/" around them.
        parts = re.split(r"(~?\d[\d.]*[a-z]?)", context)
        segments.extend(
            ("context-value", part)
            if re.fullmatch(r"~?\d[\d.]*[a-z]?", part)
            else ("context", part)
            for part in parts
            if part
        )
        if self.activity.cache_note:
            segments.extend([("sep", " · "), ("cache", self.activity.cache_note)])
        if self.activity.show_hints:
            shortcuts = getattr(self.prompt_session, "shortcuts", None)
            if shortcuts is None:
                shortcuts = PrefixKeys()
            segments.extend([("sep", " · "), ("hint", shortcuts.summary())])
        details = "".join(value for _, value in segments)
        # The path takes any spare width; under pressure it keeps a third of
        # the row, and never so much that the send mode after it is cut.
        spare = width - cell_len(details) - 4  # The leading space and " · ".
        # One more cell than the separators for the line's own trailing "…".
        floor = min(width // 3, width - cell_len(segments[0][1]) - 5)
        path = Text(location)
        path.truncate(max(spare, floor, 1), overflow="ellipsis")
        text = Text(f" {path.plain} · {details}" if path.plain else f" {details}")
        text.truncate(width, overflow="ellipsis")
        prefix = [("text", " ")]
        if path.plain:
            prefix.extend([("location", path.plain), ("sep", " · ")])
        segments = prefix + segments
        # Slice the already cell-truncated text, preserving its ellipsis and the
        # same narrow-terminal priorities without splitting wide characters.
        fragments = []
        remaining = text.plain
        for role, value in segments:
            if not remaining:
                break
            fragments.append((f"class:bottom-toolbar.{role}", remaining[: len(value)]))
            remaining = remaining[len(value) :]
        return fragments

    def handle(self, text: str) -> bool:
        """Handle commands/preview synchronously; return whether a live run is needed."""
        text = text.strip()
        if not text:
            return False
        if self.model and not text.startswith("/"):
            return True
        if text.startswith("/"):
            if bare_agents(text):
                self.agents("")
                return False
            try:
                if not self.registry.dispatch(text):
                    self.transcript.warning(
                        "Unknown command. Type /help to see available commands."
                    )
            except ValueError as error:
                self.transcript.error(str(error))
            return False
        self.transcript.user(text)
        self.present_events(self.preview.reply(text))
        return False

    async def run_live(
        self,
        output: TerminalOutput,
        text: str,
        *,
        continuing: bool = False,
        wake: bool = False,
    ) -> bool:
        """Run one turn shown through `output`: the controller's turn, this terminal its view."""
        self.output = output
        return await self.controller.run_turn(text, continuing=continuing, wake=wake)

    def run_next(self, step: Callable[..., Awaitable[None]], *args) -> None:
        """Have `run_command` await `step(*args)` once the running handler returns.

        A command's handler is synchronous, so this is how one opens a popup or
        starts a host. It asks for one step at most, as the last thing it does.
        """
        self.next_step = partial(step, *args)

    async def run_command(self, text: str, *, idle: bool, tag) -> None:
        """Run a slash command the controller handed back to this terminal.

        `idle` says whether the session was idle when it was sent, and `tag`
        is the popup stamp it was sent with (see `Popups`).
        """
        self.popups.command_started(tag)
        # Not this command's: `preview_reply` hands `handle` a prompt that reads as one.
        self.next_step = None
        try:
            if tag is HANDOFF_TAG:
                self.connection.idle_move_due()
            elif (prompt := background_prompt(text)) is not None:
                # The session's own registry has /new too: that is the bare one.
                try:
                    self.new_in_background(prompt)
                except ValueError as error:
                    self.transcript.error(str(error))
            elif bare_agents(text):
                self.agents("")
            else:
                self.handle(text)
            step, self.next_step = self.next_step, None
            if step is not None:
                await step()
        except PopupSuperseded:
            pass
        finally:
            self.popups.command_finished()

    async def after_command(self, tag=None) -> None:
        await self.output.flush()
        if not self.running and self.prompt_session.app.is_running:
            self.prompt_session.app.exit()

    async def run_async(self) -> None:
        loop = asyncio.get_running_loop()
        previous = signal.getsignal(signal.SIGUSR2)
        try:
            # `AppRestart.request`, through everything below, cleanup included.
            loop.add_signal_handler(signal.SIGUSR2, self.app_restart.request)
        except NotImplementedError, RuntimeError, ValueError:
            await self._run_editor()  # No signals here (not the main thread).
            return
        from pcode import cli

        if cli.app_restart_signalled:  # Before this process got this far.
            cli.app_restart_signalled = False
            self.app_restart.request()
        try:
            await self._run_editor()
        finally:
            restore_signal_handler(loop, signal.SIGUSR2, previous)

    async def _run_editor(self) -> None:
        """Build the editor, run the session behind it, and close all of it however it ends.

        The order is a contract (`tests/test_editor_lifecycle.py`). Typing can begin
        the moment the editor runs, so what takes it is in place before; the session
        starts only then, and nothing drawn needs it. On the way out each part is
        closed while what it writes to still works: the host connection after the
        exit is settled on it, the output last.
        """
        # This frontend owns the terminal; suppress the framework's unsolicited banner.
        os.environ.setdefault("PYDANTIC_AI_NO_BANNER", "1")
        # A brand-new session shows the welcome banner; attaching to an existing
        # host or resuming a saved conversation replays directly instead of
        # flashing a welcome block only to wipe it a moment later.
        fresh_launch = not self.resuming and (
            self._host_launch is None or self._host_launch.process is not None
        )
        welcome_rows = (
            self.transcript.welcome(self.model, str(self.workspace)) if fresh_launch else 0
        )
        initial_row = take_initial_cursor_row()
        if self._host_launch:
            self.connection.expect_host()

        commands: asyncio.Queue = asyncio.Queue()
        self.connection.run_in_terminal = lambda text, tag: commands.put_nowait((text, tag))
        drafts = Drafts(default_dir())
        session = self._create_prompt(drafts)
        output = self._show_in(session)
        self.host_watch.open(session.app)
        self.chrome.open(session.app)
        stalls = self._stall_watch()

        def start() -> None:
            run = session.app.create_background_task
            restore_stdin()
            replay_pending_input(session.app, self.follow_appearance)
            if initial_row is not None:
                start_below(session.app, initial_row + welcome_rows)
            if stalls is not None:
                run(stalls.heartbeat())
            run(self._watch_branch())
            run(output.run())
            run(self._run_terminal_commands(commands))
            run(drafts.run())
            self.chrome.run(session.app)
            self._start_session(fresh_launch=fresh_launch)
            if self.initial_prompt:
                # Queued like a typed message: it waits for the backend the same
                # way, and Ctrl+C clears it the same way.
                self.typed.submit(self.initial_prompt)
            self.app_restart.editor_started()

        try:
            await session.app.run_async(pre_run=start)
            # Before `leave_controller` closes the connection the stop goes out on.
            self.connection.stop_host_on_exit()
        finally:
            # Whatever is still unsent, without waiting for the next save.
            drafts.save()
            if stalls is not None:
                stalls.stop()
            self.chrome.close(session.app)
            await self.connection.leave_controller(self.controller, flush=True)
            if (thread_view := getattr(session, "btw_view", None)) is not None:
                # Close any open thread, and with it the drawer.
                self.side_threads.close()
                thread_view.sync()
                # The editor no longer renders, so a drawer's close goes out now.
                output.app.output.flush()
            await output.flush(drain=True)
            self.transcript.output = None
        self.print_resume_hint()

    # What the editor is made of

    def _create_prompt(self, drafts: Drafts):
        """The editor's session, with what each of its keys does."""
        typed = self.typed
        session = create_prompt(
            self.registry,
            activity=self.activity,
            transcript=self.transcript,
            workspace=lambda: self.workspace,
            on_submit=typed.submit,
            on_interrupt_submit=typed.interrupt,
            on_command=typed.submit,
            on_cancel=typed.cancel,
            on_busy_exit=typed.busy_exit,
            on_panel=self.set_show_activity,
            on_thinking=self.show_thinking,
            on_commands=lambda: self.show_commands(""),
            on_effort=self.adjust_effort,
            on_send_mode=typed.cycle_send_mode,
            on_model=lambda: typed.submit("/model"),
            on_previous_session=lambda: typed.submit("/attach -"),
            on_copy_response=lambda: typed.submit("/copy"),
            on_paste_image=lambda: typed.submit("/paste-image"),
            on_btw=self.side_threads.toggle,
            on_btw_next=self.side_threads.show_next,
            on_btw_close=self.side_threads.close,
            bottom_toolbar=self.toolbar,
            # Whichever controller is on screen: /attach replaces it.
            session_title=lambda: self.controller.session_title(),
            session_tips=lambda: self.controller.capability_tips(),
            drafts=drafts,
            kitty_spinners=self.chrome.load_spinners(),
            vi_mode=load_preferences().get("editing_mode", "emacs") == "vi",
        )
        # A thread shown in the drawer is read: a host's other terminals stop calling it ready.
        if (thread_view := getattr(session, "btw_view", None)) is not None:
            thread_view.on_read = self.side_threads.seen
            thread_view.drawer_host = self.side_threads.drawer_host
        return session

    def _show_in(self, session) -> TerminalOutput:
        """Draw the transcript and the turns above this editor from now on."""
        output = TerminalOutput(
            self.transcript.console,
            session.app,
            code_theme=lambda: self.transcript.code_theme,
            rich_theme=lambda: self.transcript.rich_theme,
        )
        self.transcript.output = output
        self.output = output
        self.prompt_session = session
        session.app.style = DynamicStyle(
            lambda: self.transcript.prompt_style(
                self.activity.task_style, self.activity.frame_style
            )
        )
        return output

    def _stall_watch(self):
        """A log of the event loop's stalls, when the `stall_log` setting asks for one."""
        if load_preferences().get("stall_log", SETTINGS["stall_log"].default) != "on":
            return None
        from pcode.stall_log import StallWatch

        # Read from the watcher thread: plain attribute reads only.
        return StallWatch(
            context=lambda: {"busy": self.activity.busy, "status": self.activity.status}
        )

    async def _watch_branch(self) -> None:
        """Keep the footer's branch current without a Git process every 2 s.

        A branch moves because the session moved it, so the turn boundary
        (`after_turn`) is the moment that matters and this loop only has to notice
        a checkout made in another terminal. Polling faster ran `git` ~1800
        times an hour and repainted the whole layout each time, for a value
        that changes once a session.
        """
        while True:
            if await asyncio.to_thread(self.refresh_branch):
                self.prompt_session.app.invalidate()
            await asyncio.sleep(BRANCH_POLL_SECONDS)

    async def _run_terminal_commands(self, commands: asyncio.Queue) -> None:
        """In a hosted session, the terminal's own commands run here, not in the host."""
        while True:
            text, tag = await commands.get()
            try:
                await self.run_command(text, idle=True, tag=tag)
            except Exception as error:
                self.transcript.error(error_message(error, unexpected=f"{text} failed"))
            await self.after_command()

    # The session behind it

    def _start_session(self, *, fresh_launch: bool) -> None:
        """Connect to the session's host, or run the session here."""
        run = self.prompt_session.app.create_background_task
        if self.connection.state is State.CONNECTING:
            label = (
                "Resuming session"
                if self.resuming
                else "Starting session"
                if self._host_launch and self._host_launch.process
                else "Connecting to session"
            )
            self.activity.begin_startup(label)
            starting = self._connect_first_host(preserve_welcome=fresh_launch)
            run(self._start_then_offer(starting) if fresh_launch else starting)
            return
        if self._startup_pending:
            self.activity.begin_startup("Resuming session" if self.resuming else "Starting pcode")
        elif fresh_launch and self.transcript.console.is_terminal:
            # Preview mode has no backend wait: run just the brief settle sweep.
            self.activity.finish_startup(ok=True)
        self.connection.run_controller(self.controller)
        run(self._start_then_offer(self._initialize()) if fresh_launch else self._initialize())

    async def _start_then_offer(self, starting: Awaitable[None]) -> None:
        """Start a new session, then offer other tools' sessions if the project is new here."""
        await starting
        if self.model and self._startup_error is None:
            await self.session_pickers.offer_outside_sessions()

    async def _connect_first_host(self, *, preserve_welcome: bool) -> None:
        try:
            async with self.connection.lock:
                launch, self._host_launch = self._host_launch, None
                try:
                    controller, welcome = await self.session_hosts.connect_or_respawn(launch)
                except Exception as error:
                    self._startup_error = error
                    self._startup_pending = False
                    self.activity.finish_startup(ok=False)
                    self.transcript.error(error_message(error), title="Session host failed")
                    self.connection.not_attached()
                    self.prompt_session.app.invalidate()
                    return
                await self.connection.adopt_controller(
                    controller,
                    welcome,
                    f"Attached to session host {controller.id}",
                    preserve_welcome=preserve_welcome,
                )
        finally:
            self.connection.started.set()

    async def _initialize(self) -> None:
        """Bring up the agent behind the session here, then let what was typed through."""
        # Replaying is a journal read of a few milliseconds, while the
        # provider stack below takes a second or two to import. Draw the
        # conversation first: waiting for a backend you have not used yet
        # to see what was already said is a wait for nothing.
        app = self.prompt_session.app
        controller = self.controller
        replayed = self.resuming and self._saved_session is not None
        if replayed:
            resumed = self._saved_session
            # Offered once; the replay's note mentions it only if it went in.
            if not self.offer_fork_draft(resumed.fork_draft):
                resumed.fork_draft = ""
            self.replay(resumed)
            resumed.fork_draft = ""
            controller.conversation_shown = True
        try:
            await self._initialize_runtime()
            controller.show_startup_context()
            controller.warn_without_credentials()
            saved = getattr(self.runtime, "session", None)
            if self.model and saved:
                self.transcript.retained_note(f"Saving session: {saved.info.id}")
            if self.resuming and not replayed:
                self.replay()
        except Exception as error:
            self._startup_error = error
            self.transcript.error(error_message(error), title="Agent startup failed")
            controller.clear_queue()
            controller.refresh_busy()
        else:
            app.create_background_task(self._refresh_metadata())
            app.create_background_task(controller.warn_outdated())
            controller.mcp_servers.start_defaults()
        finally:
            self._startup_pending = False
            if self.activity.startup_label:
                self.activity.finish_startup(ok=self._startup_error is None)
            controller.open_queue()
            self.connection.started.set()
            app.invalidate()

    async def _refresh_metadata(self) -> None:
        refresh = getattr(self.runtime, "refresh_context", None)
        if refresh is not None:
            try:
                await refresh()
            except Exception:
                # Optional metadata must not take down a usable editor.
                pass
            finally:
                self.prompt_session.app.invalidate()

    def cancel(self) -> None:
        """Ctrl+C, for whichever controller this terminal is showing now."""
        self.side_threads.forget_auto_opens()
        self.connection.cancel()

    def print_resume_hint(self) -> None:
        if self.hosted:
            if line := self.connection.left_behind():
                self.transcript.console.print(line, markup=False)
            return
        saved = getattr(self.runtime, "session", None)
        if saved is None:
            self.transcript.console.print("Session not saved; no continue command available.")
        else:
            from pcode.sessions import session_root

            command = ["pcode", "--continue", saved.info.id]
            if saved.directory.parent.resolve() != session_root().resolve():
                command.extend(["--session-dir", str(saved.directory.parent.resolve())])
            self.transcript.console.print(f"Continue with: {shlex.join(command)}", markup=False)

    def run(self) -> None:
        asyncio.run(_stopping_provider_processes(self.run_async()))

    async def run_print_async(self, prompt: str, *, stdout=None) -> bool:
        """Answer one prompt without an editor: the reply to `stdout`, the rest to the transcript.

        The transcript console is expected to be stderr, so a pipe reading
        stdout sees the reply alone. A terminal gets rendered Markdown; a pipe
        gets its source, which is what a reader downstream can work with.
        Returns whether the turn succeeded.
        """
        os.environ.setdefault("PYDANTIC_AI_NO_BANNER", "1")
        reply = PrintedReply(
            sys.stdout if stdout is None else stdout,
            transcript=self.transcript,
            present=self.present_events,
        )
        if not self.model:
            for event in self.preview.reply(prompt):
                if isinstance(event, Message):
                    reply.write(event.markdown)
            return True
        # The tab looks busy from launch to exit: startup is part of the wait.
        self.activity.start_prompt(prompt)
        async with reply.tab_progress(self.activity).shown() as tab:
            try:
                await self._initialize_runtime()
            except Exception as error:
                self.transcript.error(error_message(error), title="Agent startup failed")
                return False
            if self._saved_session is not None and self._saved_session.forked_from:
                self.transcript.note(forked_note(self._saved_session))

            def retry_notice(text: str) -> None:
                tab.turn_retry()
                self.transcript.note(text)

            self.runtime.compaction_notice = self.transcript.note
            if hasattr(self.runtime, "retry_notice"):
                self.runtime.retry_notice = retry_notice
            if hasattr(self.runtime, "warning_notice"):
                self.runtime.warning_notice = self.transcript.warning
            if hasattr(self.runtime, "notice"):
                self.runtime.notice = self.transcript.note
            try:
                async with aclosing(self.runtime.stream(prompt)) as stream:
                    async for event in stream:
                        tab.turn_event()
                        if isinstance(event, PlanUpdated):
                            self.activity.plan = event.items
                        reply.event(event)
                        if (job_id := delivered_job(event)) is not None:
                            self.controller.report_delivered_job(job_id)
            except Exception as error:
                reply.settle()
                self.controller.report_finished_jobs()
                self.transcript.error(
                    workspace_gone(self.workspace) or error_message(error), title="Agent failed"
                )
                saved = getattr(self.runtime, "session", None)
                if saved is not None:
                    from pcode.diagnostics import home_relative

                    self.transcript.note(
                        f"Session and diagnostics: {home_relative(saved.directory)}"
                    )
                return False
        reply.settle()
        self.controller.report_finished_jobs()
        self.print_resume_hint()
        return True

    def run_print(self, prompt: str) -> bool:
        return asyncio.run(_stopping_provider_processes(self.run_print_async(prompt)))


def _profile_capture(args) -> tuple[Path, bool, bool] | None:
    """The capture this run should write: (directory, cpu tracing, memory tracing).

    Flags win over the saved `profile` default, which exists so the everyday
    session that feels slow is captured without remembering to ask for it.
    """
    from pcode.profiling import PROFILE_MODES, new_capture

    if args.no_profile or args.launch:
        # The picker execs away, so a capture of it would never be finished;
        # the pcode it starts makes its own.
        return None
    if args.profile is None:
        mode = load_preferences().get("profile", SETTINGS["profile"].default)
        if mode == "off" or mode not in PROFILE_MODES:
            return None
        return new_capture(), mode == "cpu", mode == "memory"
    # `--profile` without DIR names its own directory under the state directory.
    directory = new_capture() if args.profile is True else args.profile
    return directory, args.profile_cpu, args.profile_memory


def main() -> None:
    install_library_log()
    parser = argparse.ArgumentParser(
        description="Streaming terminal with a Coder agent",
        epilog=(
            f"Global defaults, without starting a session: pcode {CONFIG_USAGE}. "
            "See or drive the running Pcode.app: pcode app-ui --help"
        ),
    )
    # The workspace's `.pcode/preferences.json` overlays user defaults, so it has
    # to be known before the first load_preferences() (the --theme default).
    _select_project_root(sys.argv[1:])
    parser.add_argument("--version", action=_VersionAction)
    parser.add_argument(
        "--theme",
        choices=THEMES,
        default=load_preferences().get("theme", SETTINGS["theme"].default),
        help="Color theme (default: saved preference)",
    )
    parser.add_argument(
        "-m",
        "--model",
        help="Pydantic Agent model string; omitted = saved default or offline preview",
    )
    parser.add_argument(
        "-C", "--workspace", type=Path, help="Coder workspace (default: current directory)"
    )
    parser.add_argument(
        "--worktree",
        nargs="?",
        const=True,
        metavar="NAME",
        help="Work in a fresh .worktrees/NAME git worktree (default NAME: the session ID)",
    )
    parser.add_argument(
        "--no-worktree",
        action="store_true",
        help="Stay in the current checkout even when the worktree default is on",
    )
    parser.add_argument(
        "--task",
        metavar="ID",
        help="Claim a local task card, start a session for it, and send its body first",
    )
    parser.add_argument(
        "--sandbox",
        action="store_true",
        help="Run this session inside the filesystem and credential sandbox",
    )
    parser.add_argument(
        "--no-sandbox",
        action="store_true",
        help="Run this session without the sandbox even when the default is on",
    )
    parser.add_argument(
        "--comparison",
        help=argparse.SUPPRESS,  # Pcode.app: start read-only, as one model of this comparison.
    )
    # One positional list serves both the message and the `config` subcommand,
    # so an unquoted `pcode fix the bug` works and `config` needs no subparser.
    parser.add_argument(
        "prompt",
        nargs="*",
        metavar="PROMPT",
        help="Send this message first; with --print, read stdin when omitted",
    )
    parser.add_argument(
        "-p",
        "--print",
        action="store_true",
        help="Answer PROMPT without the editor: reply on stdout, tool activity on stderr",
    )
    parser.add_argument(
        "--theme-preview",
        dest="theme_preview",
        action="store_true",
        help="Print an offline sample and the syntax-style gallery, then exit",
    )
    # The flag was named --demo before it grew the style gallery; keep the old
    # spelling working for scripts and the Homebrew smoke test, out of --help.
    parser.add_argument("--demo", dest="theme_preview", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--sessions", action="store_true", help="List saved sessions and exit")
    parser.add_argument(
        "--delete-session",
        metavar="ID",
        help="Delete a saved session permanently (refused while it is open) and exit",
    )
    parser.add_argument(
        "--archive-session",
        metavar="ID",
        help="Archive a saved session and its board tasks (refused while it is open) and exit",
    )
    parser.add_argument(
        "--unarchive-session",
        metavar="ID",
        help="Restore an archived session and its board tasks and exit",
    )
    parser.add_argument(
        "--archived",
        action="store_true",
        help="With --sessions, list archived sessions instead",
    )
    parser.add_argument(
        "--completions",
        choices=COMPLETION_SHELLS,
        metavar="SHELL",
        help=f"Print a shell completion script ({', '.join(COMPLETION_SHELLS)}) and exit",
    )
    parser.add_argument(
        "-c",
        "--continue",
        dest="resume",
        nargs="?",
        const="latest",
        metavar="SESSION",
        help=(
            "Continue a session ID/prefix, or a copy of it if it is open elsewhere; "
            "omit SESSION for this directory's latest"
        ),
    )
    parser.add_argument(
        "--fork",
        action="store_true",
        help="With --continue: always continue a copy, leaving the original session unchanged",
    )
    parser.add_argument(
        "--fork-turn",
        metavar="TURN",
        help="With --fork: start the fork from this turn ID instead of the active tip",
    )
    parser.add_argument(
        "--fork-keep-turn",
        action="store_true",
        help=(
            "With --fork: keep a turn the original is still running as the copy's tip, "
            "rather than putting its prompt back in the editor (implied by a PROMPT)"
        ),
    )
    parser.add_argument(
        "--session-dir", type=Path, help="Override the private session storage directory"
    )
    parser.add_argument(
        "--no-save", action="store_true", help="Keep this live session in memory only"
    )
    parser.add_argument(
        "--host",
        action=argparse.BooleanOptionalAction,
        default=None,
        help="Run the conversation in a background session host that outlives this terminal; "
        "--no-host runs it inside this terminal (the default, unless session_host is on)",
    )
    complete_with(
        parser.add_argument(
            "--attach",
            nargs="?",
            const="",
            metavar="HOST",
            help="Attach to a running session host by host or session ID prefix; "
            "omit HOST for the most recent",
        ),
        "hosts",
    )
    # Pcode.app's native composer: start the host and print where it is (`pcode.app_spawn`).
    parser.add_argument(
        "--spawn-only", nargs="?", const="ask", choices=SPAWN_MODES, help=argparse.SUPPRESS
    )
    # With it: make a resumed session's deleted project folder again, empty.
    parser.add_argument("--recreate-project", action="store_true", help=argparse.SUPPRESS)
    # Global Conductor host (no coding/shell/file tools; workspace control RPCs).
    parser.add_argument("--conductor", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--hosts", action="store_true", help="List running session hosts and exit")
    parser.add_argument(
        "--launch",
        nargs="?",
        const="exit",
        choices=("exit", "shell"),
        metavar="THEN",
        help="Pick a workspace from those with saved sessions and start pcode there; "
        "THEN is what follows when it quits: exit (default) or a login shell in that "
        "workspace, for a terminal app's launch command",
    )
    parser.add_argument(
        "--json", action="store_true", help="With --hosts: one JSON array, for scripts and plugins"
    )
    host_kinds = ("all", "stale", "idle")
    parser.add_argument(
        "--kill-hosts",
        choices=host_kinds,
        help="Stop every session host, those running older pcode code, or those with "
        "nothing running (even with a terminal attached), and exit",
    )
    # The flag's old name, kept working for scripts and habit.
    parser.add_argument(
        "--stop-hosts", dest="kill_hosts", choices=host_kinds, help=argparse.SUPPRESS
    )
    parser.add_argument(
        "--restart-hosts",
        choices=("stale", "all"),
        help="Restart session hosts running older pcode code (or all of them) on the pcode "
        "installed now, keeping each conversation, and exit; busy ones are skipped",
    )
    parser.add_argument(
        "--email-listen",
        action="store_true",
        help="Take tasks by email from the account set up with --email-setup; "
        "each starts a sandboxed background session in its own worktree",
    )
    parser.add_argument(
        "--email-ttl",
        default="8h",
        metavar="DURATION",
        help="With --email-listen: stop listening after this long (default 8h)",
    )
    parser.add_argument(
        "--email-setup",
        nargs="?",
        const="",
        metavar="ADDRESS",
        help="Store a Gmail app password in the keychain and enable --email-listen for it",
    )
    parser.add_argument(
        "--profile",
        type=Path,
        nargs="?",
        const=True,
        metavar="DIR",
        help="Sample process-tree CPU/RSS to a new private DIR (default: the state directory)",
    )
    parser.add_argument(
        "--no-profile",
        action="store_true",
        help="Skip the capture this run even when the profile default is on",
    )
    parser.add_argument(
        "--profile-cpu",
        action="store_true",
        help="Also trace function CPU time across threads (much slower; requires --profile)",
    )
    parser.add_argument(
        "--profile-memory",
        action="store_true",
        help="Also trace Python allocations (slower; requires --profile)",
    )
    args = parser.parse_args()
    if args.delete_session or args.archive_session or args.unarchive_session:
        from pcode.sessions import (
            SessionError,
            archive_session,
            delete_session,
            unarchive_session,
        )

        try:
            if args.delete_session:
                delete_session(args.delete_session, args.session_dir)
            elif args.archive_session:
                archive_session(args.archive_session, args.session_dir)
            else:
                unarchive_session(args.unarchive_session, args.session_dir)
        except SessionError as error:
            sys.exit(f"pcode: {error}")
        return
    if args.completions:
        from pcode.completion import install_hint, render

        print(render(parser, args.completions), end="")
        print(f"# Install: {install_hint(args.completions)}")
        return
    args.command = None
    if args.resume is not None:
        from pcode.session_ids import is_session_selector

        if not is_session_selector(args.resume):
            # SESSION is optional, so argparse would otherwise swallow the first
            # word of `pcode -c fix the bug`. Anything unlike an ID is prompt text.
            args.prompt.insert(0, args.resume)
            args.resume = "latest"
    if args.prompt and args.prompt[0] == "config":
        args.command = "config"
        args.arguments = args.prompt[1:]
    args.prompt = " ".join(args.prompt).strip() or None
    if (args.profile_cpu or args.profile_memory) and args.profile is None:
        parser.error("--profile-cpu and --profile-memory require --profile")
    if args.profile is not None and args.no_profile:
        parser.error("--profile and --no-profile are mutually exclusive")
    if args.worktree and args.no_worktree:
        parser.error("--worktree and --no-worktree are mutually exclusive")
    if args.sandbox and args.no_sandbox:
        parser.error("--sandbox and --no-sandbox are mutually exclusive")
    with ExitStack() as stack:
        capture = _profile_capture(args)
        if capture is not None:
            from pcode.profiling import profile_session, prune_captures

            directory, cpu, memory = capture
            try:
                stack.enter_context(profile_session(directory, cpu=cpu, memory=memory))
            except (OSError, ValueError) as error:
                parser.error(
                    f"Cannot start profile ({type(error).__name__}); use a new writable DIR"
                )
            # Only automatic captures are pruned, and only once this one exists,
            # so retention counts the directory the session is writing to.
            if not isinstance(args.profile, Path):
                prune_captures()
        _run_cli(args, parser)


class _VersionAction(argparse.Action):
    """`--version`, looked up only when asked: reading package metadata costs
    every start ~10 ms (`importlib.metadata` and the scan for `pcode`)."""

    def __init__(self, option_strings, dest, **kwargs):
        kwargs.setdefault("help", "show program's version number and exit")
        super().__init__(option_strings, dest, nargs=0, default=argparse.SUPPRESS, **kwargs)

    def __call__(self, parser, namespace, values, option_string=None):
        from importlib.metadata import version

        print(f"pcode {version('pcode')}")
        parser.exit()


def _select_project_root(argv: list[str]) -> None:
    """Point preferences at `-C DIR` (else the cwd) ahead of full argument parsing."""
    from pcode.preferences import set_project_root

    try:
        root = Path.cwd()
    except OSError:  # started in a directory that has since been deleted
        root = Path.home()
    for index, arg in enumerate(argv):
        if arg in ("-C", "--workspace") and index + 1 < len(argv):
            root = Path(argv[index + 1])
        elif arg.startswith("--workspace="):
            root = Path(arg.partition("=")[2])
        elif arg.startswith("-C") and len(arg) > 2 and not arg.startswith("--"):
            root = Path(arg[2:])
    set_project_root(root if root.is_dir() else Path.cwd())


def _enter_worktree(
    workspace: Path,
    requested,
    *,
    always: bool = False,
    base: str | None = None,
    owner: str | None = None,
) -> tuple[Path, str | None]:
    """Create the session's worktree when asked to, returning (workspace, session id).

    `requested` is None (use the `worktree` setting), True (unnamed), or a
    name. Session worktrees are named `pcode-<name>` so `git worktree list`
    and `git branch` show which ones pcode made; unnamed ones use the session
    ID's prefix, so `pcode -c <prefix>` finds the session. Already inside a
    linked worktree, the workspace is left alone rather than nested; so it is
    when only the setting asks and there is no git, or no commit to start from.
    `always` (a remote host) makes one regardless, and fails outside git;
    `base` is the commit or branch it starts from, else the mainline.
    The worktree is claimed for `owner`, an existing session moving in, or
    else the new session ID returned, so only that session tidies it away.
    """
    from uuid import uuid4

    from pcode import worktree

    if requested is None and load_preferences().get("worktree", "off") != "on":
        return workspace, None
    if worktree.main_checkout(workspace) is None:
        if requested is None and not always:
            return workspace, None
        raise worktree.WorktreeError(
            f"--worktree needs a git repository; {workspace} is not in one."
        )
    if worktree.is_linked(workspace) and not always:
        return workspace, None
    if requested is None and not always and not worktree.can_branch(workspace):
        print(
            f"worktree: {workspace} has no commits yet, so this session works in the folder itself",
            file=sys.stderr,
        )
        return workspace, None
    identity = str(uuid4())
    name = requested if isinstance(requested, str) else identity[:8]
    created = worktree.create(workspace, SESSION_WORKTREE_PREFIX + name, base)
    try:
        # Unclaimed it would fall back to the older rules, where any process
        # leaving it clean may remove it; better to fail as setup does.
        worktree.claim(created, owner or identity)
        worktree.run_setup(created, stream=sys.stderr)
    except worktree.WorktreeError, OSError:
        worktree.remove(created, force=True)
        raise
    print(f"worktree: {created.path} (branch {created.branch})", file=sys.stderr)
    if created.note:
        print(f"worktree: {created.note}", file=sys.stderr)
    # A new worktree is when leftovers of crashed or killed sessions get noticed.
    worktree.sweep_soon(created.main)
    return created.path, identity


def _leave_worktree_on_exit(app, ask=input, stream=None, owner: str | None = None) -> None:
    """`leave_worktree` for the process exit: notes go to stderr, and a deleted
    session is dropped from the runtime so nothing writes to it afterwards.
    `owner` is the session ID a worktree was made for, should none be saved."""
    stream = stream or sys.stderr
    session = getattr(app.runtime, "session", None)
    deleted = leave_worktree(
        app.workspace,
        session,
        ask=ask,
        notify=lambda text: print(text, file=stream),
        owner=owner,
        session_dir=app.session_dir,
    )
    if deleted:
        app.runtime.session = None


async def _stopping_provider_processes(main):
    """Run `main`, then stop the `claude:` and `antigravity:` processes this loop started.

    Both modules import the provider stack (a second or more), so they are
    looked up only afterwards, and only if something loaded them: importing
    them first held back the editor's first frame, and a module never
    imported has started no processes to stop.
    """
    try:
        return await main
    finally:
        pool = sys.modules.get("pcode.claude_sdk.session_pool")
        antigravity = sys.modules.get("pcode.antigravity")
        try:
            if pool is not None:
                await pool.shutdown()
        finally:
            if antigravity is not None:
                await antigravity.shutdown()


# Said where a fork made mid-turn hands that turn's prompt back.
FORK_DRAFT_NOTE = (
    "the prompt it was still answering is in the editor: edit it, pick another model, "
    "or send it as is (/tree keeps that turn's steps so far)"
)


def forked_note(saved) -> str:
    """Say where a copied session came from, and that the two share a workspace."""
    note = f"Continuing a copy of session {saved.forked_from}"
    note += "." if saved.fork_requested else ", which is open in another process."
    active = saved.tree.nodes.get(saved.tree.active) if saved.tree.active else None
    if getattr(saved, "fork_draft", ""):
        note += f" {FORK_DRAFT_NOTE[0].upper()}{FORK_DRAFT_NOTE[1:]}."
    elif active is not None and active.status == "interrupted":
        note += " Its running turn was copied up to its last safe step; /continue carries it on."
    return note + f" Both sessions work in {saved.info.workspace}."


def _resumed_workspace(info, requested: Path | None) -> Path:
    """Where a resumed session runs: back in its own directory, not the caller's.

    Another worktree of the same repository is fine: the session goes back to
    its own directory. Another repository is refused. In-process and hosted
    resumes both come here; a host started in the caller's directory instead
    can be left in another session's worktree, which that session removes.
    """
    from pcode.sessions import SessionError

    if requested and str(requested.resolve()) != info.workspace:
        from pcode.worktree import repo_scope

        if repo_scope(requested) != session_scope(info):
            raise SessionError(
                "Workspace differs from the saved session; refusing cross-repo resume."
            )
    return _resume_workspace(info, requested)


def _resume_workspace(info, requested: Path | None) -> Path:
    """Where to continue a session whose own workspace may have been deleted.

    A session worktree is removed from outside the session that owns it -- a
    merge from a sibling session, `/worktree clean`, `git worktree prune` --
    and the conversation is still worth resuming afterwards. Prefer an explicit
    `-C DIR`, already checked to be the same repository, then the checkout the
    worktree was made from. Refusing outright would strand the session on a
    path nothing can recreate. A deleted session worktree is recreated first,
    once any removal still under way is done; while one is, this refuses rather
    than put the session in the shared checkout.
    """
    from pcode.project_missing import ProjectMissing
    from pcode.session_paths import workspace_present
    from pcode.sessions import SessionError
    from pcode.worktree import main_checkout
    from pcode.worktree_recovery import restore

    workspace = Path(info.workspace)
    # An explicit `-C DIR` elsewhere is where the user asked to continue.
    # Asked even when it exists: it may be on its way out (see `wait_for_removal`).
    if requested is None or requested.resolve() == workspace or workspace_present(workspace):
        owners = (info.id, info.forked_from or "")
        restore(workspace, owners, sys.stderr)
    if workspace_present(workspace):
        return workspace
    for candidate in (requested, Path(info.project) if info.project else None):
        if candidate is not None and candidate.is_dir():
            print(
                f"workspace: {workspace} no longer exists; continuing in {candidate}",
                file=sys.stderr,
            )
            return candidate
    message = (
        f"The session's workspace {workspace} no longer exists, and neither does its "
        f"project checkout. Continue it elsewhere with `pcode -C DIR --continue {info.id}`."
    )
    if not info.project:
        # Recreated inside a live repository, a plain folder would take the edits
        # while git commands there hit that repository's own checkout.
        parent = next(path for path in workspace.parents if path.is_dir())
        if main_checkout(parent) is not None:
            raise SessionError(message)
    raise ProjectMissing(message, Path(info.project) if info.project else workspace)


def _kill_hosts(which: str, entries: list, code: str) -> None:
    """`--kill-hosts all|stale|idle`, reporting each host as it stops.

    `idle` is for the hosts forgotten terminal tabs keep alive: an attached
    terminal stops a host from stopping itself. Each host checks for itself
    that nothing but its terminals would be lost, then stops exactly as it
    would once idle, so its worktree and an unread reply are kept the same way.
    """
    from pcode.remote import HostError, stop_entry, stop_if_idle
    from pcode.rpc import RemoteError

    chosen = [
        entry
        for entry in entries
        if which in ("all", "idle") or (which == "stale" and entry.stale(code))
    ]

    async def stop(entry) -> None:
        try:
            if which == "idle" and entry.state != "idle":
                # Running a turn, or starting, says so in its entry; the host checks the rest.
                busy = "it is starting up" if entry.state == "starting" else "a turn is running"
            elif which == "idle":
                busy = await stop_if_idle(entry)
            elif not await stop_entry(entry):
                raise HostError("it was told to stop but is still running after 30 s")
            else:
                busy = ""
        except (OSError, ValueError, HostError, RemoteError) as error:
            # Usually gone since it was listed (stopped itself, or crashed).
            print(f"Could not stop {entry.id}: {error}", file=sys.stderr, flush=True)
            return
        if busy:
            print(f"Skipped {entry.id}  {entry.label()}: {busy}", flush=True)
        else:
            print(f"Stopped {entry.id}  {entry.label()}", flush=True)

    async def stop_all() -> None:
        # All at once: each may take up to 30 s to tear down, which one after
        # another looked like a hang with a dozen hosts.
        await asyncio.gather(*(stop(entry) for entry in chosen))

    if chosen:
        print(f"Stopping {len(chosen)} session host(s)…", file=sys.stderr, flush=True)
        asyncio.run(stop_all())
    else:
        print("No stale session hosts." if which == "stale" else "No session hosts are running.")


def _restart_hosts(which: str, entries: list, code: str) -> None:
    """`--restart-hosts stale|all`, reporting each host as it restarts or why it did not."""
    from pcode.remote import restart_and_report

    chosen = [entry for entry in entries if which == "all" or entry.stale(code)]
    for entry in chosen:
        # A busy host restarts too, continuing its turn, as `/restart all` does.
        line, failed = asyncio.run(restart_and_report(entry, interrupt=True))
        print(line, file=sys.stderr if failed else sys.stdout)
    if not chosen:
        print("No stale session hosts." if which == "stale" else "No session hosts are running.")


def _pick_host(selector: str, workspace: Path):
    """`--attach [HOST]`: by prefix, else the latest in this repository, else the latest."""
    from pcode.host_protocol import find_host, list_hosts
    from pcode.worktree import repo_scope

    if selector:
        return find_host(selector)
    entries = list_hosts()
    if not entries:
        raise LookupError("No session hosts are running; start one with pcode.")
    scope = repo_scope(workspace)
    here = [entry for entry in entries if repo_scope(Path(entry.workspace)) == scope]
    return (here or entries)[0]


def _running_host(
    selector: str,
    session_dir: Path | None,
    workspace: Path,
    *,
    include_conductor: bool = False,
):
    """The host already running this session, if any.

    Continuing a session that is open elsewhere makes a copy of it, which is
    right for one open in another terminal's own process, but a host exists to
    be attached to: going there keeps one conversation instead of two.
    """
    from pcode.host_protocol import list_hosts

    hosts = list_hosts(include_conductor=include_conductor)
    # A full ID, as an app pane passes, names its host outright (in the default
    # store; another `--session-dir` resolves it there first).
    running = next((entry for entry in hosts if entry.session_id == selector), None)
    if running is not None and session_dir is None:
        return running
    from pcode.sessions import SessionError, resolve_session

    try:
        identity = resolve_session(selector, session_dir, workspace).name
    except SessionError:
        return None  # The usual resume path reports it.
    return next((entry for entry in hosts if entry.session_id == identity), None)


def _run_hosted(args: argparse.Namespace) -> None:
    """Run this terminal against a session host: a new one, or one already running.

    The host is started from here so it inherits this terminal's environment;
    the terminal then only renders it. Trust is asked here too, since the host
    has nobody to ask. The host makes the worktree, as the process that works in it.
    """
    from pcode.remote import HostLaunch, app_host_id, spawn_host

    entry = None
    if args.attach is not None:
        try:
            entry = _pick_host(args.attach, args.workspace or Path.cwd())
        except LookupError:
            # `--continue` routed to a host that vanished before we picked it:
            # fall through to spawning a fresh host for `args.resume`.
            if not args.resume:
                raise
            args.attach = None
    if entry is not None:
        from pcode.preferences import set_project_root
        from pcode.profiles import apply_profile_env

        fallback_resume = entry.session_id if args.resume and entry.session_id else None
        launch = HostLaunch.running(entry, resume=fallback_resume)
        model, workspace = entry.model, Path(entry.workspace)
        set_project_root(workspace)
        apply_profile_env(workspace)
    else:
        from pcode.preferences import rejected_project_keys, set_project_root
        from pcode.profiles import apply_profile_env
        from pcode.project_trust import prompt_trust
        from pcode.sessions import SessionError, read_info, resolve_session

        workspace = (args.workspace or Path.cwd()).resolve()
        resume, saved_model = None, None
        if args.resume:
            # One already running in a host was routed to --attach by the caller,
            # unless --fork asked for a copy of it.
            path = resolve_session(args.resume, args.session_dir, workspace)
            info = read_info(path)
            workspace = _resumed_workspace(info, args.workspace).resolve()
            resume, saved_model = path.name, info.model
        if not workspace.is_dir():
            raise SessionError(f"Workspace {workspace} is not an existing directory.")
        set_project_root(workspace)
        apply_profile_env(workspace)
        if rejected := rejected_project_keys():
            print(
                f"pcode: ignoring user-only settings in .pcode/preferences.json: "
                f"{', '.join(rejected)} (set them with `pcode config set`)",
                file=sys.stderr,
            )
        prompt_trust(workspace, ask=ask)
        claimed_task = None
        task_store = None
        worktree_arg = args.worktree
        if args.task:
            from pcode import worktree as _wt
            from pcode.tasks import TaskStore

            task_store = TaskStore(workspace)
            claimed_task = task_store.claim(args.task)
            if not args.prompt:
                args.prompt = claimed_task.prompt_text()
            if not args.model and claimed_task.model:
                args.model = claimed_task.model
            if worktree_arg is None and not args.no_worktree and _wt.can_branch(workspace):
                worktree_arg = True
        from pcode.preferences import default_startup_model

        model = saved_model or args.model or default_startup_model(load_preferences())
        try:
            spawn_kwargs = {
                "identity": app_host_id(),
                "model": model,
                "workspace": workspace,
                "resume": resume,
                "session_dir": args.session_dir,
                "no_save": args.no_save,
                "worktree": worktree_arg,
                "no_worktree": args.no_worktree,
                "comparison": args.comparison,
                "sandbox": True if args.sandbox else (False if args.no_sandbox else None),
                "fork": args.fork,
                "fork_turn": args.fork_turn,
                "fork_keep_turn": args.fork_keep_turn or bool(args.prompt),
            }
            if claimed_task is not None:
                spawn_kwargs["task_id"] = claimed_task.id
            identity, process, log = spawn_host(**spawn_kwargs)
        except BaseException:
            if task_store is not None and claimed_task is not None:
                task_store.release_claim(claimed_task.id)
            raise
        if task_store is not None and claimed_task is not None:
            task_store.update_claim(claimed_task.id, owner_pid=process.pid, host_id=identity)
        launch = HostLaunch(identity, process, log)
    app = PreviewApp(
        theme=args.theme,
        model=model,
        workspace=workspace,
        session_dir=args.session_dir,
        resume=bool(args.resume),
        initial_prompt=args.prompt,
        host=launch,
    )
    try:
        app.run()
    finally:
        if app.hosted:
            app.runtime.close()
    if app.hosted:
        _leave_host(app)


def _print_hosted(args: argparse.Namespace, parser: argparse.ArgumentParser) -> None:
    """`--attach --print`: one message or command for a running host, without the editor."""
    from pcode.remote import HostError
    from pcode.remote_print import print_to_host
    from pcode.rpc import RemoteError

    try:
        entry = _pick_host(args.attach, args.workspace or Path.cwd())
    except LookupError as error:
        parser.exit(2, f"{error}\n")
    # Stdout carries the reply alone, as for a local --print.
    app = PreviewApp(theme=args.theme, console=Console(stderr=True))
    try:
        ok = asyncio.run(
            print_to_host(entry, args.prompt, transcript=app.transcript, present=app.present_events)
        )
    except KeyboardInterrupt:
        parser.exit(130)  # It has said what it left running.
    # ValueError: a malformed line from the host (OSError covers timeouts and resets).
    except (HostError, RemoteError, OSError, ValueError) as error:
        parser.exit(2, error_message(error) + "\n")
    if not ok:
        parser.exit(1)


def _email(args: argparse.Namespace, parser: argparse.ArgumentParser) -> None:
    """`--email-setup` and `--email-listen` (`pcode.email_remote`)."""
    from pcode.email_remote import cli
    from pcode.email_remote.mailbox import SetupError

    if args.email_setup is not None and args.email_listen:
        parser.error("--email-setup and --email-listen are separate steps")
    if args.prompt or args.print or args.attach is not None or args.resume:
        parser.error("--email-listen and --email-setup take no prompt or session options")
    try:
        if args.email_setup is not None:
            status = cli.setup(args.email_setup or None)
        else:
            status = cli.listen(args.workspace or Path.cwd(), ttl=args.email_ttl, model=args.model)
    except (SetupError, ValueError, OSError) as error:
        parser.exit(2, f"pcode: {error_message(error)}\n")
    except KeyboardInterrupt:
        parser.exit(130)
    sys.exit(status)


def _leave_host(app) -> None:
    """A terminal on a host exits: a host left running tidies its own worktree."""
    app.runtime.close()
    if app.connection.tidies_worktree:
        _tidy_stopped_host(app)


def _tidy_stopped_host(app) -> None:
    """After `/stop`: the host kept its worktree so this terminal can ask, as a local exit does."""
    from pcode.remote import wait_for_exit_sync
    from pcode.sessions import SavedSession, SessionError

    runtime = app.runtime
    wait_for_exit_sync(runtime.pid)
    saved = None
    if runtime.session_id:
        try:
            saved = SavedSession.open(runtime.session_id, app.session_dir)
        except SessionError:
            saved = None  # Open elsewhere again, or gone: leave the session to them.
    try:
        leave_worktree(
            app.workspace,
            saved,
            ask=ask,
            notify=lambda text: print(text, file=sys.stderr),
            owner=runtime.session_id or None,
            session_dir=app.session_dir,
        )
    finally:
        if saved is not None:
            saved.close()


def _run_cli(args: argparse.Namespace, parser: argparse.ArgumentParser) -> None:
    if args.command == "config":
        from pcode.profiles import apply_profile_env

        apply_profile_env(args.workspace or Path.cwd())
        try:
            print(configure(args.arguments))
        except (OSError, ValueError) as error:
            parser.exit(2, f"{error}\n")
        return
    if args.email_setup is not None or args.email_listen:
        _email(args, parser)
        return
    if args.launch:
        refused = (
            args.prompt,
            args.print,
            args.resume,
            args.workspace,
            args.attach is not None,
            args.fork,
            args.sessions,
            args.theme_preview,
            args.hosts,
            args.json,
            args.kill_hosts,
            args.restart_hosts,
            args.profile is not None,
            args.profile_cpu,
            args.profile_memory,
        )
        if any(refused):
            parser.error(
                "--launch picks the workspace and session itself; it only takes "
                "--model, --theme, --host/--no-host, --worktree/--no-worktree, "
                "--no-save and --session-dir"
            )
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            parser.error("--launch needs a terminal")
        from pcode.launch import launch

        # Passed on to the pcode it starts: `always` to any session, `fresh`
        # only to a new one (a continued session keeps its model and workspace).
        always, fresh = [], []
        if args.session_dir:
            always += ["--session-dir", str(args.session_dir.resolve())]
        if args.host is not None:
            always.append("--host" if args.host else "--no-host")
        # Only an explicit --theme: its default is this directory's preference,
        # and the chosen project's own preference should win over that.
        if any(arg == "--theme" or arg.startswith("--theme=") for arg in sys.argv[1:]):
            always += ["--theme", args.theme]
        if args.model:
            fresh += ["--model", args.model]
        if args.worktree:
            fresh.append("--worktree" if args.worktree is True else f"--worktree={args.worktree}")
        if args.no_worktree:
            fresh.append("--no-worktree")
        if args.sandbox:
            fresh.append("--sandbox")
        if args.no_sandbox:
            fresh.append("--no-sandbox")
        if args.no_save:
            fresh.append("--no-save")
        sys.exit(launch(args.launch, args.session_dir, always=always, fresh=fresh))
    if args.resume and (args.no_save or args.theme_preview):
        parser.error("--continue cannot be combined with --no-save or --theme-preview")
    if args.fork and not args.resume:
        parser.error("--fork needs --continue")
    if args.fork_turn and not args.fork:
        parser.error("--fork-turn needs --fork")
    if args.fork_keep_turn and not args.fork:
        parser.error("--fork-keep-turn needs --fork")
    if args.fork and args.attach is not None:
        parser.error("--fork cannot be combined with --attach")
    if args.task and (
        args.resume
        or args.fork
        or args.attach is not None
        or args.no_save
        or args.theme_preview
        or args.sessions
    ):
        parser.error(
            "--task cannot be combined with --continue, --fork, --attach, "
            "--no-save, --theme-preview, or --sessions"
        )
    if args.spawn_only is not None:
        from pcode.app_spawn import spawn_only

        sys.exit(spawn_only(args))
    if args.archived and not args.sessions:
        parser.error("--archived applies to --sessions")
    if args.json and not args.hosts:
        parser.error("--json applies to --hosts")
    if args.print:
        if args.theme_preview or args.sessions:
            parser.error("--print cannot be combined with --theme-preview or --sessions")
        if args.prompt is None and not args.task:
            if sys.stdin.isatty():
                parser.error("--print needs a PROMPT argument or text on stdin")
            args.prompt = sys.stdin.read()
        if args.prompt is not None and not args.prompt.strip() and not args.task:
            parser.error("--print needs a non-empty prompt")
    if args.sessions:
        from pcode.sessions import list_sessions

        console = Transcript(Console(), args.theme)
        records = list_sessions(args.session_dir, include_archived=args.archived)
        if args.archived:
            records = [info for info in records if info.archived_at]
        if not records:
            console.note("No archived sessions." if args.archived else "No saved sessions.")
        # Rows are plain so the listing can be piped; only the summary is a note.
        for info in records:
            status = f"{info.status} (archived)" if info.archived_at else info.status
            line = f"{info.id}  {status}  {info.model}  {info.workspace}"
            console.print(Text(line))
        return
    if args.theme_preview:
        # --theme-preview never constructs a provider, even when -m is also supplied.
        app = PreviewApp(theme=args.theme)
        app.transcript.welcome()
        # There is no mutable panel in the non-interactive sample.
        app.transcript.events(app.preview.demo(), show_tools=True)
        app.transcript.syntax_gallery()
        return
    if args.hosts or args.kill_hosts or args.restart_hosts:
        from pcode.host_protocol import code_fingerprint, list_hosts
        from pcode.host_ui import host_row, ordered

        code = code_fingerprint()
        entries = ordered(list_hosts())
        if args.kill_hosts:
            _kill_hosts(args.kill_hosts, entries, code)
            return
        if args.restart_hosts:
            _restart_hosts(args.restart_hosts, entries, code)
            return
        if args.json:
            import json

            # A contract for external callers that parse this JSON: add keys, never rename.
            keys = ("id", "session_id", "state", "workspace", "title", "last_prompt", "attached")
            print(json.dumps([{key: getattr(entry, key) for key in keys} for entry in entries]))
            return
        for entry in entries:
            print(f"{entry.id}  {host_row(entry, None, code=code).strip()}")
        if not entries:
            print("No session hosts are running.")
        return
    if (
        args.attach
        and not args.resume
        and (stopped := stopped_session(args.attach, args.session_dir))
    ):
        # Its host stopped once idle; the conversation carries on as --continue would.
        args.attach, args.resume = None, stopped
    if args.print and args.attach is not None:
        _print_hosted(args, parser)
        return
    # A session runs in a background host when asked (--host, session_host on);
    # the canned preview (no model) has nothing to host and stays in-process.
    launch_workspace = args.workspace or Path.cwd()
    launch_prefs = load_preferences(workspace=launch_workspace)
    has_model = bool(
        args.model or args.resume or launch_prefs.get("model") or launch_prefs.get("team")
    )
    hosted = (
        args.attach is not None
        or (args.host is True and has_model)
        or (
            args.host is None
            and has_model
            and load_preferences().get("session_host", SETTINGS["session_host"].default) == "on"
        )
    )
    if args.resume and not args.fork and args.attach is None and not args.print:
        running = _running_host(args.resume, args.session_dir, args.workspace or Path.cwd())
        if running is not None:
            print(
                f"pcode: session {running.session_id[:8]} is running in background host "
                f"{running.id}; attaching to it.",
                file=sys.stderr,
            )
            args.attach, hosted = running.id, True
    if hosted and not args.print and not args.theme_preview:
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            parser.error("attaching to a session host needs a terminal")
        try:
            _run_hosted(args)
        except (LookupError, OSError, ValueError) as error:
            parser.exit(2, error_message(error) + "\n")
        return
    if not args.print and (not sys.stdin.isatty() or not sys.stdout.isatty()):
        parser.error("interactive mode needs a terminal; use --print PROMPT to answer without one")
    saved = None
    app = None
    try:
        if args.resume:
            from pcode.sessions import SavedSession, SessionError

            saved = SavedSession.open(
                args.resume,
                args.session_dir,
                args.workspace or Path.cwd(),
                fork_if_open=True,
                fork=args.fork,
                fork_turn=args.fork_turn,
                fork_keep_turn=args.fork_keep_turn or bool(args.prompt),
            )
            try:
                if args.model and args.model != saved.info.model:
                    raise SessionError(
                        "Cannot change models when resuming; start a new session instead."
                    )
                args.workspace = _resumed_workspace(saved.info, args.workspace)
            except BaseException:
                saved.abandon()
                saved = None  # Already closed; the `finally` below must not close it again.
                raise
            args.model = saved.info.model
        workspace = args.workspace or Path.cwd()
        if args.sandbox:
            from pcode import sandbox

            sandbox.set_session_enabled(True)
        elif args.no_sandbox:
            from pcode import sandbox

            sandbox.set_session_enabled(False)
        if not workspace.is_dir():
            from pcode.sessions import SessionError

            raise SessionError(f"Workspace {workspace} is not an existing directory.")
        from pcode.preferences import rejected_project_keys, set_project_root
        from pcode.profiles import apply_profile_env

        set_project_root(workspace)
        apply_profile_env(workspace)
        from pcode.preferences import default_startup_model

        # A task's own model beats the saved default, so that fallback waits for the claim.
        if not args.resume and not args.model and not args.task:
            args.model = default_startup_model(load_preferences())
        if rejected := rejected_project_keys():
            print(
                f"pcode: ignoring user-only settings in .pcode/preferences.json: "
                f"{', '.join(rejected)} (set them with `pcode config set`)",
                file=sys.stderr,
            )
        from pcode.project_trust import prompt_trust

        # Before the worktree, whose setup script is one of the things being
        # trusted. --print has no one to ask, so untrusted code is skipped.
        prompt_trust(workspace, ask=None if args.print else ask)
        claimed_task = None
        task_store = None
        worktree_arg = args.worktree
        if args.task:
            from pcode import worktree as _wt
            from pcode.tasks import TaskStore

            task_store = TaskStore(workspace)
            claimed_task = task_store.claim(args.task)
            if not args.prompt:
                args.prompt = claimed_task.prompt_text()
            if not args.model:
                args.model = claimed_task.model or default_startup_model(load_preferences())
            if worktree_arg is None and not args.no_worktree and _wt.can_branch(workspace):
                worktree_arg = True
        session_id = None
        try:
            if not args.resume and not args.no_worktree and not args.theme_preview:
                workspace, session_id = _enter_worktree(workspace, worktree_arg)
            app = PreviewApp(
                theme=args.theme,
                model=args.model,
                workspace=workspace,
                saved_session=saved,
                save=not args.no_save,
                session_dir=args.session_dir,
                resume=bool(args.resume),
                initial_prompt=args.prompt,
                session_id=session_id,
                task_id=claimed_task.id if claimed_task is not None else None,
                session_effort=claimed_task.effort if claimed_task is not None else None,
                # Keep stdout for the reply alone when printing.
                console=Console(stderr=True) if args.print else None,
            )
            if args.print:
                ok = app.run_print(args.prompt)
                _leave_worktree_on_exit(app, ask=None, owner=session_id)
                if not ok:
                    parser.exit(1)
            else:
                app.run()
                # `is True`: tests stand a Mock in for the app, which answers every attribute.
                if app.connection.host_has_session is True:
                    # Moved to a host meanwhile (/detach, /attach): leave as a hosted terminal does.
                    _leave_host(app)
                else:
                    _leave_worktree_on_exit(app, owner=session_id)
        finally:
            if (
                task_store is not None
                and claimed_task is not None
                and (app is None or app.controller.task_id == claimed_task.id)
            ):
                task_store.release_claim(claimed_task.id)
    except Exception as error:
        parser.exit(2, error_message(error) + "\n")
    finally:
        if app is not None and app.model and hasattr(app.runtime, "close"):
            app.runtime.close()
        if saved is not None:
            # A copy made for a resume that never started is removed, not listed.
            saved.close() if app is not None else saved.abandon()


if __name__ == "__main__":
    main()
