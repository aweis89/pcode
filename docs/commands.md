# Commands and keys

## Quick reference

Commands are grouped the same way `/help` lists them. See [Keys and layout](#keys-and-layout), [Activity panel](#activity-panel), [Diff browser](#diff-browser), [Tool-call inspector](#tool-call-inspector), [Popup keys](#popup-keys), and [`!command`](#running-a-command-yourself-command) for interactive controls.

| Group | Commands |
| --- | --- |
| **App** | `/help` (`/commands`), `/config`, `/bind`, `/unbind`, `/quit` (`/exit`) |
| **Model** | `/model`, `/auto`, `/team`, `/chain`, `/effort`, `/persistent`, `/advisor`, `/login`, `/logout`, `/accounts`, `/mcp`, `/env`, `/extensions`, `/subagents`, `/reload` |
| **Session** | `/new`, `/delete`, `/resume`, `/import`, `/open-in-claude`, `/catch-up`, `/rename`, `/attach` (`/switch`), `/fork`, `/restart`, `/stop`, `/detach`, `/compact`, `/autocompact`, `/secret`, `/jobs`, `/continue` (`/retry`), `/worktree`, `/sandbox`, `/todo`, `/trust` |
| **Inspect** | `/status`, `/usage`, `/tools`, `/diffs`, `/links`, `/copy`, `/paste-image`, `/tree`, `/btw` (`/side`), `/agents` |
| **Display** | `/show-activity`, `/show-tasks`, `/autohide-tasks`, `/show-thinking`, `/show-edits`, `/show-commands`, `/group-tools`, `/expand-command`, `/theme`, `/syntax`, `/theme-preview`, `/redraw` |
| **Extensions** | `/plan`, `/manager`, `/memory`, `/reflect`, `/browser`, `/allow-writes`, `/ponytail`, `/skill:NAME` |

## Slash commands

Type `/` to open the command menu, narrow it by typing, and press Enter to accept or run. In Pcode.app (`popup_view auto`), `/` and `@` menus float natively over the conversation.

- `/help` (or `/commands`): grouped command list and shortcuts.
- `/work [type [request]]`: list [Work Types](work-types.md), inspect a brief or start tracking an outcome in this session.
- `/add-work-type <description>` and `/work-from-session [focus]`: draft a [project work type](work-types.md#make-your-own-type) from a description or the current conversation.
- `/config [list | diff | path | get KEY | set KEY VALUE | unset KEY | reset | project ...]`: inspect or edit user and project defaults; bare opens the interactive settings editor (or Pcode Settings in Pcode.app). See [Configuration](configuration.md).
- `/bind` and `/unbind KEY`: map any slash command, extension command, or built-in `@action` to a prompt key, or disable a default. See [Keybindings](keybindings.md).
- `/login [claude|openai-codex|antigravity|grok|google-cloud|PROVIDER@PROFILE]` and `/logout [openai-codex|PROVIDER@PROFILE]`: sign in via browser (defaults to the current model's provider, or `claude`), or save a named account profile (works for API providers too, e.g. `/login anthropic@personal`). `claude` and `openai-codex` logins also work mid-turn without interrupting a running job; `antigravity` needs an idle session. See [Signing in](providers.md#signing-in).
- `/accounts`: list saved named accounts and profiles.
- `/chain [list | add NAME MODEL ... | show NAME | remove NAME | use NAME]`: manage named cross-provider rate-limit fallback chains (`chain:NAME`). See [Fallback chains](providers.md#fallback-chains-sub-agents-and-advisor).
- `/model`: searchable picker for configured providers, fallback chains (`chain:NAME`), and model teams (`team:NAME`). Keeps the conversation and applies from the next request even mid-turn. Changes this session only; `/model NAME --save` (or `/model --save` for the model in use) also makes it the default for new sessions.
  - **One-turn inline override:** put `$PROVIDER:MODEL` anywhere in a prompt (with optional `+EFFORT`, such as `fix this $openai:gpt-5+high`) or a bare `+EFFORT` word. That turn runs on that model/effort and the next prompt returns to the conversation's model. `$` autocompletes model names. Unmatched `$` tokens (`$HOME`, `$opus`) stay literal text. One-turn overrides queue as their own turn rather than steering a running turn, start without the conversation's prompt cache, and skip automatic compaction.
- `/auto [status | use [--save] | off | order MODEL ...]`: what each subscription has left and which model [Auto](providers.md#auto-pick-by-remaining-budget) would pick; use it here, keep its pick as your own, or change its order.
- `/team [list | add NAME LEAD WORKER | show NAME | remove NAME | use NAME | off]`: compatibility command for named lead-plus-worker [model teams](model-teams.md#model-teams) (for new setups, see [Sub-agents](subagents.md)).
- `/effort [low|medium|high|xhigh|default|persistent] [--save]`: set this session's reasoning effort, and with `--save` the model's default ([details](providers.md#reasoning-effort)).
- `/persistent [on|off]`: toggle GPT-6.3 Astra's persistent reasoning for this session. `/persistent on` is equivalent to `/effort persistent`.
- `/advisor [MODEL|off] [--save]`: set a stronger model the session's model can consult on hard decisions ([details](model-teams.md#advisor)).
- `/mcp [list | enable NAME [--save] | enable-all | disable NAME [--save] | logout NAME]`: manage [MCP servers](mcp.md).
- `/env [list | set NAME [--shell] | unset NAME | shell NAME on|off]`: manage the current profile's [variables and secrets](configuration.md#profile-variables-and-secrets); `set` prompts masked.
- `/extensions [list | on NAME | off NAME]` and `/reload`: toggle extensions and reload them without losing the conversation ([Extending pcode](guide/extending.md)).
- `/subagents [MODEL ...|off]`: standing list of extra models `delegate_task` can pick from (any `provider:model` still works on demand). See [Sub-agents on other models](tools.md#sub-agents-on-other-models).
- `/tools [failed|edits]`: open the [tool-call inspector](#tool-call-inspector).
- `/diffs`: open the [diff browser](#diff-browser) to review session changes, mark review checkpoints (`Ctrl+A`), and attach inline notes (`Ctrl+N`) to send back to the agent. In Pcode.app, `/diffs` opens the inspector's [Files tab](app/files.md) in Diff mode.
- `/links`: searchable picker of URLs from prompts, replies, and tool results (newest first). Enter opens in your browser; **Ctrl+T** toggles tool links.
- `/copy`: copy a prompt, response, quote, or fenced code block from the active branch. When a turn ends on a short last word after a longer answer, **Full answer** copies that answer whole. Quotes copy without `>` markers and unwrap soft line breaks; code blocks copy without a trailing newline. When the only response is plain text, `/copy` copies it straight away without opening the chooser. **Ctrl+Y** with an empty editor runs `/copy`.

  ![/copy with a code block selected: the Conversation pane highlights the block Enter copies](assets/screenshots/copy.svg)

- `/paste-image`: save the clipboard image to disk and insert its path into your draft. See [Images in a prompt](#images-in-a-prompt).
- `/status`: current model, workspace, session path, token totals, loaded instructions/skills/extensions, and a breakdown of per-request [prompt overhead](context.md#where-the-fixed-prompt-goes).
- `/usage [claude|openai-codex|antigravity|grok|all]`: check 5-hour/weekly/monthly plan limits and spend for subscription providers (no admin key needed; plain API keys aren't covered). For ChatGPT, live meters come from a matching `codex login` when available, otherwise ChatGPT settings guidance is shown.
- `/worktree [status|merge|resolve|finish|remove|list|clean]`: manage this session's git worktree ([details](workspace.md#one-git-worktree-per-session)).
- `/sandbox [on|off|default on|default off]`: inspect or toggle the filesystem and shell sandbox live for this session, or change the default for new sessions. See [Tool permissions](tools.md#tool-permissions).
- `/todo [TITLE]`: open **Project Tasks** to browse, start, or take Backlog tasks in this session, or pass a title to file a new task directly. In Pcode.app, add the **Board** extension first. See [Task Board](app/board.md).
- `/trust [yes|no|reset]`: inspect or update whether this repository's `.pcode/extensions` and `worktree-setup` are trusted. See [Repository trust](configuration.md#trusting-a-repositorys-own-code).
- `/allow-writes [--project|--global] [PATH]`: grant write access outside the workspace for this session, this repo, or every session; bare shows the current sandbox policy.
- `/plan [request|status|off]`: discuss a change and maintain a written plan in `.pcode/plans/` before implementing. Approve in chat to start implementing.
- `/manager [on [request]|off|status]`: legacy coordinator mode that adds `.pcode/manager/` memory (`decisions.md`, `lessons.md`). Automatic review gates for linked plan steps and delegation policy now work without `/manager` via [Sub-agents](subagents.md) (`/extensions off manager` disables the extension). See [Manager mode (legacy)](manager.md).
- `/memory [approve|decline|undo|delete ID]`: see and manage what sessions remember. See [Memory shared between sessions](workspace.md#memory-shared-between-sessions-memory).
- `/reflect [--project|--all] [focus]`: turn session friction into concrete diffs for instructions, skills, or extensions. See [Learning from a session](workspace.md#learning-from-a-session-reflect).
- `/browser`: in Pcode.app, show or hide [the browser you share with the agent](app/browser.md). In the terminal, see [browser commands](tools.md#browser-per-conversation).
- `/ponytail [lite|full|ultra|off|status]`: opt-in minimal-diff discipline ruleset ([Ponytail](workspace.md#ponytail-opt-in)).
- `/continue` (alias `/retry`): resume a failed or cancelled turn from its last checkpoint without sending a new message; finished tool calls are not re-run.
- `/secret [NAME [HOST ...] | forget NAME]`: share a password or key the agent can use but not see; the value is asked for with a masked prompt. See [Sharing secrets](guide/sharing-secrets.md).
- `/jobs [stop ID|stop all|watch ID|unwatch]`: inspect and control background shell jobs; bare opens a popup (**Ctrl+W** watches output in the preview, **Ctrl+K** stops). See [Shell jobs](tools.md#shell-jobs).
- `/compact [focus]` and `/autocompact [on|off|TOKENS|auto]`: summarize older context or cap automatic compaction (for example `/autocompact 200k`, minimum 50k; works mid-turn). See [Context compaction](context.md#context-compaction).
- `/new [PROMPT]`: start a fresh saved session. With `PROMPT`, spawns a new [background session](sessions.md#background-sessions) working on it while this terminal stays put, even mid-turn.
- `/delete`: permanently delete the current saved session and start fresh.
- `/resume`: search and resume saved sessions in place.
- `/import`: copy a Claude Code, Antigravity, Grok Build or Codex session into pcode. `/open-in-claude` continues this one in Claude Code, and `/catch-up` brings back what was added there. See [continuing a session from another tool](sessions.md#continuing-a-session-from-another-tool).
- `/rename [NAME | -]`: name the current session (`-` clears it). Bare `/rename` asks the model to title it from the full conversation in the background, replacing the automatic [session title](sessions.md#session-titles).
- `/attach [HOST | -]` (alias `/switch`): switch to another running [background session](sessions.md#background-sessions); `-` (or **Ctrl+^**) flips back to the previous one.
- `/fork [PROMPT]`: copy this conversation into a background host and, in git, its own worktree. With `PROMPT`, the copy starts working in the background while this terminal stays here. Bare `/fork` switches to the copy; run **mid-turn**, the copy opens idle just before the active turn with that turn's prompt loaded in the editor so you can edit it, switch models, or send it again ([forking on purpose](sessions.md#forking-a-session-on-purpose)).
- `/restart [all]`: restart this host (or every host on older code) on the currently installed pcode without losing the conversation.
- `/stop`: stop this background host and quit (same as Ctrl+D or `/quit`).
- `/detach`: leave a hosted session running in the background and quit (`pcode --attach` returns). In a local terminal session, moves it into a host first and stays attached.
- `/tree`: browse and fork from any earlier prompt or response in the [conversation tree](conversation-tree.md).
- `/btw MESSAGE` (alias `/side`): open a [side thread](side-questions.md) against the current context without interrupting or queueing the main turn. Supports inline `$PROVIDER:MODEL+EFFORT` overrides; bare `/btw` or **Ctrl+Q** opens the viewer (or drawer in Pcode.app).
- `/agents [off|auto|prefer|inherit | model same|inherit|SPEC [--save] | effort LEVEL [--save] | status]`: bare `/agents` opens the [Sub-agent Overview](app/agents.md#sub-agent-overview) in Pcode.app. In the terminal it opens the live worker dashboard with status, tokens, plan, and tool calls (**Ctrl+T** toggles reasoning, `a` answers a worker's question, `m` messages a worker, `r` reads its report). With arguments, inspects or overrides this session's [sub-agent policy](subagents.md) (`off`/`auto`/`prefer`/`inherit` for usage, `model same|inherit|SPEC` for its worker model, `effort LEVEL` for how hard workers think, `--save` to use either in new sessions too, `status` for effective settings).
- `/skill:NAME [text]`: invoke a discovered skill ([Skills as slash commands](workspace.md#skills-as-slash-commands)).
- `/theme [light|dark|auto]` and `/syntax [NAME]`: switch the light/dark palette (`auto` follows terminal appearance changes live) and syntax colors (`terminal` uses your terminal's ANSI palette; any Pygments style switches to pcode's palette and rebuilds scrollback). `/theme-preview` (`pcode --theme-preview`) prints a gallery of every installed style. See [Code highlighting styles](configuration.md#code-highlighting-styles).
- `/redraw`: rebuild retained scrollback at the current width ([Regenerating the terminal transcript](transcript.md#regenerating-the-terminal-transcript)).
- `/quit` (alias `/exit`): cancel any running turn, wait for cleanup, and exit.

Display toggles (`/show-thinking`, `/show-activity`, `/show-tasks`, `/autohide-tasks`, `/show-edits`, `/show-commands`, `/group-tools`) are covered in [The transcript](transcript.md) and [Activity panel](#activity-panel).

### File references with `@`

Type `@` anywhere in a prompt to insert a workspace-relative file path (`./src/pcode/ui.py`). Matches any part of the path, prioritizing filename matches, and shows file size. Only the path is sent, so the model decides whether to read it (images are attached automatically; see below). Candidates respect `.gitignore` in git repos, or ripgrep ignore rules elsewhere, refreshing every few seconds.

### Images in a prompt

Naming a PNG, JPEG, GIF, or WebP file in a prompt attaches the image automatically (up to 10 per prompt, 3.75 MB / 8000 px max per image):

```text
the header in ./tmp/shots/tools.png is clipped, why?
```

- **Type or `@`-complete** a workspace-relative or `~/` path.
- **Drop a file** onto the terminal (quoted or escaped paths both work).
- **Paste from the clipboard** with **Ctrl+V** (or `/paste-image`), which saves the image under `~/.local/state/pcode/pastes/` (kept 30 days) and inserts its path. On macOS, oversized pasted images scale down to 2000 px via `sips`; on Linux, pasting uses `wl-paste` or `xclip`. Over SSH, copy the file across and name its path instead.

Paths inside fenced code blocks are ignored, and `/btw` side questions send the path only. See [Images](context.md#images) for model vision support and request limits.

## Keys and layout

These are the default prompt keys. Use [`/bind`](keybindings.md#managing-bindings) to remap keys or put any slash/extension command on a shortcut.

| Key | Action |
| --- | --- |
| Enter | Send using the active send mode, or accept a selected completion |
| Ctrl+Enter | Interrupt the current turn and send the draft; send normally when idle |
| Ctrl+/ | Browse contextual help (shortcuts listed there work immediately) |
| Ctrl+S | Cycle steering -> queue -> interrupt for the next send only |
| ↓ | Insert a newline when on the last line with nothing to complete or recall |
| Ctrl+J / Shift+Enter | Insert a newline; see [Newlines in tmux](terminal.md#newlines-in-tmux) if Shift+Enter submits |
| Alt+Enter | Insert a newline (Emacs mode only) |
| Tab / arrows | Browse completions and input history |
| Ctrl+L | Open the model picker (or accept a shown completion / history suggestion) |
| Ctrl+N / Ctrl+P | Raise / lower reasoning effort from the next request |
| Ctrl+^ | Switch back to the previous session (`/attach -`) |
| Ctrl+O | Show/hide the [activity panel](#activity-panel) (saves default) |
| Ctrl+T | Choose thinking visibility: `o` off, `a` activity panel, `b` scrollback (saves default) |
| Ctrl+Y | Copy the current draft; with an empty editor, runs `/copy` to choose a response |
| Ctrl+Q | Open or toggle [`/btw`](side-questions.md) side threads (`@side-threads`) |
| Ctrl+\\ | Cycle to the next [`/btw`](side-questions.md#threads-in-a-drawer) thread in the drawer |
| Ctrl+G | Cycle shell command output: off, activity panel, scrollback (`/show-commands`, saves default) |
| Ctrl+V | Paste an image from the clipboard (`/paste-image`) |
| Ctrl+Z | Show/hide edit diffs in scrollback (`/show-edits`, saves default) |
| Ctrl+] | Fold/unfold runs of tool calls (`/group-tools`, saves default) |
| Ctrl+C | Discard non-empty draft (saved in `↑` history); cancel the running turn when empty |
| Ctrl+D | Exit on empty idle input (stopping a hosted session); cancel during a turn |

Setting acknowledgements (toggles, `/theme`, `/syntax`, `/effort`, `/autocompact`) flash briefly above the editor without entering scrollback.

### Shortcut prefix

Action shortcuts default to direct Ctrl chords (`key_prefix ctrl`). To use a leader key (such as `ctrl+b` or `ctrl+space`), remap keys with `/bind`, or enable vi editing in the terminal or Pcode.app, see [Keybindings](keybindings.md#prefixes-and-action-menus) and [Optional vi editing](keybindings.md#optional-vi-editing).

### The editor

The prompt stays usable while the model works, including multiline input, history, `/` commands, and `@` references.

- Ctrl+C saves discarded text in session history, and unsent drafts auto-save to `~/.local/state/pcode/drafts/` (the newest 50 load into history across sessions; sending one removes its file). Delete its file if a discarded draft held sensitive text.
- **Ctrl+Y** copies via `pbcopy`, `wl-copy`, `xclip`, or OSC 52 over SSH (capped at 64 KiB).

## Activity panel

The activity panel shows live turn state around the editor: running and recent tool calls above the box, and the model's newest thought and task list inside it. **Ctrl+O** (`/show-activity`) toggles the whole panel without interrupting work.

![A turn three steps into a four-step plan: its shell calls above the editor box, the quoted thought under the status row, then the task list and the prompt](assets/screenshots/activity.svg)

```text
 √ ✎ acme/orders.py · +1 −1
 ◜ $ python3 -m unittest discover tests
┌─ ⠋ Run shell ───────────────────────────── Tasks 2/4 · ✓ 3 tools · 4s ─┐
│❝ Before running the suite, make sure nothing else reads discount       │
│❝ as a flat amount.                                                     │
├────────────────────────────────────────────────────────────────────────┤
│✔ Find where the discount is applied                                    │
│◜ Run the test suite                                                    │
│○ Note the fix in the README                                            │
├────────────────────────────────────────────────────────────────────────┤
│❯                                                                       │
└────────────────────────────────────────────────────────────────────────┘
```

- Tool rows show the latest 3 calls above the box (`tool_max_lines`, lingering 10s via `tool_linger_seconds`). Use `/expand-command` to unfold a multiline shell command up to half the pane instead of truncating to one line; set `tool_glyphs off` if your font struggles with Unicode tool symbols.
- The status row shows the current phase, elapsed time, plan progress, and tool count. Between turns it shows the session title (or rotating feature tips on a fresh session; disable with `tips off`).
- Thought and tasks sit inside the editor box by default (`attach_activity off` and `attach_tasks off` detach them; `frame_style borders` draws box lines instead of shading).
- Per-part toggles: `/show-thinking` (Ctrl+T), `/show-tasks`, `/autohide-tasks` (hides tasks between turns by default), and `/show-commands` (Ctrl+G). See [The transcript](transcript.md) for scrollback modes.
- The panel hides automatically in small splits (`tasks_min_rows` 30, `tasks_min_columns` 100; Ctrl+O overrides temporarily). Cap total height with `tasks_max_height` (rows or screen fraction like `0.5`).
- Plan edits stream in provisionally as the model writes them and persist across turns and resumes (`/new` clears them).

### Delegated sub-agents

Running `delegate_task` workers appear beneath the active task with a `»` prefix, purpose, elapsed time, phase (`Waiting for model`, `Thinking`, `Working`, `Responding`), and up to three of their own active plan steps:

```text
↺ Fix the flaky login test
└── » investigating the retry path · 12.4s · Working
    ├── ✔ Read the retry code
    ├── ↺ Reproduce the failure
    └── ○ Report back
```

A worker's plan is private to that worker and disappears when it finishes. Use `/agents` for the full live view.

## Status line

The footer below the editor shows workspace/branch, `provider:model`, reasoning effort, context usage (`12.5k/200k`), active send mode, and running job count (`N jobs`).

Used context is the **latest completed request's input tokens** (including cached input), not cumulative session spend (`/status` shows cumulative totals). The working window comes from the provider API when available (Codex, Anthropic) or [Models.dev](https://models.dev/); unknown limits show `?`. When a request reuses much less of the prompt cache than before, a muted `cache miss` or `cache drop` note appears here until your next prompt ([Prompt cache notices](context.md#prompt-cache-notices)).

## Sending while the agent is working

Enter sends using `send_mode` (default `steering`). **Ctrl+S** cycles `steering` -> `queue` -> `interrupt` for the **next send only** (shown as `(once)` in the footer). **Ctrl+Enter** always interrupts and sends immediately.

- **steering** (default): delivers your message at the next model request once in-flight tools finish. A waiting shell command yields a [job](tools.md#shell-jobs) handle and keeps running so your message lands immediately. If the turn finishes first, it runs as a follow-up turn.
- **queue**: waits for the current turn to finish, then sends queued messages in order.
- **interrupt**: cancels the current turn, clears pending messages, and sends the new message once cancellation completes. Any waiting shell command stays alive as a [job](tools.md#shell-jobs) (unlike Ctrl+C, which stops it).

Change the default with `pcode config set send_mode steering|queue|interrupt`.

Most inspection and control commands (`/help`, `/status`, `/tools`, `/diffs`, `/model`, `/effort`, `/autocompact`, `/login claude`, `/login openai-codex`, `/fork`, `/new PROMPT`) work mid-turn; `/model` and `/effort` take effect on the next request. Bare `/new`, `/delete`, `/resume`, and `/logout` require an idle session.

**Cancelling:** Ctrl+D cancels the turn and clears queued messages and slash commands (naming the commands) while keeping your draft. Ctrl+C clears a non-empty draft first, then cancels on a second press. Failed turns clear queued prompts (keeping queued slash commands). Cancelling never undoes tool effects that already ran.

## Running a command yourself: `!command`

Prefix a line with `!` to run a shell command directly in the agent's working directory and environment without calling the model:

```text
❯ !make test
```

Output streams live and mirrors to scrollback (`command_scrollback_lines`); Ctrl+C kills its process group. There is no timeout and no sandbox.

The command and its output are attached to your next message as if the model had called `shell` itself (subject to normal [tool output limits](context.md#tool-output-limits)). A `!command` typed mid-turn waits in the queue and is not sent until you follow up with a prompt, so `!make test` followed by `why did that fail?` works naturally.

## Popup keys

Full-screen popups (`/diffs`, `/tools`, `/links`, `/tree`, `/resume`, `/attach`, `/jobs`, `/agents`, `/btw`, `/status`, `/model`) share the same navigation keys:

| Key | Action |
| --- | --- |
| ↑ / ↓ | Move selection or scroll by line |
| PageUp / PageDown | Scroll by page |
| Ctrl+U / Ctrl+D | Move or scroll by half a page (Ctrl+D never closes a popup) |
| Tab / Shift+Tab | Switch panes |
| Esc / Ctrl+C | Clear search first (where present), or close popup and restore draft |

Searchable popups open with focus in the search box. Popup actions use your [shortcut prefix](keybindings.md#prefixes-and-action-menus) (Ctrl+letter by default, or Cmd+letter in Pcode.app native overlays) and work from any pane:

| Popup | Shortcuts |
| --- | --- |
| `/btw` | `r` reply · `y` copy · `o` link · `s` summarize · `t` merge into conversation · `k` stop |
| `/tools` | `f` search · `x` failures only · `e` edits only · `t` tool filter · `y` copy command · `o` copy output |
| `/diffs` | `f` search focused pane · `s` / `r` next / previous match · `v` next view · `n` note · `a` mark reviewed · `e` open in editor · `g` refresh |
| `/resume` | `f` search · `r` prompts only · `g` all workspaces · `x` archive · `o` other tools · `a` archived (`t` restore, `x` twice to delete) |
| `/attach` | `n` new session · `x` stop (twice; Delete also works with empty search) |
| `/jobs` | `w` watch in preview · `k` stop |
| `/links` | `t` show/hide tool links |
| `/tree` | `y` copy selection, or pick a quote/code block |
| `/agents` | `t` thinking · `a` answer worker · `m` message worker · `r` show report |

Popups capture mouse clicks and wheel scrolling by default (requires `tmux set -g mouse on` inside tmux).

### Selecting and copying text in popups

Drag across any popup pane to highlight and copy on release; double-click copies a word, triple-click copies a wrapped logical line. pcode strips pane borders, quote rails, and soft wrapping when copying, and uses the same clipboard path as **Ctrl+Y**.

To use your terminal's native selection instead, hold Shift (or Option in iTerm2) while dragging, press **Ctrl+Q** (**Ctrl+G** in `/btw`) to toggle mouse capture inside one popup, or set `pcode config set popup_mouse off`.

## Diff browser

`/diffs` shows every changed file from the session in one scrollable view with persistent review checkpoints and inline review notes. Outside a git repository, use `/tools edits`.

![The /diffs browser with an inline review note](assets/screenshots/diffs.svg)

- **In a linked worktree:** shows the entire branch against its merge-base with the main branch (including uncommitted and untracked files, however they were edited).
- **In a shared checkout:** shows changes since the session's starting commit for files touched by this session's file tools or commits (falling back to uncommitted edits if `HEAD` was rebased or switched).

### Views and review checkpoints

Cycle views with **Ctrl+V**:

- **All changes:** the full net session diff (`●` marks files with uncommitted changes).
- **Uncommitted:** changes against `HEAD`.
- **Since review:** only what changed since you last pressed **Ctrl+A** (mark reviewed). `/diffs` opens here whenever new changes exist, so iterative reviews skip already-checked work. Commits and mainline merges do not re-trigger reviewed files.

Review checkpoints are stored as git tree refs under `refs/pcode/sessions/<session id>/reviewed` (invisible to `git log --all`) and cleaned up when the session or worktree is deleted.

### Notes for the agent

Move to any diff line (or a file heading for a file-level comment) and press **Ctrl+N** to attach a note (Enter saves, Esc cancels; Ctrl+N on an existing note edits or deletes it). Closing `/diffs` inserts all notes into your prompt with `path:line` and surrounding diff context, ready to edit or send.

Press **Ctrl+E** to open the file at the current line in `$VISUAL` or `$EDITOR` (reloading on close), or **Ctrl+G** to refresh while the agent keeps writing without losing your place or notes.

**Search and navigation:** opens in the file-path search box (fuzzy matching like `ed_ui` for `edit_ui.py`). Tab switches between file list and diff; **Ctrl+F** searches whichever pane has focus, and **Ctrl+S**/**Ctrl+R** jump between matching diff lines. Files over 2,000 diff lines are clipped; files over 1 MB show counts only.

## Tool-call inspector

`/tools` (or `/tools failed`, `/tools edits`) browses every tool call in the current session, including during a running turn, without re-running anything. Calls are listed newest first, opening in the search box (matches tool names, statuses, and previews).

- **Ctrl+Y** copies the exact command or arguments; **Ctrl+O** copies the output (capped at 64 KiB; uses local clipboard or OSC 52, which needs `tmux set -g set-clipboard on` in tmux).
- **Ctrl+X** filters to failures only, **Ctrl+E** to file edits only, **Ctrl+T** cycles tool names, and **Ctrl+F** focuses search.
- File edits lead with their diff; shell calls show foreground vs. background execution, PID, and formatted command (`shfmt` if on `PATH`); native Anthropic web searches list hit titles and URLs.

Inspector payloads are saved in `transcript.jsonl` (capped at 128 Ki characters per argument or result; `--no-save` sessions cap in-memory payloads at 8 MiB).

## Scrollback and history

pcode renders replies as finished Markdown blocks into your terminal's normal scrollback (only popups use the alternate screen), so native terminal/tmux scrollback, selection, and search work normally. See [The transcript](transcript.md) for diffs, thinking, command output, tool grouping, pacing, and `/redraw`.

## Offline preview

Running `pcode` with no model configured opens an offline preview with canned replies and sample tool activity so you can test keys, popups, and themes without calling a provider.
