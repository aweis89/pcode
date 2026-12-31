# Configuration

## Global configuration

Global defaults live in `~/.config/pcode/preferences.json` (or `$XDG_CONFIG_HOME/pcode/preferences.json`). Inspect or edit them from the shell without starting a session:

```sh
pcode config                     # Effective startup defaults as JSON
pcode config diff                # Settings differing from defaults
pcode config path                # Resolved config path
pcode config get theme
pcode config set theme light
pcode config set autocompact on
pcode config set effort high
pcode config set model openai-codex:gpt-5.6-luna
pcode config unset model          # Remove saved model; return to offline preview
pcode config reset                # Remove all saved defaults
```

Inside a session, bare `/config` opens the searchable settings editor (or [Pcode Settings](app/settings.md) in Pcode.app, also `⌘,`), where you can inspect effective sources and switch between user and project scope. Direct subcommands (`/config list`, `get`, `set`, `unset`, `diff`, `reset`, `project ...`) work with tab completion too.

**Most config edits take effect on the next launch.** To change an active session and save the default immediately, use `/theme` or `/autocompact`. `/model` and `/effort` change only the current session unless you add `--save` (for the sandbox, `/sandbox on|off` toggles only the current session and `/sandbox default on|off` saves the default for new sessions). Layout settings (`attach_tasks`, `attach_activity`, `tasks_max_height`, `tasks_min_rows`, `tasks_min_columns`, `task_style`, `frame_style`, `tool_glyphs`, `tool_max_lines`, `tool_linger_seconds`, `show_hints`, `live_edits`) also apply immediately via `/config`. CLI flags like `--theme` and `--model` never overwrite saved defaults.

## Model provider filter

Restrict the `/model` selector to specific providers (takes effect immediately without restart):

```sh
pcode config set model_providers openai-codex,anthropic
pcode config unset model_providers   # Show all active providers
```

Names match exactly (`openai-codex` does not match `openai` or `openai-responses`). This filters only the picker, not explicit `/model PROVIDER:MODEL`, CLI flags, or resumed sessions.

`/model` lists the few models you've used most and most recently at the top (kept in `~/.local/state/pcode/model-usage.json`; delete it to start over), and searching keeps them ahead of other matches. After those it sorts recently used providers first (tracked as `recent_providers` in `preferences.json`; delete that key to reset).

## Sub-agents (`agents.json`)

Sub-agent policy is stored outside `preferences.json` so Pcode.app (**Settings → Agents**) and the CLI (`/agents`) share one contract:

- Global defaults: `~/.config/pcode/agents.json` (or `$PCODE_CONFIG_DIR/agents.json`)
- Per-session overrides: `<saved session directory>/agents.json`

All keys are optional. Missing keys in a session file inherit from global `agents.json`:

```json
{
  "usage": "auto",
  "workers": {"claude:claude-fable-5-2": "claude:claude-opus-5-5"},
  "max_concurrent": 10,
  "token_budget": 0,
  "allowed_models": []
}
```

- `usage`: `"off"`, `"auto"` (default, practical delegation), or `"prefer"`.
- `model`: which model workers run on, `"same"` (default, the session's own model) or a `provider:model` spec. The global value is the default that new sessions copy; see [how the worker model is chosen](subagents.md#how-the-worker-model-is-chosen).
- `worker_effort`: how hard workers think, `"low"`, `"medium"`, `"high"`, `"xhigh"`, or `"default"` (the worker model's own effort).
- `max_concurrent`: max concurrent workers per session (default `10`; `0` unlimited).
- `token_budget`: optional worker token cap per session (default `0`, unlimited).
- `allowed_models`: optional list of exact `provider:model` specs restricting which models workers may run on.

See [Sub-agents](subagents.md) for `/agents` commands and Pcode.app controls.

## Keybindings

Prompt shortcuts are user-wide and stored separately in `bindings.json` (never in `.pcode/preferences.json`). Use `/bind` and `/unbind` to customize keys, or set `key_prefix` and `editing_mode` for leader keys and vi mode. See [Keybindings](keybindings.md) and [Vi editing in Pcode.app](keybindings.md#vi-editing-in-pcodeapp).

## Independent instances

Set `PCODE_CONFIG_DIR` to isolate an entire config directory (`preferences.json`, `chatgpt-credentials.json`, `mcp-credentials.json`, `mcp.json`, `bindings.json`, `extensions/`, `worktree-setup`) without moving `XDG_CONFIG_HOME`:

```sh
PCODE_CONFIG_DIR=~/.config/pcode-work pcode
```

Set `PCODE_SESSION_DIR` as well if you want separate saved sessions. Single-file overrides (`PCODE_CODEX_CREDENTIALS_FILE`, `PCODE_MCP_CREDENTIALS_FILE`, `PCODE_MCP_CONFIG`) take precedence over `PCODE_CONFIG_DIR`.

## Profile variables and secrets

Each profile can store its own API keys, tokens, and `${VAR}` MCP secrets without needing `.envrc` or direnv. Manage them in Pcode.app (**Settings > Profiles > Environment & Secrets**) or via `/env`:

```text
/env                          list variable names (never values)
/env set GITHUB_TOKEN         prompts masked; hidden from agent shell commands
/env set AWS_PROFILE --shell  also exposed to agent shell commands
/env shell GITHUB_TOKEN on    toggle shell visibility later
/env unset GITHUB_TOKEN
```

- By default, profile variables are visible only to pcode itself (provider keys and `${VAR}` expansion in `mcp.json`). **Agent shell commands, unsandboxed commands, and Antigravity tools cannot see them unless you opt in with `--shell`.** Provider API keys stay hidden from agent commands either way. Keep the [sandbox](tools.md#write-policy-and-shell-sandbox-opt-in) on to prevent shell commands from reading the profile file on disk directly. Worktree setup scripts and git hooks see all profile variables.
- Values live owner-only under `~/.config/pcode/profiles/` and are never displayed again after saving. Variables already exported in the process environment win (marked overridden in `/env`), so a repo's `.envrc` can still override a profile. Sessions started in another profile's folder drop the first profile's variables.
- To give the agent a key for one task without exposing it to every command, [share it as a secret](guide/sharing-secrets.md) instead of using `--shell`.
- pcode reads `/env` changes immediately; shell commands see `--shell` changes starting with the next session.

Non-default profiles also store their own model and provider defaults (`model`, `team`, `auto_model`, `auto_model_order`, `model_providers`, `advisor_model`, `subagent_models`, `recent_providers`) in `~/.config/pcode/profiles/<id>/preferences.json`, falling back to global `preferences.json` when unset.

## Per-repository overrides

A repository's `.pcode/preferences.json` layers over user settings at launch (before worktree creation, so `worktree on` here starts every session in a worktree) and can be committed for the team:

```sh
pcode config project set worktree on    # Writes .pcode/preferences.json
pcode config project list               # Raw project overlay
pcode config project unset worktree
pcode config project reset              # Drop the overlay
```

To stop a cloned repo from running code or picking credentials on your behalf, `project_extensions`, `trusted_projects`, `folder_trust`, `extension_dirs`, `extensions_off`, `extensions_on`, `direnv`, `inherited_secrets`, `mask_env`, `unmask_env`, and all `email_*` keys are **user-only** and ignored in project files. `model` and `subagent_models` are allowed in project files, using only providers you are already signed in to (when a repo sets `subagent_models`, edit it with `pcode config project`).

## Trusting a repository's own code

A repository can ship launch-time code in `.pcode/extensions/*.py` and `.pcode/worktree-setup`. Neither runs until you trust that repository; the first interactive launch prompts:

```text
pcode: /path/to/repo ships code that runs at launch with your permissions: .pcode/worktree-setup
Trust this repository? [y/N]
```

Answering `y` saves the repository's primary checkout in `trusted_projects` (covering all its worktrees); `n` skips launch code for that run. `--print` skips untrusted repos automatically. Revoke with `pcode config unset trusted_projects`, or set `project_extensions on` to trust every repo on the machine.

## Settings reference

Every key works with `pcode config set KEY VALUE` and `/config set KEY VALUE`.

### Models and providers

| Key | Built-in default | Values |
| --- | --- | --- |
| `model` | `null` (offline preview) | Model name, normally `provider:model` |
| `auto_model` | `off` | Start new sessions on [Auto](providers.md#auto-pick-by-remaining-budget), which picks a model by remaining subscription budget; set by `/model auto --save` |
| `auto_model_order` | empty | Models Auto picks from, best first, comma-separated (`/auto order`); empty uses your saved model, then one per other subscription |
| `team` | unset | Compatibility: [`/team`](model-teams.md#model-teams) new sessions start on; set by `/model team:NAME` (prefer [Sub-agents](subagents.md)) |
| `effort` | `default` | `low`, `medium`, `high`, `xhigh`, `default` (fallback for models without a level saved by `/effort LEVEL --save`) |
| `conductor_model` | empty | Model for Pcode.app's global Conductor (`⌥⌘K`); empty falls back to `model`. User-only |
| `conductor_effort` | `default` | `low`, `medium`, `high`, `xhigh`, `default` for global Conductor. User-only |
| `conductor_profile` | empty | Account profile ID for global Conductor; empty uses Default. User-only |
| `default_projects_dir` | `~/Projects` | Base directory where Conductor's `create_project` places new projects when `path` is omitted. User-only |
| `model_providers` | empty | `,`-separated providers listed in `/model`; empty shows all active providers |
| `claude_idle_processes` | `1` | Warm [`claude:`](providers.md#claude-code-provider) CLI processes kept per session (`0` stops after each turn; dropped under memory pressure) |
| `claude_idle_total` | `3` | Max warm `claude:` CLI processes kept across all sessions on this machine. User-only |
| `claude_idle_minutes` | `10` | Minutes an idle `claude:` CLI process stays warm |
| `antigravity_idle_minutes` | `10` | Minutes an idle `antigravity:` or `grok:` CLI process stays warm (never stopped during background work) |
| `claude_rate_limit_notices` | `on` | `on`, `off` (notify when Claude 5-hour or weekly usage nears/hits a limit and when it resets) |
| `first_event_timeout` | `300` | Seconds before a silent request is abandoned and retried (`0` disables; not applied to `claude:`, `antigravity:`, or `grok:`) |
| `stream_idle_timeout` | `300` | Seconds a live stream may stall between events before retry (`0` disables; not applied to `claude:`, `antigravity:`, or `grok:`) |
| `retry_attempts` | `3` | Automatic retries after dropped connections or streamed overloads (`0` disables; see [retries](sessions.md#retries-and-continue)) |

### Editor and keys

| Key | Built-in default | Values |
| --- | --- | --- |
| `send_mode` | `steering` | `steering`, `queue`, `interrupt` (what Enter does mid-turn; see [sending while working](commands.md#sending-while-the-agent-is-working)) |
| `editing_mode` | `emacs` | `emacs`, `vi` (terminal prompt and Pcode.app composer; see [vi editing](keybindings.md#optional-vi-editing)) |
| `vi_key_prefix` | `off` | Vi normal-mode leader: `<space>` or a single printable character (requires restart; see [Use Space as the vi leader](keybindings.md#use-space-as-the-vi-leader)) |
| `vi_escape_sequence` | `escape` | Additional printable sequence without spaces (e.g. `jj`) to leave vi insert mode (requires restart; see [vi editing](keybindings.md#leave-insert-mode-with-jj)) |
| `vi_wrapped_rows` | `on` | `on`, `off` (vi `j`/`k` move by wrapped row like `gj`/`gk`; requires restart) |
| `key_prefix` | `ctrl` | Direct Ctrl chords (`ctrl`) or a leader such as `ctrl+b`, `ctrl+space`, `f2`, `"ctrl+x ctrl+p"` (requires restart; see [prefixes](keybindings.md#prefixes-and-action-menus)) |
| `popup_mouse` | `on` | `on`, `off` (capture mouse clicks, wheel, and drag-to-copy in popups; see [selecting text](commands.md#selecting-and-copying-text-in-popups)) |
| `tips` | `on` | `on`, `off` (rotating feature tips above the editor in new sessions) |
| `btw_auto_open` | `on` | `on`, `off` (auto-open the viewer when a [side answer](side-questions.md) is ready) |
| `popup_view` | `auto` | `auto`, `popup` (`auto` uses Pcode.app native overlays, floating `/` and `@` menus, and the `/btw` drawer; `popup` forces full-screen terminal popups) |

### Scrollback and display

| Key | Built-in default | Values |
| --- | --- | --- |
| `theme` | `auto` | `dark`, `light`, `auto` (matches the terminal's background, or dark if it can't tell) |
| `syntax_dark` | `terminal` | `terminal` or a Pygments style for the dark palette |
| `syntax_light` | `terminal` | `terminal` or a Pygments style for the light palette |
| `spinner` | `dots` | Status row spinner: Rich name (`dots`, `line`, `point`) or Kitty smooth style (`helix`, `gyro`, `octa`, `swept`, `dual`, `orbit`, `wave`, `comet`). Next launch |
| `tool_spinner` | `arc` | Spinner for running tool rows and terminal waits. Next launch |
| `smooth_spinner` | `auto` | `auto`, `off` (Kitty Graphics Protocol smooth spinners in Ghostty/kitty outside tmux; next launch) |
| `show_thinking` | `scrollback` | `off`, `activity-panel`, `scrollback` (`/show-thinking` or Ctrl+T) |
| `thinking_max_lines` | `10` | Max thinking rows in `activity-panel` mode, or a screen fraction (`0.2`). Next launch |
| `show_edits` | `on` | `on`, `off` (show file edit diffs in scrollback; Ctrl+Z or `/show-edits`) |
| `live_edits` | `off` | `on`, `off` (preview edits while the model streams them; applies immediately) |
| `diff_renderer` | `delta` | `delta`, `rich` (see [diffs with delta](transcript.md#diffs-with-delta)) |
| `delta_args` | empty | Shell-quoted flags passed to delta (git config is ignored) |
| `diff_dedent` | `on` | `on`, `off` (strip common hunk indentation; see [diffs with delta](transcript.md#diffs-with-delta)) |
| `diff_layout` | `unified` | `unified`, `side-by-side`, `auto` (`auto` splits at >= 180 columns) |
| `show_commands` | `off` | `off`, `activity-panel`, `scrollback` (Ctrl+G or `/show-commands`; see [command output](transcript.md#command-output-in-scrollback)) |
| `group_tools` | `on` | `on`, `off` (fold consecutive tool calls into one line; Ctrl+] or `/group-tools`; see [grouping tool calls](transcript.md#grouping-tool-calls)) |
| `command_scrollback_lines` | `20` | Output rows per mirrored command block |
| `command_preview_lines` | `10` | Rows or screen fraction (`0.25`) for live command preview |
| `tool_error_scrollback` | `off` | `on`, `off` (show full failed-tool diagnostics in scrollback) |
| `error_scrollback_lines` | `20` | Max wrapped lines per error notice in scrollback |
| `show_activity` | `on` | `on`, `off` (show the [activity panel](commands.md#activity-panel); Ctrl+O or `/show-activity`) |
| `show_tasks` | `on` | `on`, `off` (show the task list in the activity panel; `/show-tasks`) |
| `autohide_tasks` | `on` | `on`, `off` (hide the task list between turns; `/autohide-tasks`) |
| `tasks_min_rows` | `30` | Auto-hide activity panel below this pane height (`0` disables; applies immediately) |
| `tasks_min_columns` | `100` | Auto-hide activity panel below this pane width (`0` disables; applies immediately) |
| `show_hints` | `on` | `on`, `off` (show compact help hint at the prompt; applies immediately) |
| `attach_tasks` | `on` | `on`, `off` (draw tasks inside the editor box; applies immediately) |
| `attach_activity` | `on` | `on`, `off` (draw thinking inside the editor box; applies immediately) |
| `tool_glyphs` | `auto` | `auto`, `on`, `off` (symbol prefixes on activity-panel tool rows; applies immediately) |
| `glyphs` | `auto` | `auto`, `nerd`, `unicode`, `ascii` (see [symbols and colors](terminal.md#symbols-and-colors); next launch) |
| `color_depth` | `auto` | `auto`, `truecolor`, `256` (`NO_COLOR` and `PROMPT_TOOLKIT_COLOR_DEPTH` win; next launch) |
| `tool_max_lines` | `3` | Max recent tool calls shown in the activity panel (applies immediately) |
| `tool_linger_seconds` | `10` | Seconds finished tool calls linger in the activity panel (`0` keeps until pushed out; applies immediately) |
| `task_style` | `status` | `status` (shade text by status), `icons` (colored icons only; applies immediately) |
| `frame_style` | `shaded` | `shaded`, `borders` (falls back to `borders` without 24-bit color; applies immediately) |
| `tasks_max_height` | unset | Rows (`20`) or screen fraction (`0.5`) cap for editor box + tasks (applies immediately) |
| `paced_scrollback` | `rows` (`typed` in Pcode.app) | `rows`, `typed`, `off` (see [paced scrollback](transcript.md#paced-scrollback)) |
| `smooth_scroll` | `off` | `auto`, `off` (experimental: new rows glide into view instead of jumping up a line at a time; needs a kitty newer than 0.51.1, or a terminal that supports pcode's own smooth-scroll protocol, outside tmux, with `paced_scrollback` not `off`; next launch) |
| `reader_park` | `off` | `on`, `off` (experimental, same terminals: stop a new answer after its first page so its start stays in view; next launch) |
| `regenerate_on_resize` | `on` | `on`, `off` (rebuild scrollback after terminal resize; next launch) |
| `transcript_max_chars` | `2000000` | Retained transcript character budget for redraw and resume (next launch) |
| `cache_notices` | `on` | `on`, `off` (footer note on prompt-cache drops; see [prompt cache notices](context.md#prompt-cache-notices)) |
| `terminal_progress` | `auto` | `auto`, `on`, `off` (terminal [tab progress bar](terminal.md#progress-bar); OSC 9;4) |
| `desktop_notifications` | `on` | `on`, `off` (desktop notification when a background session finishes; OSC 9) |
| `terminal_title` | `on` | `on`, `off` (set terminal [tab title](terminal.md#tab-and-pane-titles) to session name; OSC 0) |
| `session_naming` | `on` | `on`, `off` (generate an automatic [session title](sessions.md#session-titles) on first turn) |

### Tools and sub-agents

| Key | Built-in default | Values |
| --- | --- | --- |
| `web_search` | `auto` | `auto`, `native`, `local`, `off` (Exa first, provider first, local tools only, or all web tools off; see [web search](tools.md#web-search)) |
| `web_fetch` | `auto` | `auto`, `native`, `local` (provider-native fetch when verbatim, any native fetch including Claude summaries, or local `get_page`) |
| `job_wake` | `on` | `on`, `off` (start a turn when a backgrounded shell job finishes while idle; see [shell jobs](tools.md#shell-jobs)) |
| `tool_retries` | `3` | Validation retries per turn for malformed tool arguments |
| `strict_tools` | `on` | `on`, `off` (Anthropic strict tool use on `edit_file`) |
| `subagent_models` | empty | `,`-separated models suggested to `delegate_task` ([`/subagents`](tools.md#sub-agents-on-other-models); `/reload` to apply) |
| `advisor_model` | unset | Stronger model the session can consult ([`/advisor`](model-teams.md#advisor)) |
| `worker_concurrency` | `0` | Legacy fallback for max concurrent built-in workers when `max_concurrent` in [`agents.json`](#sub-agents-agentsjson) is unset (`0` = unlimited; `/reload` to apply) |
| `manager_token_budget` | `0` | Legacy fallback worker token cap for [manager mode](manager.md) when `token_budget` in [`agents.json`](#sub-agents-agentsjson) is unset (`0` = unlimited) |
| `tool_output_mode` | `spill` | `spill`, `truncate`, `off` (see [tool output limits](context.md#tool-output-limits)) |
| `tool_output_threshold` | `10000` | Characters that trigger spill or truncation |
| `tool_output_preview_chars` | `1000` | Preview characters shown for spilled output; while unset, command output fills the threshold instead |
| `tool_output_max_chars` | `4000` | Truncation budget (and fallback if spilling fails) |
| `tool_output_strategy` | `head_tail` | `head`, `tail`, `head_tail` (truncation only) |
| `tool_output_retention_hours` | `0` | Prune spill files older than N hours (`0` keeps forever) |

### Context

| Key | Built-in default | Values |
| --- | --- | --- |
| `autocompact` | `on` | `on`, `off` |
| `autocompact_tokens` | unset | Token cap (e.g. `200k`, minimum `50k`) for automatic compaction; unset compacts at 400k, or near 90% of a smaller window |
| `autocompact_in_context` | `on` | `on`, `off`: write automatic summaries from the conversation's warm prompt cache (see [Context compaction](context.md#context-compaction)) |
| `compact_tool` | `on` | `on`, `off`: let the model ask for compaction when it finishes a phase of work (next launch) |

### Sessions and worktrees

| Key | Built-in default | Values |
| --- | --- | --- |
| `session_host` | `off` | `on`, `off` (start sessions in a [background host](sessions.md#background-sessions) by default; `--host`/`--no-host` override once) |
| `session_host_idle_minutes` | `0` | Minutes an idle unattached host stays alive (`0` = 15s, `off` = never stop; see [idle hosts](sessions.md#idle-hosts-stop)) |
| `spare_host` | `on` | `on`, `off` (keep one warm [spare host](sessions.md#host-processes) for fast startup) |
| `live_browser_app` | unset | Path of the browser app pcode runs; unset is Chrome, or Edge without it. Also in [Settings > Browser](app/browser.md#choose-the-browser). User-only |
| `task_board` | `off` | `on`, `off` (Pcode.app: add the Board extension, with the sidebar Backlog and `/todo`; also in Settings > Extensions) |
| `worktree` | `off` | `on`, `off` (start new git sessions in `.worktrees/` worktrees) |
| `sandbox` | `off` | `on`, `off` (start new sessions sandboxed; `--sandbox`/`--no-sandbox` override once, `/sandbox on|off` toggles live) |
| `direnv` | `on` | `on`, `off` (load each folder's allowed `.envrc` for [agent commands](guide/shell.md#direnv)). User-only |
| `inherited_secrets` | `mask` | `mask`, `withhold` (hide [inherited keys](guide/sharing-secrets.md#keys-already-in-your-environment) in output, or also keep them from commands that don't ask). User-only |
| `mask_env` | empty | `,`-separated variables always treated as secret. User-only |
| `unmask_env` | empty | `,`-separated variables never treated as secret. User-only |
| `worktree_exit` | `ask` | `ask`, `merge`, `keep` (handling of unmerged commits when leaving a session worktree) |
| `worker_isolation` | `off` | `on`, `off` (give built-in workers their own worktrees; also requires effective `worktree=on`) |

### Email remote control

Settings for [`pcode --email-listen`](email.md). All are user-only.

| Key | Built-in default | Values |
| --- | --- | --- |
| `email_owner` | unset | Gmail address allowed to control pcode by email (`pcode --email-setup`) |
| `email_mcp` | `off` | `on`, `off` (enable default MCP servers in email-started sessions; they run outside the sandbox) |
| `email_turn_minutes` | `30` | Wall-clock minutes per email turn (`0` = no limit) |
| `email_turn_requests` | `100` | Model requests per email turn, sub-agents included (`0` = no limit) |
| `email_turn_tool_calls` | `100` | Tool calls per email turn, sub-agents included (`0` = no limit) |
| `email_concurrent_sessions` | `2` | Max concurrent active email sessions |
| `email_max_sessions` | `20` | Max sessions one `--email-listen` process may start |
| `email_session_inputs` | `20` | Max queued emails per session |
| `email_max_inputs` | `100` | Max queued emails across all sessions |

### Repository instructions, skills and extensions

| Key | Built-in default | Values |
| --- | --- | --- |
| `repo_context_walk_up` | `on` | `on`, `off` (inherit ancestor `AGENTS.md` / `CLAUDE.md` files) |
| `repo_context_nested` | `off` | `off`, `pointer`, `contents` (discover nested instructions during file-tool traversal) |
| `skill_commands` | `prefix` | `prefix`, `bare`, `both`, `off` (slash-command naming for skills) |
| `skill_dirs` | `~/.agents/skills:.agents/skills` | `:`-separated skill search directories (relative entries resolve against workspace) |
| `project_extensions` | `off` | `on`, `off` (`on` trusts every repo's `.pcode/extensions` and `worktree-setup`) |
| `trusted_projects` | empty | `:`-separated trusted repository paths |
| `folder_trust` | `on` | `on`, `off` (treat undecided folders as untrusted until `/trust yes`; user-only) |
| `extension_dirs` | empty | `:`-separated extra extension directories |
| `extensions_off` | empty | `,`-separated disabled extension names |
| `extensions_on` | empty | `,`-separated enabled opt-in extension names |

### Diagnostics

| Key | Built-in default | Values |
| --- | --- | --- |
| `debug` | `off` | `on`, `off` (write request fingerprints alongside cache notices) |
| `profile` | `off` | `off`, `resources`, `cpu`, `memory` (capture session resource profile; see [profiling](https://github.com/aweis89/pcode/blob/master/dev/profiling.md)) |
| `stall_log` | `on` | `on`, `off` (log editor stalls >= 150 ms to `~/.local/state/pcode/stalls.jsonl`) |

## Code highlighting styles

`syntax_dark` and `syntax_light` choose colors independently for the dark and light palettes (`/syntax NAME` sets and saves the active palette's choice).

Both default to `terminal`, which uses your terminal's own ANSI palette across scrollback, code blocks, and UI chrome. Any Pygments style name (such as `dracula`, `gruvbox-dark`, `monokai`, `nord`, `one-dark`, `solarized-dark`, or light styles like `github`, `gruvbox-light`, `solarized-light`, `tango`, `xcode`, plus any installed Pygments plugin) switches scrollback and UI chrome to pcode's palette derived from that style.

Run `/theme-preview` (or `pcode --theme-preview`) to see a live gallery of every installed style against your terminal background.

## Notes

- Custom deployments without a catalog entry can pass `PCODE_CONTEXT_WINDOW` for compaction and footer display (see [Context compaction](context.md#context-compaction)).
- If `preferences.json` is malformed, normal startup falls back to defaults, while `pcode config` refuses to overwrite it until you fix it (`pcode config path` prints its location).
- Set `PCODE_NO_UPDATE_CHECK=1` to disable startup release-update notices.
