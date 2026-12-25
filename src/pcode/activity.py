"""Live activity state shared by the headless host and the terminal renderer."""

from contextlib import contextmanager
from dataclasses import dataclass, field
from enum import Enum, auto
from time import monotonic, time
from typing import TYPE_CHECKING

from pcode.runtime import CommandOutput
from pcode.tool_panel import ToolCall, ToolHistory
from pcode.workers import Workers

if TYPE_CHECKING:
    from pcode.ui import _HeldStatus, _HeldThought

# Slash commands pcode runs itself, labelled the same whether queued or running.
SYSTEM_COMMAND_LABELS = {"/compact": "Compacting context"}
# A notice answers a keystroke, so it only has to outlast reading it once.
NOTICE_SECONDS = 5.0
# Default for `tool_max_lines`: the turn's latest calls listed above the
# status row, so parallel calls each show and a finished one lingers.
TOOL_ROWS = 3
# Default for `tool_linger_seconds`: a finished call's row clears after this,
# so a long wait on the model does not keep showing stale calls.
TOOL_LINGER_SECONDS = 10


@dataclass(eq=False)
class Wait:
    """Something this terminal is waiting on, and since when."""

    label: str
    started: float = field(default_factory=monotonic)


class BusySource(Enum):
    """Who makes the session shown read as busy. Each answers for itself alone."""

    # The session: its controller here (`SessionController.refresh_busy`), or what
    # its host last said.
    SESSION = auto()
    # This terminal sent the host work the host has not answered for yet.
    SENT = auto()
    # Typed here while no host can take it (`SessionConnection`).
    TYPED = auto()


@dataclass
class ActivityState:
    # The activity panel: the newest thought, the turn's latest tool calls,
    # the task list and a running command's output, shown and hidden together
    # (Ctrl+O). The status row is not part of it: it says the turn is running
    # whatever the panel shows. Each part has its own switch as well
    # (`show_tasks`, `/show-thinking`, `/show-commands`).
    show_activity: bool = True
    # The task list's own switch, inside the panel.
    show_tasks: bool = True
    # Hide the task list again as soon as a turn ends, without forgetting that the
    # user wants it shown while the model works.
    autohide_tasks: bool = False
    # Draw the task list as a section of the editor box instead of its own box.
    attach_tasks: bool = True
    # Draw the thought in the editor box, under its status row, instead of
    # above the box with the tool rows (see `PromptLayout.band_rows`).
    attach_activity: bool = True
    # The `task_style` setting: `status` shades task text by status, `icons`
    # gives it one weight, colours only the icon, and pads rows off the frame.
    task_style: str = "status"
    # The `frame_style` setting: `borders` draws box lines, `shaded` paints the
    # boxes in shades of the terminal's background instead (see `frame_shade`).
    frame_style: str = "borders"
    # The `tool_glyphs` setting: `auto`, `on` or `off` (see `tool_glyphs_on`).
    tool_glyphs: str = "auto"
    # The `tool_max_lines` setting: the most tool rows in the activity panel.
    tool_max_rows: int = TOOL_ROWS
    # The `tool_linger_seconds` setting: how long a finished call keeps its
    # tool row; 0 keeps it until newer calls push it out.
    tool_linger_seconds: int = TOOL_LINGER_SECONDS
    # `/expand-command`: the call the status row is on shows its whole command
    # over several tool rows instead of a one-line preview.
    expand_command: bool = False
    # Cap on the editor box, the panel in it included, plus any detached task
    # box: whole rows, or a share of the screen below 1 (0.5 is half). None
    # keeps the default layout.
    tasks_max_height: float | None = None
    tasks_autohidden: bool = False
    # Hide the panel in a pane shorter or narrower than these (0 never hides),
    # so one preference suits a full screen and a split alike. Each terminal
    # measures its own pane: see `fit_screen`.
    tasks_min_rows: int = 0
    tasks_min_columns: int = 0
    screen_small: bool = False
    # Ctrl+O showed the panel in a small pane; dropped when the pane crosses
    # the threshold, so the next split or unsplit decides afresh.
    tasks_unhidden: bool = False
    # Inline shortcut hints, such as the key that hides the task list.
    show_hints: bool = True
    # Where the model's thinking shows: `off`, `activity-panel` (its own rows
    # in the activity panel), or `scrollback`. See THINKING_MODES.
    thinking_mode: str = "activity-panel"
    # Whether Ctrl+C stops something. Only `set_busy` assigns it.
    busy: bool = False
    _busy_from: set[BusySource] = field(default_factory=set, init=False, repr=False, compare=False)
    status: str = ""
    queued: int = 0
    queued_prompts: list[str] = field(default_factory=list)
    queued_modes: list[str] = field(default_factory=list)
    prompt: str = ""
    prompt_state: str = ""
    # When the running (or last) prompt started, in epoch seconds, so an app that
    # attaches mid-turn still counts from the prompt.
    prompt_started: float = 0.0
    # How the conversation's last model turn ended (`done`, `cancelled`,
    # `failed`), for the editor box's title. Unlike `prompt_state`, a `!command`,
    # `/compact` or slow slash command never touches it, and a switch of
    # conversation clears it.
    turn_outcome: str = ""
    # When `turn_outcome == "failed"` because provider credentials need
    # reauthentication, the `/login` target (e.g. `"google-cloud"`).
    failed_auth_provider: str = ""
    # True while a `!command` typed at the prompt is running.
    user_command: bool = False
    # "user" echoes what was typed; "system" marks work pcode runs on its own
    # behalf (compaction, for example) so it never reads as part of the prompt.
    prompt_kind: str = "user"
    prompt_detail: str = ""
    plan: list[dict] = field(default_factory=list)
    plan_preview: list[dict] | None = None
    tools: ToolHistory = field(default_factory=ToolHistory)
    workers: Workers = field(default_factory=Workers)
    command_outputs: dict[str, CommandOutput] = field(default_factory=dict)
    edit_previews: dict = field(default_factory=dict)
    notice: str = ""
    notice_expires: float = 0.0
    # The footer's note of this turn's latest prompt-cache drop, e.g.
    # `cache miss 0/166k`; the full notice is only in the session journal.
    cache_note: str = ""
    # All running shell jobs, including those a tool is waiting on. The footer
    # shows the count; `/jobs` holds the details. Updated by the job watcher.
    job_count: int = 0
    # A job whose output tail is pinned into the command preview by `/jobs watch`.
    watched_job: str = ""
    # The session's side-question records (`Asides.items`, shared, not copied):
    # the running ones get a spinner row below the prompt's.
    asides: list = field(default_factory=list)
    # The /btw thread open in the drawer (`pcode.btw_view`), which the editor
    # then sends to; None while none is.
    # This terminal's own, never synced from the host.
    btw_thread: str | None = None
    # The thread last shown, which Ctrl+Q brings back from the conversation.
    btw_last: str | None = None
    # What this terminal is waiting on (the session host starting, a command
    # it has not finished): its own state, never synced from the host.
    waits: list[Wait] = field(default_factory=list)
    # The tail of the newest thinking block, for the thinking row. Derived
    # from the events this terminal renders, never synced from the host.
    thought: str = ""
    # No thinking block is open: the next delta (or whole block) starts one.
    thought_done: bool = True
    # The status row's phase clock: (phase, since, last drawn). Drawing state,
    # so it is never compared, copied into a repr, or synced from the host.
    _phase: tuple[str, float, float] = field(
        default=("", 0.0, 0.0), init=False, repr=False, compare=False
    )
    # The status line on screen while a hold keeps it. Drawing state like `_phase`.
    _held: _HeldStatus | None = field(default=None, init=False, repr=False, compare=False)
    # The thought on the thinking rows while a hold keeps it. Drawing state too.
    _held_thought: _HeldThought | None = field(default=None, init=False, repr=False, compare=False)
    # The turn's latest call on the tool row, kept there once it finishes.
    _last_call: ToolCall | None = field(default=None, init=False, repr=False, compare=False)
    # Startup animation state in the editor's top border: non-empty while
    # connecting or initializing, then a brief settle sweep once ready.
    startup_label: str = field(default="", init=False, repr=False, compare=False)
    startup_started: float = field(default=0.0, init=False, repr=False, compare=False)
    startup_done_at: float = field(default=0.0, init=False, repr=False, compare=False)
    startup_ok: bool = field(default=True, init=False, repr=False, compare=False)

    @property
    def show_thinking(self) -> bool:
        """Whether scrollback carries the model's thinking."""
        return self.thinking_mode == "scrollback"

    def set_busy(self, source: BusySource, busy: bool) -> None:
        """`source` has something under way, or no longer does: busy while any source has."""
        if busy:
            self._busy_from.add(source)
        else:
            self._busy_from.discard(source)
        self.busy = bool(self._busy_from)

    def _wait_changed(self) -> None:
        """Only terminals need a repaint when a wait starts or ends."""

    def begin_wait(self, label: str) -> Wait:
        """Start a wait that shows a spinner row once it outlasts the grace period."""
        wait = Wait(label)
        self.waits.append(wait)
        self._wait_changed()
        return wait

    def end_wait(self, wait: Wait) -> None:
        if wait in self.waits:
            self.waits.remove(wait)
            self._wait_changed()

    @contextmanager
    def waiting(self, label: str):
        wait = self.begin_wait(label)
        try:
            yield wait
        finally:
            self.end_wait(wait)

    def flash(self, text: str, seconds: float = NOTICE_SECONDS) -> None:
        """Replace the transient notice shown above the spinner.

        One slot, not a queue: the newest answer is the one being waited for,
        and stacking acknowledgements would push the editor down the screen.
        """
        self.notice = text
        self.notice_expires = monotonic() + seconds

    def forget_calls(self) -> None:
        """Empty the tool rows: a new turn never opens on the last one's calls.

        Its own step, since a terminal attached to a host learns of a new
        turn from `turn_started` alone; `start_prompt` runs only on the host.
        """
        self._last_call = None
        self.tools.turn_calls.clear()
        # Nor on its thought, held or not: the same prompt queued again keeps
        # the turn key the hold compares.
        self._held_thought = None

    def finish_prompt(self, state: str) -> None:
        """End the turn, auto-hiding the widget when that option is enabled."""
        self.prompt_state = state
        if self.autohide_tasks:
            self.tasks_autohidden = True

    def start_prompt(
        self, text: str, *, kind: str = "user", detail: str = "", steering: bool = False
    ) -> None:
        """Show a running row, tagged so system work never looks like typed input.

        `steering` joins the turn already running, so its clock keeps going.
        """
        self.tasks_autohidden = False
        self.thought, self.thought_done = "", True
        self._held = None  # A new turn never opens on the last one's line.
        self.forget_calls()
        self.prompt = text
        self.prompt_kind = kind
        self.prompt_detail = detail
        if not steering:
            self.prompt_started = time()  # Before the state, which shows the clock.
        self.prompt_state = "running"
        self.failed_auth_provider = ""
