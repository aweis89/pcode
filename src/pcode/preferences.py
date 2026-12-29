"""Non-secret, user-level defaults, separate from conversation storage."""

import json
import os
import re
import shlex
import shutil
import tempfile
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from functools import cached_property
from pathlib import Path
from typing import NamedTuple

from filelock import FileLock
from rich.cells import cell_len
from rich.spinner import SPINNERS as RICH_SPINNERS

from pcode.delta import LAYOUTS as DIFF_LAYOUTS
from pcode.kitty_spinner import SMOOTH_NAMES as SMOOTH_SPINNERS
from pcode.models import OWN_LOOP_PROVIDERS
from pcode.profiling import PROFILE_MODES
from pcode.transcript_log import CHAR_BUDGET

# `terminal` is not a Pygments style: it hands every color, code included, to
# the terminal's own ANSI palette, so pcode matches whatever scheme it runs in.
TERMINAL_SYNTAX = "terminal"


class _SyntaxThemes(Sequence[str]):
    """`terminal`, then every Pygments style installed, plugin packages' included.

    Listed on first use: finding plugin styles scans every installed package's
    entry points (~15 ms), which every start paid at import though only a
    menu, a gallery or an unknown name needs it. A built-in name is checked
    without the scan.
    """

    @cached_property
    def _names(self) -> tuple[str, ...]:
        from pygments.styles import get_all_styles

        return (TERMINAL_SYNTAX, *sorted(get_all_styles()))

    def __contains__(self, name: object) -> bool:
        from pygments.styles import STYLE_MAP

        return name == TERMINAL_SYNTAX or name in STYLE_MAP or name in self._names

    def __bool__(self) -> bool:
        return True  # `terminal` at least; without this, `bool()` lists them.

    def __getitem__(self, index):
        return self._names[index]

    def __len__(self) -> int:
        return len(self._names)

    def __repr__(self) -> str:
        return repr(self._names)


SYNTAX_THEMES: Sequence[str] = _SyntaxThemes()


def _steady_width(frames: list[str]) -> bool:
    """Whether every frame takes the same few cells, so the row never shifts.

    Emoji spinners are out: terminals disagree on their width, and the
    variation-selector ones (`arrow2`) measure one cell but draw two.
    """
    widths = {cell_len(frame) for frame in frames}
    return (
        len(widths) == 1
        and widths <= {1, 2, 3}
        and all(ord(char) < 0x1F000 and char != "\ufe0f" for frame in frames for char in frame)
    )


# Rich's named spinners that fit the status row, plus Kitty smooth spinner
# styles (`helix`, `gyro`, `octa`, `swept`, `dual`, `orbit`, `wave`, `comet`):
# `pcode config set spinner NAME`.
SPINNERS = tuple(
    sorted(
        {name for name, spec in RICH_SPINNERS.items() if _steady_width(spec["frames"])}
        | set(SMOOTH_SPINNERS)
    )
)

EFFORTS = ("low", "medium", "high", "xhigh", "default")
# `/show-thinking` and Ctrl+T, in cycling order.
THINKING_MODES = ("off", "activity-panel", "scrollback")
# `/show-commands` and Ctrl+G, in cycling order: nowhere, the live preview
# while a command runs, or that and its output mirrored into scrollback.
COMMAND_MODES = ("off", "activity-panel", "scrollback")
# Values a setting has been renamed from, still read from older preference
# files and accepted by `config set`: what a value means outlived its name.
RENAMED_VALUES = {
    "show_thinking": {"status-line": "activity-panel"},
    "show_commands": {"on": "scrollback"},
    "spinner": {"diamond": "octa"},
    "tool_spinner": {"diamond": "octa"},
}


def canonical(key: str, value):
    """`value` under its current name, for a setting whose values were renamed."""
    return RENAMED_VALUES.get(key, {}).get(value, value) if isinstance(value, str) else value


OPENAI_PROVIDERS = ("openai", "openai-chat", "openai-responses", "openai-codex")
# Routes that reach a Claude model and so take Anthropic's own effort setting.
ANTHROPIC_PROVIDERS = ("anthropic", "claude")
# Gemini routes. Both levels and readable thinking go through Pydantic AI's
# unified `thinking` setting, which fits a level to the ones each model accepts
# (Gemini 4 Neon: low to xhigh; Gemini 2.5: a token budget).
GOOGLE_PROVIDERS = ("google", "google-cloud")


@dataclass(frozen=True)
class Setting:
    default: str | None
    choices: tuple[str, ...] = ()
    positive_integer: bool = False
    # A count that may be zero, so it cannot reuse positive_integer's floor.
    whole_number: bool = False
    # An os.pathsep-separated list of directories; empty means "none".
    path_list: bool = False
    # A comma-separated list of names; empty meaning depends on the setting.
    name_list: bool = False
    # Terminal rows as a whole number, or a share of the screen below 1 (0.5).
    height: bool = False
    # `ctrl`, or the leader key(s) pressed before a shortcut's letter.
    key_prefix: bool = False
    # Escape, or literal printable characters to leave vi insert mode.
    vi_escape_sequence: bool = False
    # An additional, printable leader used only in vi normal mode.
    vi_key_prefix: bool = False
    # Tokens as `200000`, `200k`, or `1.5m`; see parse_token_count.
    token_count: bool = False
    # Command-line arguments, split as a shell would; empty means none.
    arguments: bool = False
    # A single directory path, which may contain spaces.
    directory: bool = False
    # One line shown beside the key in /config completions.
    description: str = ""

    def validate(self, key: str, value: str) -> None:
        if self.arguments:
            try:
                shlex.split(value)
            except ValueError as error:
                raise ValueError(f"{key} must be shell-style arguments: {error}.") from None
        elif self.path_list:
            if value and any(not entry.strip() for entry in value.split(os.pathsep)):
                raise ValueError(f"{key} must be directories separated by '{os.pathsep}'.")
        elif self.directory:
            stripped = value.strip()
            if not (stripped.startswith(("/", "~/")) or stripped == "~"):
                raise ValueError(f"{key} must be an absolute directory path (or start with ~/).")
        elif self.name_list:
            if value and any(
                not entry.strip() or any(char.isspace() for char in entry.strip())
                for entry in value.split(",")
            ):
                raise ValueError(f"{key} must be comma-separated names without whitespace.")
            if key == "model_providers":
                from pcode.models import PROVIDERS

                unknown = {
                    entry.strip() for entry in value.split(",") if entry.strip()
                } - PROVIDERS.keys()
                if unknown:
                    raise ValueError(f"Unknown model providers: {', '.join(sorted(unknown))}")
            elif key == "subagent_models":
                from pcode.teams import refuse_team

                for entry in value.split(","):
                    if entry.strip():
                        refuse_team(entry)
            elif key == "auto_model_order":
                from pcode.models import PROVIDERS

                for entry in filter(None, map(str.strip, value.split(","))):
                    head, _, model = entry.partition(":")
                    if not model or head.partition("@")[0] not in PROVIDERS:
                        raise ValueError(
                            f"{key} takes single models as PROVIDER:MODEL, not {entry!r}."
                        )
        elif self.vi_escape_sequence:
            if not value or not value.isprintable() or any(char.isspace() for char in value):
                raise ValueError(
                    f"{key} must be escape or printable characters without whitespace."
                )
        elif self.vi_key_prefix:
            parse_vi_key_prefix(value)
        elif self.key_prefix:
            parse_key_prefix(value)
        elif self.token_count:
            parse_token_count(value)
        elif self.height:
            if parse_height(value) is None:
                raise ValueError(
                    f"{key} must be a whole number of rows or a fraction of the screen "
                    "between 0 and 1 (0.5 is half)."
                )
        elif (self.positive_integer or self.whole_number) and value not in self.choices:
            # `choices` beside a number are its named values, such as "off".
            floor = 0 if self.whole_number else 1
            if not value.isascii() or not value.isdecimal() or int(value) < floor:
                raise ValueError(
                    f"{key} must be a whole number (0 or more)"
                    + "".join(f" or {choice}" for choice in self.choices)
                    + "."
                    if self.whole_number
                    else f"{key} must be a positive integer."
                )
        elif self.choices:
            if value not in self.choices:
                raise ValueError(f"{key} must be one of: {', '.join(self.choices)}")
        elif not value or any(char.isspace() for char in value):
            raise ValueError(f"{key} must be a non-empty model name without whitespace.")
        elif key == "team":
            from pcode.teams import TEAM_PREFIX, validate_team_name

            if value.startswith(TEAM_PREFIX):
                raise ValueError(
                    f"team must be a /team name without the '{TEAM_PREFIX}' prefix "
                    f"(use {value.removeprefix(TEAM_PREFIX)!r})."
                )
            validate_team_name(value)
        elif key in ("advisor_model", "conductor_model"):
            from pcode.teams import refuse_team

            refuse_team(value)


# Compaction keeps up to an eighth of its budget verbatim plus a summary, on top
# of the fixed prompt (instructions, tool schemas, MCP), which alone can pass
# 10k. A cap much below this compacts every few requests or cannot make room.
MIN_AUTO_COMPACT_TOKENS = 50_000


def parse_token_count(text: str) -> int:
    """Read `200000`, `200k`, or `1.5m` as an automatic compaction cap."""
    value = text.strip().lower().replace("_", "").replace(",", "")
    scale = {"k": 1_000, "m": 1_000_000}.get(value[-1:], 1)
    if scale != 1:
        value = value[:-1]
    try:
        tokens = int(float(value) * scale)
    except ValueError, OverflowError:
        raise ValueError(f"Not a token count: {text!r}. Use e.g. 200000 or 200k.") from None
    if tokens < MIN_AUTO_COMPACT_TOKENS:
        raise ValueError(
            f"Use at least {MIN_AUTO_COMPACT_TOKENS // 1000}k tokens: below that, compaction "
            "cannot leave enough room."
        )
    return tokens


class CompactLimit(NamedTuple):
    """The saved automatic compaction setting: whether it is on, and its cap if one is set."""

    enabled: bool
    tokens: int | None


def default_compact_limit() -> CompactLimit:
    """What a new session starts with (`autocompact` and `autocompact_tokens`)."""
    preferences = load_preferences()
    tokens = preferences.get("autocompact_tokens")
    return CompactLimit(
        preferences.get("autocompact", SETTINGS["autocompact"].default) == "on",
        parse_token_count(tokens) if tokens else None,
    )


def parse_height(value: str | None) -> float | None:
    """Whole rows (12), or a share of the screen below 1 (0.5); None if invalid."""
    if not value:
        return None
    try:
        height = float(value)
    except ValueError:
        return None
    if height >= 1:
        return height if value.isascii() and value.isdecimal() else None
    return height if height > 0 else None


def screen_rows(height: float, rows: int) -> int:
    """A `parse_height` value as rows of a screen `rows` tall, never more than it has."""
    return min(rows, int(rows * height) if height < 1 else int(height))


# Ctrl chords every surface keeps for itself, or that the terminal sends as
# another key; a leader on one of them would take away something essential.
RESERVED_CHORDS = {
    "c-c": "cancels and closes popups",
    "c-d": "exits and half-pages",
    "c-h": "is Backspace",
    "c-i": "is Tab",
    "c-j": "inserts a newline",
    "c-m": "is Enter",
    "c-[": "is Escape",
    # Terminals send Ctrl+/ as Ctrl+_ (0x1f).
    "c-_": "opens keybinding help (Ctrl+/)",
}
_CTRL_HEADS = ("ctrl+", "ctrl-", "control+", "control-", "c-")
_CTRL_NAMES = {"space": "@", "spc": "@"}
_CTRL_SYMBOLS = "@]\\^_"


def _prefix_key(token: str) -> str:
    """One leader key as prompt_toolkit names it: ctrl+p is c-p, ctrl+space is c-@."""
    text = token.casefold()
    head = next((head for head in _CTRL_HEADS if text.startswith(head)), None)
    if head is not None:
        rest = _CTRL_NAMES.get(text[len(head) :], text[len(head) :])
        if len(rest) == 1 and ("a" <= rest <= "z" or rest in _CTRL_SYMBOLS):
            key = f"c-{rest}"
            if key in RESERVED_CHORDS:
                raise ValueError(
                    f"key_prefix cannot use {token}: it {RESERVED_CHORDS[key]} everywhere."
                )
            return key
    elif text.startswith("f") and text[1:].isdecimal() and 1 <= int(text[1:]) <= 24:
        return text
    raise ValueError(
        f"key_prefix: {token!r} is not a key pcode can use as a leader. "
        "Use ctrl, or keys such as ctrl+p, ctrl+space, ctrl+] or f2."
    )


def parse_vi_key_prefix(value: str) -> tuple[str, ...]:
    """An optional single printable leader, separate from the global prefix."""
    if value == "off":
        return ()
    if value == "<space>":
        return (" ",)
    if len(value) == 1 and value.isprintable() and not value.isspace():
        return (value,)
    raise ValueError(
        "vi_key_prefix must be off, <space>, or one printable non-whitespace character."
    )


def parse_key_prefix(value: str) -> tuple[str, ...]:
    """`ctrl` is () and makes each shortcut a Ctrl chord; otherwise the leader's keys.

    Several keys, separated by spaces, form one leader pressed in sequence
    (`ctrl+x ctrl+p`), the way Emacs spells a prefix. Raises ValueError.
    """
    tokens = value.split()
    if [token.casefold() for token in tokens] == ["ctrl"]:
        return ()
    if not tokens:
        raise ValueError("key_prefix must be ctrl or a leader key such as ctrl+p.")
    return tuple(_prefix_key(token) for token in tokens)


SEND_MODES = ("steering", "queue", "interrupt")

# A user-level directory shared across workspaces, plus the workspace's own
# `.agents/skills`, which the asset-root scan already covers but which belongs in
# the listed default so replacing the list is an informed choice.
DEFAULT_SKILL_DIRS = os.pathsep.join(("~/.agents/skills", ".agents/skills"))


APP_PACE = "typed"  # Pcode.app's `paced_scrollback` when unset: it can type unfinished blocks.

SETTINGS = {
    "model_providers": Setting(
        "",
        name_list=True,
        description="Limit /model to comma-separated providers; empty shows all active providers",
    ),
    "send_mode": Setting(
        "steering",
        SEND_MODES,
        description="Enter mid-turn: steer the running turn, queue for after, or interrupt",
    ),
    "repo_context_walk_up": Setting(
        "on",
        ("on", "off"),
        description="Also load AGENTS.md files from directories above the workspace",
    ),
    "repo_context_nested": Setting(
        "off",
        ("off", "pointer", "contents"),
        description="Nested AGENTS.md found while reading: ignore, mention its path, or inject it",
    ),
    "skill_commands": Setting(
        "prefix",
        ("prefix", "bare", "both", "off"),
        description="SKILL.md assets as slash commands: /skill:NAME, /NAME, both, or none",
    ),
    # Relative entries resolve against the workspace; `~` expands to the user's home.
    "skill_dirs": Setting(
        DEFAULT_SKILL_DIRS,
        path_list=True,
        description=f"Extra skill directories, '{os.pathsep}'-separated, after workspace roots",
    ),
    # Extensions run arbitrary Python at launch, so a workspace's `.pcode/extensions`
    # is opt-in; the user-level directory beside preferences.json always loads.
    # `on` trusts every repository; `trusted_projects` is the per-repository grant
    # the launch prompt appends to (primary checkout paths).
    "project_extensions": Setting(
        "off",
        ("on", "off"),
        description="Load every workspace's .pcode/extensions without asking (runs code at launch)",
    ),
    "trusted_projects": Setting(
        "",
        path_list=True,
        description="Checkouts whose .pcode/extensions load without asking (launch prompt appends)",
    ),
    "folder_trust": Setting(
        "on",
        ("on", "off"),
        description=(
            "Treat undecided folders as untrusted (authority='none') until trusted with /trust yes"
        ),
    ),
    "extension_dirs": Setting(
        "",
        path_list=True,
        description=f"Extra extension directories, '{os.pathsep}'-separated, after the user one",
    ),
    # Which discovered extensions run, by name. An extension loads unless it is
    # named in `extensions_off`, or declares `DEFAULT_ENABLED = False` and is not
    # named in `extensions_on`. `/extensions on|off NAME` writes both.
    "extensions_off": Setting(
        "",
        name_list=True,
        description="Extensions never loaded, comma-separated (/extensions off NAME)",
    ),
    "extensions_on": Setting(
        "",
        name_list=True,
        description="Opt-in extensions to load, comma-separated (/extensions on NAME)",
    ),
    # `--worktree [NAME]` and `--no-worktree` override per run.
    "worktree": Setting(
        "off",
        ("on", "off"),
        description="Start each session in its own .worktrees/<session> git worktree",
    ),
    # `--sandbox` and `--no-sandbox` override per run; `/sandbox on|off` toggles live.
    "sandbox": Setting(
        "off",
        ("on", "off"),
        description="Start new sessions inside the filesystem and credential sandbox",
    ),
    "direnv": Setting(
        "on",
        ("on", "off"),
        description="Load each folder's allowed .envrc for the commands an agent runs there",
    ),
    "inherited_secrets": Setting(
        "mask",
        ("mask", "withhold"),
        description="Hide inherited keys in output, or also keep them from agent commands",
    ),
    "mask_env": Setting(
        "",
        name_list=True,
        description="Variables always treated as secret, comma-separated",
    ),
    "unmask_env": Setting(
        "",
        name_list=True,
        description="Variables never treated as secret, comma-separated",
    ),
    "worker_isolation": Setting(
        "off",
        ("on", "off"),
        description="Isolate built-in worker tasks in git worktrees (requires worktree=on)",
    ),
    "worker_concurrency": Setting(
        "0",
        whole_number=True,
        description="Concurrent worker cap; 0 is unlimited (reload to apply)",
    ),
    # Saved beside `model` (which holds the team's lead) by /model team:NAME.
    "team": Setting(
        None,
        description="Model team new sessions start on (a /team name); set by "
        "/model team:NAME --save, cleared by saving a plain model",
    ),
    # Saved beside `model`, which stays the user's own choice and leads Auto's order.
    "auto_model": Setting(
        "off",
        ("on", "off"),
        description="Start new sessions on Auto, which picks a subscription's model by the "
        "budget it has left; set by /model auto --save, cleared by saving another model",
    ),
    "auto_model_order": Setting(
        "",
        name_list=True,
        description="Models Auto picks from, best first, comma-separated (/auto order); "
        "empty uses the saved model, then one per other subscription",
    ),
    # Read at each delegation by the bundled manager extension (/manager).
    "manager_token_budget": Setting(
        "0",
        whole_number=True,
        description="Worker tokens /manager may spend before refusing new delegations; "
        "0 is unlimited",
    ),
    "subagent_models": Setting(
        "",
        name_list=True,
        description="Models delegate_task lists for sub-agents, comma-separated (/subagents)",
    ),
    "advisor_model": Setting(
        None,
        description="Model the session's model may consult for hard decisions, e.g. "
        "anthropic:claude-fable-5-2; unset for none (/advisor)",
    ),
    # An untouched worktree is always removed; uncommitted changes are always kept.
    # Off by default: one process starts faster and leaves nothing behind.
    # `/detach` moves a session into a host when it should outlive the terminal.
    "session_host": Setting(
        "off",
        ("on", "off"),
        description="Run each session in a background host that outlives the terminal; "
        "off runs it inside the terminal until /detach moves it into one",
    ),
    # Read by Pcode.app (`TaskBoardVisibility.enabled`) to show or hide the board's entry
    # points. Replaces the retired `experimental` gate, which is ignored, so a saved
    # `experimental off` from before the board shipped does not hide it.
    "task_board": Setting(
        "off",
        ("on", "off"),
        description="Pcode.app: add the Board extension (⌥⌘B), its sidebar Backlog section "
        "and /todo; off hides them",
    ),
    # 0 by default: a stopped host costs nothing, since /attach still lists one
    # with an unseen result and resumes it.
    "session_host_idle_minutes": Setting(
        "0",
        ("off",),
        whole_number=True,
        description="Stop a background session idle this long with no terminal; "
        "0 stops it as soon as it is idle, off never",
    ),
    # Read by `pcode.spare_host`; PCODE_SPARE_HOST=0 also turns it off.
    "spare_host": Setting(
        "on",
        ("on", "off"),
        description="Keep a warmed-up process in the background that new session hosts "
        "are copied from, so a session opens without waiting for its imports",
    ),
    # `pcode --email-listen` (pcode.email_remote). All user-only: a repository
    # must not choose who controls it by email or loosen the limits.
    "email_owner": Setting(
        None, description="The Gmail address that may control pcode by email (--email-setup)"
    ),
    "email_mcp": Setting(
        "off", ("off", "on"), description="Start default MCP servers in email-started sessions"
    ),
    "email_turn_minutes": Setting(
        "30", whole_number=True, description="Wall-clock limit per email turn; 0 is none"
    ),
    "email_turn_requests": Setting(
        "100", whole_number=True, description="Model requests per email turn; 0 is no limit"
    ),
    "email_turn_tool_calls": Setting(
        "100", whole_number=True, description="Tool calls per email turn; 0 is no limit"
    ),
    "email_concurrent_sessions": Setting(
        "2", positive_integer=True, description="Email sessions working at once"
    ),
    "email_max_sessions": Setting(
        "20", positive_integer=True, description="Sessions one --email-listen may start"
    ),
    "email_session_inputs": Setting(
        "20", positive_integer=True, description="Emails waiting per session"
    ),
    "email_max_inputs": Setting(
        "100", positive_integer=True, description="Emails waiting across every session"
    ),
    # Defaults mirror claude_sdk.session_pool.MAX_IDLE_SESSIONS, MAX_IDLE_TOTAL
    # and IDLE_SECONDS.
    "claude_idle_processes": Setting(
        "1",
        whole_number=True,
        description="claude: models: finished Claude Code processes kept warm (~120 MB each); "
        "0 stops each after its turn",
    ),
    "claude_idle_total": Setting(
        "3",
        whole_number=True,
        description="claude: models: finished Claude Code processes kept warm across every "
        "session on this machine, oldest stopped first",
    ),
    "claude_idle_minutes": Setting(
        "10",
        positive_integer=True,
        description="claude: models: minutes a finished Claude Code process is kept warm",
    ),
    # Default mirrors antigravity.MAIN_IDLE_SECONDS.
    "antigravity_idle_minutes": Setting(
        "10",
        positive_integer=True,
        description="antigravity: and grok: models: minutes a session's idle CLI process is kept "
        "(~150 MB); background work keeps it longer",
    ),
    "claude_rate_limit_notices": Setting(
        "on",
        ("on", "off"),
        description="claude: models: notice when plan usage nears or hits a limit, "
        "and when it resets",
    ),
    "desktop_notifications": Setting(
        "on",
        ("on", "off"),
        description="Desktop notification when a background session finishes (OSC 9)",
    ),
    "session_naming": Setting(
        "on",
        ("on", "off"),
        description="Title each new session from its first prompt, asking its own model "
        "at low effort; /rename overrides",
    ),
    "terminal_title": Setting(
        "on",
        ("on", "off"),
        description="Set the terminal tab title to the session's name (OSC 0)",
    ),
    "terminal_progress": Setting(
        "auto",
        ("auto", "on", "off"),
        description="Tab progress bar while a turn runs (OSC 9;4); auto sends it only to "
        "terminals known to draw it",
    ),
    "worktree_exit": Setting(
        "ask",
        ("ask", "merge", "keep"),
        description="Worktree with unmerged commits on exit: ask, merge and remove, or keep",
    ),
    "retry_attempts": Setting(
        "3",
        whole_number=True,
        description="Automatic retries after a dropped connection or streamed overload; 0 disables",
    ),
    # Without it a Gemini request that never streams waits out the Google
    # provider's 20-minute read timeout. 5 minutes matches Codex's stream idle
    # timeout and Claude Code's event watchdog; shorter cuts off deep thinking.
    # Streamed thinking counts as output, so with `show_thinking off` a
    # high-effort request on a long context may need more.
    "first_event_timeout": Setting(
        "300",
        whole_number=True,
        description="Seconds a model request may stream nothing before it is retried; 0 disables",
    ),
    "stream_idle_timeout": Setting(
        "300",
        whole_number=True,
        description=(
            "Seconds a live model stream may go silent between events before it is retried; "
            "0 disables"
        ),
    ),
    # Pydantic AI's default of 1 ends the turn on a second malformed call, which a
    # long `replacements` array can hit by itself.
    "tool_retries": Setting(
        "3",
        whole_number=True,
        description="Corrections offered to the model per turn when a tool call fails validation",
    ),
    # Anthropic mangles the `replacements` array roughly one call in ten. Strict
    # mode was meant to make that unsamplable but measurably does not (see
    # `pcode.strict_tools`); it stays on because nothing got worse. Models that
    # cannot honor it, and schemas outside the subset it accepts, decline it on
    # their own, so "on" costs nothing where it does not apply.
    "strict_tools": Setting(
        "on",
        ("on", "off"),
        description="Constrain edit_file arguments with Anthropic strict tool use",
    ),
    "cache_notices": Setting(
        "on",
        ("on", "off"),
        description="Note in the transcript when a request reuses less of the prompt cache",
    ),
    "debug": Setting(
        "off",
        ("on", "off"),
        description="Write prompt-cache request fingerprints with each cache notice",
    ),
    # Captures land in the state directory, oldest pruned; `--no-profile` skips
    # one run and `--profile DIR` still names its own directory.
    "profile": Setting(
        "off",
        PROFILE_MODES,
        description="Record each session's resource use; cpu/memory add a slow tracer",
    ),
    # A heartbeat task and one polling thread; cheap enough to leave on so the
    # freeze nobody expected is already logged when it happens.
    "stall_log": Setting(
        "on",
        ("on", "off"),
        description="Log what blocked the editor whenever typing stalls ~150 ms or more",
    ),
    "transcript_max_chars": Setting(
        str(CHAR_BUDGET),
        positive_integer=True,
        description="Retained transcript text budget for resume and redraw (characters)",
    ),
    "error_scrollback_lines": Setting(
        "20",
        positive_integer=True,
        description="Lines of an error notice kept in scrollback before it is clipped",
    ),
    "tool_error_scrollback": Setting(
        "off",
        ("on", "off"),
        description="Keep a failed tool call's full diagnostic in scrollback, not one line",
    ),
    "regenerate_on_resize": Setting(
        "on",
        ("on", "off"),
        description="Rebuild scrollback at the new width when the terminal resizes",
    ),
    "paced_scrollback": Setting(
        "rows",
        ("rows", "typed", "off"),
        description="Roll settled blocks in by row, or type prose out, instead of landing at once; "
        "unset, Pcode.app uses typed",
    ),
    "smooth_scroll": Setting(
        "off",
        ("auto", "off"),
        description="Experimental: glide new rows into view; auto uses it in terminals that "
        "answer for it (kitty after 0.51.1, a patched Ghostty) and needs paced_scrollback not off",
    ),
    # Read at launch. Needs Glide's reader mode (protocol 10), which
    # the smooth_scroll probe asks after. Off by default: a park puts the
    # terminal in reader mode unasked, so the first letter typed afterwards
    # runs a reader key (`y` opens the copy chooser) instead of typing.
    "reader_park": Setting(
        "off",
        ("on", "off"),
        description="In Glide, stop a new answer after its first page so it doesn't "
        "scroll away; read on in reader mode",
    ),
    "show_edits": Setting(
        "on",
        ("on", "off"),
        description="Show a diff preview of each file edit in the transcript",
    ),
    # Layout-only: /config applies it at once.
    "live_edits": Setting(
        "off",
        ("on", "off"),
        description="Preview an edit or workflow script at the bottom while the model writes it",
    ),
    # Read at launch, like show_edits.
    "diff_renderer": Setting(
        "delta",
        ("delta", "rich"),
        description="Diffs in scrollback and /diffs: delta when installed (else rich), or rich",
    ),
    "delta_args": Setting(
        "",
        arguments=True,
        description="delta arguments, e.g. '--line-numbers'; git config is ignored, and these "
        "win over pcode's own",
    ),
    "diff_layout": Setting(
        "unified",
        DIFF_LAYOUTS,
        description="delta layout: unified, side-by-side, or auto (side-by-side at 180+ columns)",
    ),
    "diff_dedent": Setting(
        "on",
        ("on", "off"),
        description="Strip the indentation every line of a diff hunk shares, delta or rich",
    ),
    "show_commands": Setting(
        "off",
        COMMAND_MODES,
        description=(
            "Where shell command output shows: live in the activity panel while it runs, "
            "that and mirrored into scrollback, or nowhere (the g shortcut, Ctrl+G by "
            "default, cycles it)"
        ),
    ),
    "group_tools": Setting(
        "on",
        ("on", "off"),
        description="Fold each run of consecutive tool calls into one summary line",
    ),
    "command_scrollback_lines": Setting(
        "20",
        positive_integer=True,
        description="Lines of shell output mirrored into scrollback per command",
    ),
    # The pinned live preview competes with the editor for screen space, so it
    # caps separately from the scrollback mirror.
    "command_preview_lines": Setting(
        "10",
        height=True,
        description="Lines of the pinned live preview of a running shell command, "
        "or 0.25 for a quarter of the screen",
    ),
    "show_activity": Setting(
        "on",
        ("on", "off"),
        description="Show the activity panel: the model's thinking, tool calls, task list and "
        "running commands (Ctrl+O)",
    ),
    "show_tasks": Setting(
        "on", ("on", "off"), description="Show the task list in the activity panel"
    ),
    "autohide_tasks": Setting(
        "on", ("on", "off"), description="Hide the task list when a turn ends"
    ),
    # Checked against each terminal's own pane on every resize, so a split
    # hides the list and unsplitting brings it back; 0 never hides.
    "tasks_min_rows": Setting(
        "30",
        whole_number=True,
        description="Hide the activity panel in a pane shorter than this (0: never)",
    ),
    "tasks_min_columns": Setting(
        "100",
        whole_number=True,
        description="Hide the activity panel in a pane narrower than this (0: never)",
    ),
    "show_hints": Setting(
        "on",
        ("on", "off"),
        description="Show the contextual keybindings indicator in the prompt status line",
    ),
    "attach_tasks": Setting(
        "on", ("on", "off"), description="Draw the task list inside the editor box"
    ),
    "attach_activity": Setting(
        "on",
        ("on", "off"),
        description="Draw the model's thinking inside the editor box, under the status row; "
        "off lists it above the box with the tool calls",
    ),
    "frame_style": Setting(
        "shaded",
        ("borders", "shaded"),
        description="Editor and task boxes: line borders, or background shades "
        "mixed from the terminal's own background",
    ),
    "task_style": Setting(
        "status",
        ("status", "icons"),
        description="Task rows: shade text by status, or one weight with coloured icons",
    ),
    "tool_glyphs": Setting(
        "auto",
        ("auto", "on", "off"),
        description="Symbols on the tool row; off spells out verbs except shell's $ "
        "(auto: off on the Linux console or with ASCII glyphs)",
    ),
    "glyphs": Setting(
        "auto",
        ("auto", "nerd", "unicode", "ascii"),
        description="Draw icons, marks, borders and spinners as Nerd Fonts, Unicode, or ASCII "
        "(auto: Nerd Fonts in Ghostty and kitty, ASCII on Linux console/non-UTF-8/wide, "
        "else Unicode)",
    ),
    "color_depth": Setting(
        "auto",
        ("auto", "truecolor", "256"),
        description="Colors the editor and transcript draw with (auto: 24-bit where the "
        "terminal says or is known to support it, else 256)",
    ),
    "tool_max_lines": Setting(
        "3",
        positive_integer=True,
        description="Max tool calls listed in the activity panel, newest last; "
        "a short pane shows fewer",
    ),
    "tool_linger_seconds": Setting(
        "10",
        whole_number=True,
        description="Seconds a finished tool call stays listed in the activity panel (0: until "
        "newer calls push it out)",
    ),
    "tasks_max_height": Setting(
        None,
        height=True,
        description="Max height of the task list plus editor: rows, or 0.5 for half the screen",
    ),
    # Read when the prompt is built, so it applies on the next launch.
    "spinner": Setting(
        "dots",
        SPINNERS,
        description="Animation on the status row while the model works (Rich or smooth name)",
    ),
    # Distinct from `spinner` so a running command never reads as the model.
    "tool_spinner": Setting(
        "arc",
        SPINNERS,
        description="Animation on a running tool call's row (Rich or smooth name)",
    ),
    "smooth_spinner": Setting(
        "auto",
        ("auto", "off"),
        description="Animate spinners via Kitty graphics in Ghostty and kitty "
        "(auto: on when supported, else Rich spinners)",
    ),
    "show_thinking": Setting(
        "scrollback",
        THINKING_MODES,
        description="Where the model's thinking shows: its own rows in the activity panel, "
        "streamed into scrollback, or nowhere",
    ),
    # Read when the prompt is built, so it applies on the next launch.
    "thinking_max_lines": Setting(
        "10",
        height=True,
        description="Max rows of thinking in the activity panel (activity-panel mode), "
        "or 0.2 for a fifth of the screen; a fixed count is capped at a quarter of it",
    ),
    "editing_mode": Setting(
        "emacs", ("emacs", "vi"), description="Key bindings for the prompt editor"
    ),
    "vi_key_prefix": Setting(
        "off",
        vi_key_prefix=True,
        description="Additional vi normal-mode shortcut leader: off, <space>, or one printable "
        "character (next launch)",
    ),
    "vi_escape_sequence": Setting(
        "escape",
        vi_escape_sequence=True,
        description="Leave vi insert mode: escape or a literal sequence such as jj; "
        "Escape always works (next launch)",
    ),
    "vi_wrapped_rows": Setting(
        "on",
        ("on", "off"),
        description="Vi normal-mode j/k move by wrapped screen row, not by line (next launch)",
    ),
    "theme": Setting(
        "auto",
        ("dark", "light", "auto"),
        description="Palette for the terminal background; auto detects it, else dark",
    ),
    # Chosen per palette so `theme auto` keeps highlighting legible on either
    # background. `terminal` uses the terminal's ANSI colors for everything.
    "syntax_dark": Setting(
        TERMINAL_SYNTAX,
        SYNTAX_THEMES,
        description="terminal (ANSI colors) or a Pygments style, for the dark palette",
    ),
    "syntax_light": Setting(
        TERMINAL_SYNTAX,
        SYNTAX_THEMES,
        description="terminal (ANSI colors) or a Pygments style, for the light palette",
    ),
    "autocompact": Setting(
        "on",
        ("on", "off"),
        description="Compact the conversation automatically as the context window fills",
    ),
    "autocompact_tokens": Setting(
        None,
        token_count=True,
        description="Compact automatically by this many context tokens (e.g. 200k), even if "
        "the window has more room; unset uses 400k, or about 90% of a smaller window",
    ),
    "autocompact_in_context": Setting(
        "on",
        ("on", "off"),
        description="Write automatic compaction summaries with the conversation's own model "
        "from its warm prompt cache, falling back to a separate summary",
    ),
    "compact_tool": Setting(
        "on",
        ("on", "off"),
        description="Let the model ask for compaction when it finishes a phase of work",
    ),
    # On by default so the wheel scrolls popups; plain drag-to-select then needs
    # a modifier. Read when a popup opens, so no restart is needed.
    # Read as each popup opens; the main prompt picks it up on the next launch.
    "key_prefix": Setting(
        "ctrl",
        key_prefix=True,
        description=(
            "Shortcut prefix: ctrl for Ctrl+key chords, or a leader such as ctrl+p "
            "pressed before the key"
        ),
    ),
    "popup_mouse": Setting(
        "on",
        ("on", "off"),
        description=(
            "Mouse clicks, wheel scrolling and drag-to-copy in popups; "
            "off leaves text selection to the terminal"
        ),
    ),
    "tips": Setting(
        "on",
        ("on", "off"),
        description=("Show what pcode can do, one tip at a time, above a new session's editor"),
    ),
    # Read when a side answer settles, so `/config set` applies without a restart.
    "btw_auto_open": Setting(
        "on",
        ("on", "off"),
        description="Open the side-answer viewer as soon as a /btw answer is ready",
    ),
    # Read each time a popup opens, so `/config set` applies without a restart.
    "popup_view": Setting(
        "auto",
        ("auto", "popup", "overlay"),
        description=(
            "Where popups and /btw threads open: auto (an overlay in Ghostty "
            "Smooth, else full screen), popup (always full screen), or overlay "
            "(experimental; same as auto, kept for older configs). The overlay is "
            "laid over the conversation, which keeps streaming behind it; there "
            "/btw threads open in a drawer the editor replies to (with a session host)"
        ),
    ),
    # Read when a job finishes, so `/config set` applies without a restart.
    "job_wake": Setting(
        "on",
        ("on", "off"),
        description="Start a turn when a job the model backgrounded finishes while idle",
    ),
    # Read by the bundled web_research extension. Applies on /reload or next launch.
    "web_search": Setting(
        "auto",
        ("auto", "native", "local", "off"),
        description="Web search: Exa first, provider first, local tools only, or all web tools off",
    ),
    # Read by the bundled web_research extension, under `web_search`: `off` there
    # removes fetching too. `native` admits fetches that return a summary, not the page.
    "web_fetch": Setting(
        "auto",
        ("auto", "native", "local"),
        description=(
            "Page fetching: provider-native where it returns the page text, any provider-native"
            " fetch (including Claude Code's summaries), or pcode's own get_page"
        ),
    ),
    "tool_output_mode": Setting(
        "spill",
        ("spill", "truncate", "off"),
        description="Large tool results: spill to a file with a handle, truncate, or keep whole",
    ),
    "tool_output_threshold": Setting(
        "10000",
        positive_integer=True,
        description="Characters a tool result may have before it is spilled or truncated",
    ),
    "tool_output_preview_chars": Setting(
        "1000",
        positive_integer=True,
        description=(
            "Characters of a spilled result shown inline beside its handle; while unset,"
            " command output fills the threshold instead"
        ),
    ),
    "tool_output_max_chars": Setting(
        "4000",
        positive_integer=True,
        description="Characters kept when a tool result is truncated",
    ),
    "tool_output_strategy": Setting(
        "head_tail",
        ("head", "tail", "head_tail"),
        description="Which part of a truncated tool result survives",
    ),
    "tool_output_retention_hours": Setting(
        "0",
        whole_number=True,
        description="Hours to keep spilled results on disk; 0 keeps them forever",
    ),
    "effort": Setting(
        "default", EFFORTS, description="Default reasoning effort for models /effort has not set"
    ),
    "model": Setting(None, description="Model name; unset uses the offline preview"),
    "conductor_model": Setting(
        "",
        description="Model for the global Conductor agent; empty falls back to the default model",
    ),
    "conductor_effort": Setting(
        "default",
        EFFORTS,
        description="Reasoning effort for the global Conductor agent",
    ),
    "conductor_profile": Setting(
        "",
        description="Profile ID for the global Conductor agent; empty uses the default profile",
    ),
    "live_browser_app": Setting(
        None,
        directory=True,
        description="Browser that pcode runs, as an app's path; unset uses Chrome, else Edge",
    ),
    "default_projects_dir": Setting(
        "~/Projects",
        directory=True,
        description="Where Conductor's create_project clones or creates projects without a path",
    ),
}


# Settings a repository must not be able to set for whoever clones it: each
# either runs code on launch or chooses which credential or local process to
# use. They are read from the user file only; a project file setting them is
# reported by `rejected_project_keys` and otherwise ignored.
USER_ONLY = frozenset(
    {
        "project_extensions",
        "trusted_projects",
        "folder_trust",
        "extension_dirs",
        "extensions_off",
        "extensions_on",
        "sandbox",
        "direnv",
        "inherited_secrets",
        "mask_env",
        "unmask_env",
        "conductor_model",
        "conductor_effort",
        "conductor_profile",
        "default_projects_dir",
        "live_browser_app",  # a program to run
        "claude_idle_total",  # machine-wide, so one repository would set it for all
        *(key for key in SETTINGS if key.startswith("email_")),
    }
)

# On /model, /effort, /agents and /advisor: also make the choice the default for new sessions.
SAVE_FLAG = "--save"

# Settings a repository may override only once its folder is trusted: each can
# steer model/provider cost, pass pager/command arguments to delta, create or
# auto-merge worktrees, inject skill directories, disable tool-output
# truncation, or change host/web behavior.
TRUSTED_PROJECT_ONLY = frozenset(
    {
        "model",
        "advisor_model",
        "subagent_models",
        "team",
        "auto_model",
        "auto_model_order",
        "effort",
        "delta_args",
        "worktree",
        "worktree_exit",
        "skill_dirs",
        "tool_output_mode",
        "session_host",
        "session_host_idle_minutes",
        "claude_idle_processes",
        "web_search",
        "web_fetch",
    }
)

PROJECT_PREFERENCES = Path(".pcode") / "preferences.json"

# Settings that name a provider or `provider:model`. Profiles carry separate
# logins, API keys, and cloud projects, so changing them in one profile must not
# steer another profile's new sessions or /model picker to a provider it may not
# have configured. Default stores them in the global `preferences.json`; every
# other profile keeps its own overrides in `<config_dir>/profiles/<id>/preferences.json`.
PROFILE_SCOPED_SETTINGS = frozenset(
    {
        "model",
        "model_providers",
        "advisor_model",
        "subagent_models",
        "team",
        "auto_model",
        "auto_model_order",
    }
)

# The launch workspace, fixed once by the CLI so every later load_preferences()
# call sees the same overlay. Not the current directory: `-C` and worktrees
# make those differ, and the worktree carries the same committed file anyway.
_project_root: Path | None = None


def set_project_root(path: Path | None) -> None:
    global _project_root
    _project_root = path.resolve() if path is not None else None


def config_dir() -> Path:
    """pcode's user config directory: `$PCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/pcode`.

    Preferences, `mcp.json`, extensions, the worktree setup script, and stored
    logins all live here. `PCODE_CONFIG_DIR` names the directory directly so
    independent instances can have their own login and settings without moving
    every other XDG-aware program along with them.
    """
    override = os.environ.get("PCODE_CONFIG_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    root = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return root / "pcode"


def preferences_path() -> Path:
    return config_dir() / "preferences.json"


def _effective_profile_id(profile_id: str | None = None, *, workspace: Path | None = None) -> str:
    from pcode.profiles import (
        DEFAULT_PROFILE_ID,
        PROFILE_ID_ENV,
        active_profile_id,
        is_valid_profile_id,
    )

    if profile_id is not None:
        cleaned = profile_id.strip().upper()
        if cleaned and is_valid_profile_id(cleaned):
            return cleaned
        return DEFAULT_PROFILE_ID
    if workspace is not None:
        from pcode.profiles import resolve_profile

        return resolve_profile(workspace).profile.id
    env_id = os.environ.get(PROFILE_ID_ENV, "").strip()
    if env_id and is_valid_profile_id(env_id):
        return active_profile_id()
    if _project_root is not None:
        from pcode.profiles import resolve_profile

        return resolve_profile(_project_root).profile.id
    return DEFAULT_PROFILE_ID


def profile_preferences_path(
    profile_id: str | None = None, *, workspace: Path | None = None
) -> Path | None:
    """The active non-default profile's preferences file, or None for Default."""
    from pcode.profiles import DEFAULT_PROFILE_ID, profile_dir

    pid = _effective_profile_id(profile_id, workspace=workspace)
    if pid == DEFAULT_PROFILE_ID:
        return None
    return profile_dir(pid) / "preferences.json"


def project_preferences_path(workspace: Path | None = None) -> Path | None:
    """The workspace's overlay file, or None before the CLI has named a workspace."""
    root = workspace.resolve() if workspace is not None else _project_root
    return root / PROJECT_PREFERENCES if root is not None else None


def _read_json_dict(path: Path | None) -> dict:
    if path is None:
        return {}
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def _read_valid(path: Path | None) -> dict[str, str]:
    data = _read_json_dict(path)
    return valid_preferences(data) if data else {}


def valid_preferences(data: dict) -> dict[str, str]:
    """Keep valid overrides before merging layers, so invalid values inherit."""
    result = {}
    for key, setting in SETTINGS.items():
        if key not in data:
            continue
        value = canonical(key, data[key])
        if not isinstance(value, str):
            continue
        try:
            setting.validate(key, value)
        except ValueError:
            continue
        result[key] = value
    return result


def valid_profile_preferences(data: dict) -> dict[str, str | None]:
    """Valid profile-scoped overrides, including JSON `null` to clear a global fallback."""
    result: dict[str, str | None] = {
        k: v for k, v in valid_preferences(data).items() if k in PROFILE_SCOPED_SETTINGS
    }
    for key in PROFILE_SCOPED_SETTINGS:
        if key in data and data[key] is None and SETTINGS[key].default is None:
            result[key] = None
    return result


def load_user_preferences() -> dict[str, str]:
    """Valid user-level preferences only, without the workspace overlay."""
    return _read_valid(preferences_path())


def load_profile_preferences(
    profile_id: str | None = None, *, workspace: Path | None = None
) -> dict[str, str | None]:
    """Valid profile-scoped overrides for the active non-default profile."""
    path = profile_preferences_path(profile_id, workspace=workspace)
    if path is None:
        return {}
    data = _read_json_dict(path)
    return valid_profile_preferences(data) if data else {}


def blocked_project_keys(keys, *, workspace: Path | None = None) -> frozenset[str]:
    """Project preference keys ignored in the current workspace."""
    root = workspace.resolve() if workspace is not None else _project_root
    if root is not None and (TRUSTED_PROJECT_ONLY & set(keys)):
        from pcode.trust import is_folder_trusted

        if not is_folder_trusted(root):
            return USER_ONLY | TRUSTED_PROJECT_ONLY
    return USER_ONLY


def load_preferences(
    *, profile_id: str | None = None, workspace: Path | None = None
) -> dict[str, str]:
    """User defaults, overlaid with the active profile and `.pcode/preferences.json`."""
    merged = load_user_preferences()
    profile = load_profile_preferences(profile_id, workspace=workspace)
    _drop_overridden(merged, profile)
    for key, value in profile.items():
        if value is None:
            merged.pop(key, None)
        else:
            merged[key] = value
    project = _read_valid(project_preferences_path(workspace))
    if not project:
        return merged
    blocked = blocked_project_keys(project, workspace=workspace)
    allowed_project = {key: value for key, value in project.items() if key not in blocked}
    _drop_overridden(merged, allowed_project)
    merged.update(allowed_project)
    return merged


def _drop_overridden(merged: dict[str, str], layer: Mapping[str, str | None]) -> None:
    """Drop the broader layers' team and Auto where `layer` names what to start on instead."""
    if layer.get("model") is not None and "team" not in layer:
        merged.pop("team", None)
    if (layer.get("model") or layer.get("team")) and "auto_model" not in layer:
        merged.pop("auto_model", None)


def default_startup_model(preferences: dict[str, str] | None = None) -> str | None:
    """The saved default startup choice: `auto`, else the saved `team:NAME`, else `model`."""
    prefs = load_preferences() if preferences is None else preferences
    team = str(prefs.get("team") or "").strip().removeprefix("team:")
    if team and prefs.get("auto_model") != "on":
        return f"team:{team}"
    return default_session_model(prefs)


def default_session_model(preferences: dict[str, str] | None = None) -> str | None:
    """`default_startup_model` where a team cannot run: `auto` or the saved `model`."""
    prefs = load_preferences() if preferences is None else preferences
    if prefs.get("auto_model") == "on":
        return "auto"
    return str(prefs.get("model") or "").strip() or None


def overlay_popups() -> bool:
    """Whether `popup_view` lets popups and /btw threads open as overlays.

    `auto` and `overlay` alike: either way the overlay needs a terminal that
    answered the startup probe (Pcode.app), which the caller checks.
    """
    return load_preferences().get("popup_view", SETTINGS["popup_view"].default) != "popup"


def subagent_models() -> list[str]:
    """The `subagent_models` setting as model names, in order, without repeats."""
    value = load_preferences().get("subagent_models", "")
    return list(dict.fromkeys(entry.strip() for entry in value.split(",") if entry.strip()))


def from_project(key: str) -> bool:
    """Whether the workspace's `.pcode/preferences.json` decides `key`."""
    project = _read_valid(project_preferences_path())
    return key in project and key not in blocked_project_keys(project)


def rejected_project_keys() -> list[str]:
    """User-only keys the project file tries to set, for a launch warning."""
    path = project_preferences_path()
    if path is None:
        return []
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return []
    return sorted(USER_ONLY & set(data)) if isinstance(data, dict) else []


def read_preferences(path: Path | None = None) -> dict:
    """Read without discarding unknown keys or silently repairing a broken file."""
    path = path or preferences_path()
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        return {}
    except ValueError:
        raise ValueError(
            f"Invalid preferences JSON: {path}. Repair the file before editing."
        ) from None
    if not isinstance(data, dict):
        raise ValueError(f"Preferences must be a JSON object: {path}")
    return data


def save_preferences(**updates: str | None) -> None:
    update_preferences(updates)


def _write_preferences_file(
    path: Path,
    updates: dict[str, str | None],
    *,
    remove: tuple[str, ...] = (),
    private: bool = False,
) -> None:
    if not private:
        from pcode.profiles import _points_into_profiles_dir

        private = _points_into_profiles_dir(str(path))
    if private:
        from pcode.profiles import ensure_private_dir

        ensure_private_dir(path.parent)
        lock = FileLock(str(path) + ".lock", mode=0o600, timeout=5)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        lock = FileLock(str(path) + ".lock", timeout=5)
    # Serialize read/modify/write across terminals, including legacy shortcuts.
    with lock:
        data = read_preferences(path)
        for key in remove:
            data.pop(key, None)
        data.update(updates)
        write_json(path, data)


def update_preferences(
    updates: dict[str, str | None], *, remove: tuple[str, ...] = (), path: Path | None = None
) -> None:
    if path is not None:
        _write_preferences_file(path, updates, remove=remove)
        return
    profile_path = profile_preferences_path()
    if profile_path is None:
        _write_preferences_file(preferences_path(), updates, remove=remove)
        return
    profile_updates = {k: v for k, v in updates.items() if k in PROFILE_SCOPED_SETTINGS}
    global_updates = {k: v for k, v in updates.items() if k not in PROFILE_SCOPED_SETTINGS}
    profile_remove = tuple(k for k in remove if k in PROFILE_SCOPED_SETTINGS)
    global_remove = tuple(k for k in remove if k not in PROFILE_SCOPED_SETTINGS)
    if profile_updates or (profile_remove and profile_path.exists()):
        _write_preferences_file(profile_path, profile_updates, remove=profile_remove, private=True)
    if global_updates or global_remove:
        _write_preferences_file(preferences_path(), global_updates, remove=global_remove)


def write_json(path: Path, data: dict) -> None:
    # Atomic replacement avoids leaving a partial file after an interrupted write.
    name = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
            name = file.name
            json.dump(data, file, indent=2, ensure_ascii=False)
            file.write("\n")
        # Keep an existing file's mode; a new one stays private (0600).
        try:
            shutil.copymode(path, name)
        except FileNotFoundError:
            pass
        os.replace(name, path)
    finally:
        if name is not None:
            Path(name).unlink(missing_ok=True)


# Per-model effort lives outside SETTINGS: it is a mapping, not a string, and
# the `effort` setting stays as the fallback for models never chosen explicitly.
MODEL_EFFORTS_KEY = "model_efforts"


def _model_efforts(path: Path | None) -> dict[str, str]:
    if path is None:
        return {}
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return {}
    stored = data.get(MODEL_EFFORTS_KEY) if isinstance(data, dict) else None
    if not isinstance(stored, dict):
        return {}
    return {
        model: effort
        for model, effort in stored.items()
        if isinstance(model, str) and effort in EFFORTS
    }


def model_efforts() -> dict[str, str]:
    """Saved effort per model, with the workspace overlay layered on top."""
    merged = _model_efforts(preferences_path())
    if "effort" not in blocked_project_keys(("effort",)):
        merged.update(_model_efforts(project_preferences_path()))
    return merged


def effort_for(model: str | None) -> str | None:
    """The effort to request for `model`: its own, else the shared default."""
    saved = model_efforts().get(model or "")
    return saved if saved is not None else load_preferences().get("effort")


def save_model_effort(model: str, effort: str) -> None:
    """Record `effort` for `model` alone, leaving other models untouched."""
    with FileLock(str(preferences_path()) + ".lock", timeout=5):
        path = preferences_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        data = read_preferences(path)
        stored = data.get(MODEL_EFFORTS_KEY)
        stored = dict(stored) if isinstance(stored, dict) else {}
        stored[model] = effort
        data[MODEL_EFFORTS_KEY] = stored
        write_json(path, data)


RECENT_PROVIDERS_KEY = "recent_providers"


def recent_providers(*, profile_id: str | None = None) -> list[str]:
    """Providers of the models picked as the default, most recent first."""
    path = profile_preferences_path(profile_id) or preferences_path()
    try:
        data = json.loads(path.read_text())
    except OSError, ValueError:
        return []
    stored = data.get(RECENT_PROVIDERS_KEY) if isinstance(data, dict) else None
    if not isinstance(stored, list):
        return []
    return [name for name in stored if isinstance(name, str)]


def record_recent_provider(model: str, *, profile_id: str | None = None) -> None:
    """Move `model`'s provider to the front of `recent_providers`."""
    from pcode.accounts import base_provider

    provider = base_provider(model) or model.partition(":")[0]
    if not provider or provider == "chain":
        return
    profile_path = profile_preferences_path(profile_id)
    path = profile_path or preferences_path()
    if profile_path is not None:
        from pcode.profiles import ensure_private_dir

        ensure_private_dir(path.parent)
        lock = FileLock(str(path) + ".lock", mode=0o600, timeout=5)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        lock = FileLock(str(path) + ".lock", timeout=5)
    with lock:
        data = read_preferences(path)
        stored = data.get(RECENT_PROVIDERS_KEY)
        stored = stored if isinstance(stored, list) else []
        data[RECENT_PROVIDERS_KEY] = [provider, *(name for name in stored if name != provider)]
        write_json(path, data)


def anthropic_profile(model: str | None, resolved=None) -> dict:
    """The profile for `model`, from `resolved` when it is a model object.

    Only meaningful once the caller knows the model is an Anthropic one: the
    object's own profile is returned whatever it is. Before /login a model is
    still its name, and a real `Model` always has a non-empty profile, so a
    missing attribute means the name lookup rather than credential loading.
    """
    profile = getattr(resolved, "profile", None)
    if profile is not None:
        return profile
    from pydantic_ai.profiles.anthropic import anthropic_model_profile

    from pcode.models import unlisted_anthropic_profile

    model_id = (model or "").split(":", 1)[-1]
    profile = anthropic_model_profile(model_id) or {}
    return {**profile, **(unlisted_anthropic_profile(model_id) or {})}


# In-memory mirror of Antigravity's per-model `thought_levels` cache so
# `effort_setting` never imports `pcode.antigravity` (or `pydantic_ai`) on startup
# and footer rendering does not reread JSON on every frame. Stored as one
# immutable `(stat_key, mapping)` pair per provider so worker threads never see a torn cache.
_antigravity_cache: dict[str, tuple[tuple[Path, int, int, int], dict[str, tuple[str, ...]]]] = {}


def _cached_antigravity_thought_levels(model_name: str, provider: str) -> tuple[str, ...] | None:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    path = state / "pcode" / f"{provider}-models.json"
    try:
        info = path.stat()
    except OSError:
        _antigravity_cache.pop(provider, None)
        return None
    key = (path, info.st_ino, info.st_mtime_ns, info.st_size)
    cached = _antigravity_cache.get(provider)
    if cached is not None and cached[0] == key:
        return cached[1].get(model_name)
    try:
        text = path.read_text()
    except OSError:
        return None
    try:
        raw = json.loads(text)
    except ValueError:
        raw = {}
    stored = raw.get("thought_levels") if isinstance(raw, dict) else None
    mapping = (
        {
            name: tuple(v for v in levels if isinstance(v, str) and v)
            for name, levels in stored.items()
            if isinstance(name, str) and isinstance(levels, list)
        }
        if isinstance(stored, dict)
        else {}
    )
    _antigravity_cache[provider] = (key, mapping)
    return mapping.get(model_name)


def _antigravity_thought_levels(model: str | None, resolved=None) -> tuple[str, ...] | None:
    target = resolved
    for _ in range(8):
        if target is None:
            break
        levels = getattr(target, "thought_levels", None)
        if levels is not None:
            return tuple(levels)
        target = getattr(target, "wrapped", None)
    name = (model or "").split(":", 1)[-1].strip()
    return _cached_antigravity_thought_levels(name, _provider_of(model)) if name else None


def _provider_of(model: str | None) -> str:
    if not model:
        return ""
    head = model.split(":", 1)[0]
    return head.partition("@")[0] if "@" in head else head


def supports_persistent(model: str | None) -> bool:
    """Only native Astra Responses routes offer persistent reasoning."""
    return _provider_of(model) in ("openai", "openai-codex") and bool(
        re.fullmatch(r"gpt-6\.3-astra(?:-\d{4}-\d{2}-\d{2})?", (model or "").partition(":")[2])
    )


def effort_setting(model: str | None, resolved=None) -> str | None:
    """The settings key /effort writes for `model`, or None where it has none.

    Anthropic gates effort per model (Opus 4.5+, Sonnet 4.6+): the rest reject
    `output_config.effort` outright, and the adapter forwards an explicitly set
    `anthropic_effort` without consulting the profile. So asking Haiku for an
    effort is a 400 on the next turn, not a setting the provider ignores.
    """
    provider = _provider_of(model)
    if provider in OPENAI_PROVIDERS:
        return "openai_reasoning_effort"
    if provider in ANTHROPIC_PROVIDERS:
        if anthropic_profile(model, resolved).get("anthropic_supports_effort"):
            return "anthropic_effort"
    if provider in GOOGLE_PROVIDERS and google_profile(model, resolved).get("supports_thinking"):
        return "thinking"
    if provider in OWN_LOOP_PROVIDERS and _antigravity_thought_levels(model, resolved) != ():
        return "antigravity_effort"
    return None


def effort_unavailable(model: str | None) -> str:
    """Why /effort refuses `model`, naming the model where the provider is fine."""
    provider = _provider_of(model)
    if provider in ANTHROPIC_PROVIDERS:
        return (
            f"{model} has no effort control; Anthropic gates it to "
            "Opus 4.5+ and Sonnet 4.6+ models."
        )
    if provider in GOOGLE_PROVIDERS:
        return f"{model} has no effort control; it does not think."
    if provider in OWN_LOOP_PROVIDERS:
        return f"{model} has no effort control; its agent offers no thinking level for it."
    base = (
        "Effort control requires an OpenAI/Codex, Anthropic, Claude, Gemini, "
        "Antigravity, or Grok model"
    )
    return f"{base}; {model} is not one." if model else f"{base}."


def current_effort(agent, model: str) -> str:
    """The effort `agent` will request next, as /effort names it.

    `n/a` where the model has no effort control, which `default` would hide:
    nothing is sent either way, but only one of them can be changed.
    """
    resolved = getattr(agent, "model", None)
    key = effort_setting(model, resolved)
    if key is None:
        return "n/a"
    settings = getattr(resolved, "settings", None) or {}
    settings = {**settings, **(getattr(agent, "model_settings", None) or {})}
    if settings.get("pcode_persistent") and supports_persistent(model):
        return "persistent"
    effort = settings.get(key, "default")
    if effort == "max":
        return "xhigh"
    # Google's `thinking` is `True` when only readable thinking was asked for.
    return effort if effort in EFFORTS else "default"


def apply_effort(agent, model: str, effort: str | None) -> None:
    resolved = getattr(agent, "model", None)
    key = effort_setting(model, resolved)
    if effort == "persistent" and supports_persistent(model):
        settings = dict(agent.model_settings or {})
        settings.pop("openai_reasoning_effort", None)
        settings["pcode_persistent"] = True
        agent.model_settings = settings
        return
    if effort not in EFFORTS:
        return
    if key is None:
        # Clearing a saved effort on a newly-gated Antigravity model should drop
        # any `antigravity_effort` left on the agent from before its first turn.
        if (
            effort == "default"
            and (model or "").split(":", 1)[0] in OWN_LOOP_PROVIDERS
            and "antigravity_effort" in (agent.model_settings or {})
        ):
            settings = dict(agent.model_settings or {})
            settings.pop("antigravity_effort", None)
            agent.model_settings = settings
        return
    settings = dict(agent.model_settings or {})
    settings.pop("pcode_persistent", None)
    if effort == "default":
        settings.pop(key, None)
    else:
        # Older Claude models call their highest effort "max", not "xhigh".
        if key == "anthropic_effort" and effort == "xhigh":
            supports = anthropic_profile(model, resolved).get("anthropic_supports_xhigh_effort")
            effort = "xhigh" if supports else "max"
        settings[key] = effort
    agent.model_settings = settings


# Claude models whose thinking is on with no `thinking` field, per Anthropic's
# thinking docs. The status line (the default mode) only asks these for
# readable thinking: on the rest, asking would turn thinking on, which costs
# tokens and is refused alongside a non-default temperature.
ANTHROPIC_THINKS_BY_DEFAULT = re.compile(
    r"claude-(?:(?:opus|sonnet)-(?:[5-9]|\d{2,})\b|fable|mythos)"
)
# Models that write progress updates between tool calls, per Anthropic's
# thinking docs. `display: "updates"` returns those short notes, written for
# someone watching the agent, and nothing else: a status line's own format.
# `(?!\d)`: `fable-5` must not also match a future `fable-50`, which would get
# the beta (and a 400) without supporting it.
ANTHROPIC_PROGRESS_UPDATES = re.compile(
    r"claude-(?:opus-5-[56]|sonnet-5-[56]|fable-5|mythos-5-[12])(?!\d)"
)
UPDATES_BETA = "thinking-display-updates-2026-08-18"


def thinking_mode_preference() -> str:
    """The saved `/show-thinking` mode, or its default."""
    return load_preferences().get("show_thinking", SETTINGS["show_thinking"].default)


def hints_preference() -> bool:
    """Whether the prompt's keybinding help indicator (`show_hints`) is on."""
    return load_preferences().get("show_hints", SETTINGS["show_hints"].default) == "on"


def preference_count(key: str) -> int:
    """A saved whole-number setting, or its default when unset or not a number."""
    value = str(load_preferences().get(key, ""))
    if not value.isascii() or not value.isdecimal():
        value = SETTINGS[key].default
    return int(value)


def tool_rows_preference() -> int:
    """The most tool rows in the activity panel (`tool_max_lines`)."""
    return int(load_preferences().get("tool_max_lines", SETTINGS["tool_max_lines"].default))


def google_profile(model: str, resolved=None) -> dict:
    """The profile for a Gemini `model`, from `resolved` when it is a model object."""
    profile = getattr(resolved, "profile", None)
    if profile is not None:
        return profile
    from pydantic_ai.profiles.google import google_model_profile

    return google_model_profile(model.split(":", 1)[-1]) or {}


def openai_profile(model: str, resolved=None) -> dict:
    """The profile for an OpenAI `model`, from `resolved` when it is a model object."""
    profile = getattr(resolved, "profile", None)
    if profile is not None:
        return profile
    from pydantic_ai.profiles.openai import openai_model_profile

    return openai_model_profile(model.split(":", 1)[-1]) or {}


def thinking_settings(model: str, resolved, mode: str) -> dict:
    """The request settings that make thinking readable in `mode`.

    `off` asks for nothing. `activity-panel` wants short text: Anthropic's
    progress updates where the model writes them, else summaries.
    `scrollback` wants the fullest text the provider returns: Anthropic's
    summaries (it never returns raw thinking) and OpenAI's `auto`, which is
    each model's most detailed summarizer. `claude:` always gets summaries
    and `openai-codex:` detailed ones, whatever the mode (see
    `claude_sdk.SessionConfig` and `cache_settings`).

    `claude:` is left on summaries on purpose. Its CLI rejects
    `--thinking-display updates`, and sends `updates` itself only on some
    logins (not a subscription's). `CLAUDE_CODE_EXTRA_BODY` plus
    `ANTHROPIC_BETAS` can force it, and the server accepts that, but forcing
    `updates` hid the reasoning and left the row empty (checked live, CLI
    2.1.283). Short notes come back as text there; longer ones are summarized
    into thinking, which is why `message_user` exists (`pcode.user_messages`).
    """
    if mode not in ("activity-panel", "scrollback"):
        return {}
    provider = _provider_of(model)
    if provider == "anthropic":
        if mode == "activity-panel" and not ANTHROPIC_THINKS_BY_DEFAULT.search(model):
            return {}
        if not anthropic_profile(model, resolved).get("anthropic_supports_adaptive_thinking"):
            # Older models think only when asked. The budget is below the
            # adapter's default max_tokens (4096); effort and output limits
            # are never changed as a side effect of visibility.
            return {
                "anthropic_thinking": {
                    "type": "enabled",
                    "budget_tokens": 2048,
                    "display": "summarized",
                }
            }
        if mode == "activity-panel" and ANTHROPIC_PROGRESS_UPDATES.search(model):
            return {
                "anthropic_thinking": {"type": "adaptive", "display": "updates"},
                "anthropic_betas": [UPDATES_BETA],
            }
        return {"anthropic_thinking": {"type": "adaptive", "display": "summarized"}}
    if provider in ("openai", "openai-responses"):
        # One summarizer per model; `auto` picks it, and a model that does not
        # reason is never sent a reasoning setting. An API-key organisation
        # that is not verified gets a 400 for asking: `off` is the way out.
        if openai_profile(model, resolved).get("openai_supports_reasoning"):
            return {"openai_reasoning_summary": "auto"}
    if provider in GOOGLE_PROVIDERS:
        # `True` asks for thought summaries at the model's own level. Gemini
        # bills its thinking either way; this only makes it readable.
        if google_profile(model, resolved).get("supports_thinking"):
            return {"thinking": True}
    return {}


# The settings `thinking_settings` owns, by provider; others are left alone.
# Nothing else in pcode sets `anthropic_betas`.
THINKING_KEYS = {
    "anthropic": ("anthropic_thinking", "anthropic_betas"),
    "openai": ("openai_reasoning_summary",),
    "openai-responses": ("openai_reasoning_summary",),
    # Shared with /effort: a level set there wins, and already returns summaries.
    **dict.fromkeys(GOOGLE_PROVIDERS, ("thinking",)),
}


def apply_thinking(agent, model: str, mode: str) -> None:
    """Request readable thinking for `mode` on future turns, not just a UI preview."""
    keys = THINKING_KEYS.get(_provider_of(model))
    if keys is None:
        return
    current = getattr(agent, "model_settings", None)
    if isinstance((current or {}).get("thinking"), str):
        # An effort level owns Google's `thinking`; Pydantic AI asks for
        # summaries with any level, so the mode cannot turn them off.
        return
    wanted = thinking_settings(model, getattr(agent, "model", None), mode)
    if not wanted and not any(key in (current or {}) for key in keys):
        return
    settings = {k: v for k, v in (current or {}).items() if k not in keys}
    settings.update(wanted)
    # Replace instead of mutating settings captured by an in-flight run.
    agent.model_settings = settings or None
