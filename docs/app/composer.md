# The composer

The native composer sits at the bottom of every session pane. It pairs a multiline macOS text editor with quick controls for files, slash commands, models, thinking effort, sandbox access, and mid-turn steering, plus a status strip above it and a built-in side-thread drawer for second opinions.

![Native composer card with status strip above and toolbar controls below](../assets/screenshots/app/composer-light.png#only-light){ .shot-medium }
![Native composer card with status strip above and toolbar controls below](../assets/screenshots/app/composer-dark.png#only-dark){ .shot-medium }

*The native composer: session title, Plan 4/4 meter, Side and Thinking toggles above; @ File, model, effort, context meter, Full access, and steering controls below.*

## Writing prompts

Start typing in a session pane as soon as you open it. You do not need to wait for the session host to finish connecting; prompts sent while a session is starting or waking queue locally and deliver in order once the host attaches.

The input box starts as a single line (`Message pcode… (⇧↩ for newline)`) and grows upward as lines wrap or you add line breaks, up to roughly a third of the pane height before scrolling internally. Smart quotes, smart dashes, autocorrect, and spell checking are turned off so code snippets, flags, and file paths stay exact.

| Keys | Action |
| --- | --- |
| `Return` | Send the prompt (or accept a highlighted completion row first) |
| `Shift+Return` (`⇧↩`), `Option+Return`, `Ctrl+J` | Insert a newline |
| `Ctrl+Return` | Interrupt the running turn and send immediately (sends normally when idle) |
| `Ctrl+C` | Discard the current draft (undoable with `⌘Z`). With an empty draft during a turn, stop the turn and clear queued messages |
| `↑` / `↓` | On the first or last line (with completion closed), recall earlier or newer prompts |
| `⌘Z` / `⇧⌘Z` | Undo or redo edits |
| `⌘V` | Paste plain text, or attach a clipboard image when the clipboard holds an image and no text |

Standard macOS and Emacs-style text keys (`Ctrl+A`, `Ctrl+E`, `Ctrl+K`, `Ctrl+D` to delete forward) work natively. For the full list of shortcuts, see [keyboard shortcuts](shortcuts.md).

The card border and toolbar reflect what you are typing:

- Starting a line with `!` (such as `!uv run pytest tests/test_discounts.py`) tints the border orange and shows a **Shell** badge so you can tell at a glance it will run in your shell rather than going to the model (see [`!command`](../commands.md#running-a-command-yourself-command)).
- Starting a line with `/` tints the border in the accent color and shows a **Command** badge. Absolute paths like `/tmp/trace.log` stay normal prompts.

### Prompt history and draft persistence

Each session pane keeps its own editor state in memory, so switching sessions in the sidebar preserves your unsent draft, cursor position, and undo stack.

Moving up and down with `↑` and `↓` keeps any edits you make to a recalled line in memory until you send or clear. Pressing `Ctrl+C` discards the draft safely: `⌘Z` brings it back immediately, and any edited unsent text is also stored in history so `↑` recalls it later.

Unsent drafts autosave every 10 seconds, when you close a pane, and when you quit Pcode.app, under `~/.local/state/pcode/drafts/` (or `$XDG_STATE_HOME/pcode/drafts/`). Because Pcode.app shares this directory and format with the terminal editor, the newest 50 unsent drafts appear in `↑` history across both new app panes and terminal sessions. Sending a draft removes its saved file.

If you fork a session while its original turn is still running, the new pane pre-populates its composer with that turn's prompt so you can edit it, switch models, and send.

### Pasting images and dropping files

Prompts stay plain text, and pcode automatically attaches any PNG, JPEG, GIF, or WebP files named in your message (up to 10 images per prompt; see [images in a prompt](../commands.md#images-in-a-prompt) and [images](../context.md#images)).

- Paste a screenshot or copied image with `⌘V`. When the clipboard holds an image and no text, Pcode.app saves it as a PNG in `~/.local/state/pcode/pastes/` (kept for 30 days) and inserts its path at the caret. If the clipboard holds both text and an image (common when copying from a browser or document), `⌘V` pastes the text; run `/paste-image` to insert the image instead.
- Drag and drop files or screenshots straight onto the composer to insert their paths at the caret. Dropping directly from macOS's floating screenshot thumbnail works too: Pcode.app copies the transient image into the pastes folder right away so it does not disappear when the thumbnail dismisses.
- Oversized pasted images (larger than 3.75 MB or 8,000 pixels on a side) are automatically scaled down to 2,000 pixels on their longest side before saving. If an image still exceeds provider limits, a toast explains why and nothing is inserted.

### Vi editing

The native composer supports vi editing when you enable **Vi** in **Settings > Advanced** (or set `editing_mode vi`, along with `vi_escape_sequence`, `vi_wrapped_rows`, and `vi_key_prefix`). Changes in **Settings > Advanced** apply to open composers immediately. It starts in insert mode, shows a block caret in normal mode, returns to insert mode after each send, and reads your `bindings.json` leader mappings on every press. See [Vi editing in Pcode.app](../keybindings.md#vi-editing-in-pcodeapp) for setup and supported motions.

## Files, commands, and inspector references

You can point the agent at workspace files, invoke slash commands, or pull lines and command output straight from the inspector without retyping paths.

![Composer slash-command completion popup anchored above the caret](../assets/screenshots/app/slash-menu-light.png#only-light){ .shot-medium }
![Composer slash-command completion popup anchored above the caret](../assets/screenshots/app/slash-menu-dark.png#only-dark){ .shot-medium }

*Typing / opens inline completion for built-in app commands, session commands, and installed skills.*

![Composer @ file completion popup listing acme-api repository files](../assets/screenshots/app/at-menu-light.png#only-light){ .shot-medium }
![Composer @ file completion popup listing acme-api repository files](../assets/screenshots/app/at-menu-dark.png#only-dark){ .shot-medium }

*Typing @ anywhere in a prompt fuzzy-matches repository files without leaving the keyboard.*

### `@` file completion and the File picker

Type `@` after whitespace anywhere in a prompt to open the inline file menu above the word (email addresses and decorators never trigger it). In a git repository, the list comes from `git ls-files` honoring `.gitignore` (up to 20,000 files); outside git, it walks the directory skipping build and dependency folders. Basename matches rank first, followed by path substring matches and fuzzy matches; a bare `@` lists shallowest files first.

Accepting a match inserts `./path ` (quoted if it contains spaces) so the model can read the file on demand. `@` completion in the composer indexes workspace files rather than code symbols (symbol completion and go-to-definition live in the inspector's source editor; see [files and changes](files.md)).

To browse and fuzzy-search workspace files in a popover instead, click **`@ File`** on the left of the composer toolbar or press `⇧⌘A` to open **Insert File**. Picking a file inserts its `./path ` reference at the caret (replacing any `@fragment` you started typing). Press `⇧⌘A` again or `Esc` to close it.

### `/` slash commands and inline `$model` / `+effort`

Typing `/` at the start of a single-line prompt opens the slash-command menu with built-in app commands, session commands, and installed skills. Typing a space after a command completes its arguments, including dynamic values such as configured MCP servers, running jobs, or `/login provider@` profiles.

Many slash commands open native Pcode.app UI directly: `/help` lists commands in a sheet, `/status` opens the Session info sheet, `/diffs` jumps to the inspector's **Files** tab, `/agents` and `/tools` jump to **Activity**, `/tree` opens the conversation tree, `/jobs`, `/links`, and `/copy` open native pickers or sheets, `/switch` (`/resume`, `/attach`) opens session search, `/usage` opens **Plan Usage**, and `/config` opens Settings (or runs `pcode config` subcommands). Terminal-only layout commands such as `/bind`, `/detach`, `/show-activity`, and `/theme` are omitted from the menu and show a brief toast explaining the app equivalent if typed. See [slash commands](../commands.md#slash-commands) for the full command reference.

You can also type `$` or `+` in a normal prompt (or in `/side` / `/btw`) to complete `$provider:model` IDs and `+effort` levels (`low`, `medium`, `high`, `xhigh`, `default`) inline, overriding the model or thinking effort for that single turn without changing the session's default.

The same keys drive every inline completion menu (`@`, `/`, `$`, `+`):

| Keys | Action |
| --- | --- |
| `↑` / `↓` or `Ctrl+P` / `Ctrl+N` | Highlight the previous or next row |
| `Tab` or `Ctrl+L` | Accept the highlighted row, or the first row if none is highlighted (`Tab` while closed opens completion, or inserts immediately if only one match exists) |
| `Return` | Accept a highlighted row; if nothing is highlighted, send the prompt |
| `Esc` | Close the menu until you edit the text |

### Referencing code and commands from the inspector

When you are reading code, reviewing diffs, or inspecting shell output in the right-hand inspector, you can drop exact references into the composer without copy-pasting:

- **Diff viewer** (**Files** tab): click a line (or `Shift`-click a range) and click **Reference (`⌘L`)** in the floating bar or press `⌘L` to insert `@path:Lstart-Lend` into the composer and focus it.
- **Source editor** (**Files** tab): press `⌘L` (or choose **Reference in Prompt** from the `…` menu) to insert `@path` or `@path:Lstart-Lend` for the current cursor or selection.
- **Activity tab** (**Tools**): expand any shell command, background job, or MCP tool call and click **Reference** to insert a formatted summary and excerpt (up to 30 lines) into the composer.

See [files and changes](files.md) and [activity and sub-agents](activity.md) for the inspector controls.

## Model, effort, context, and access controls

The toolbar along the bottom of the composer card gives you direct controls for the current session.

![Model popover listing Antigravity, Claude Code, and OpenAI Codex models together](../assets/screenshots/app/model-picker-light.png#only-light){ .shot-compact }
![Model popover listing Antigravity, Claude Code, and OpenAI Codex models together](../assets/screenshots/app/model-picker-dark.png#only-dark){ .shot-compact }

*Press ⌘L to switch across every connected provider — Antigravity, Claude Code, and OpenAI Codex — or type any provider:model-id directly.*

### Switching models (`⌘L`)

The model pill shows the current provider and model name (for example, `claude` `claude-fable-5-2` or `openai-codex` `gpt-6-astra`). Click it or press `⌘L` from anywhere in the window (except inside the Files editor or diff viewer, where `⌘L` inserts a line reference) to open the **Model** popover.

The picker lists models across every provider you have signed in to or configured (such as Claude Code, Anthropic, Antigravity, OpenAI Codex, OpenAI, Google, Bedrock, OpenRouter, and Ollama) along with configured [model teams](../model-teams.md#model-teams) and fallback chains, with a checkmark on the active choice. Type to filter by provider or model name, or type any custom `provider:model-id` (or `team:NAME` / `chain:...`) directly and press `Return`. Because the catalog is cached locally, `⌘L` opens immediately even before a new session finishes starting, and picks made before attach apply ahead of your first prompt. See [providers](../providers.md) and [working with many agents](agents.md) for cross-provider setup.

If pcode automatically switches to a fallback model after a rate limit, the model pill tints orange with a turn-down-right arrow. Hover it to see which model it switched from, or click it (`⌘L`) to choose another model.

### Thinking effort (`⌥⌘N` / `⌥⌘P`)

For models that support configurable thinking effort, a brain-icon pill sits beside the model pill displaying the active level (`default`, `low`, `medium`, `high`, or `xhigh`; non-default levels highlight in the accent color).

Click the pill to open the **Thinking Effort** popover (**Default**, **Low**, **Medium**, **High**, **XHigh**) or step through levels from the keyboard:

- `⌥⌘N` increases effort by one step.
- `⌥⌘P` decreases effort by one step.

Stepping from `default` moves relative to `medium` and stops at `low` and `xhigh` without wrapping. You can also run `/effort`.

### Context usage

Once a session has completed a request, the right side of the toolbar displays the latest request's input tokens against the model's working context window, with a thin progress bar underneath. The meter turns orange at 75% full and red at 90% full as a heads-up before compaction (see [context](../context.md)).

### Sandbox and access mode

Beside the context meter sits the access pill: **`Full access`** (neutral shield) or **`Sandbox`** (green shield, or a locked shield when enforced by a remote profile). Click it to open the access popover:

- **Sandbox this session** turns the filesystem and credential sandbox on or off live for this session. When on, writes are restricted to the workspace, caches, and temp directories, credential files are unreadable, and network access remains open. The popover header displays the active backend badge (**Seatbelt** on macOS, **Files only**, or **Locked**).
- **Default for new sessions** persists your choice for future sessions (`sandbox on|off`).
- **Writable roots** (shown while the sandbox is active) lists allowed write paths tagged `session`, `project`, or `global`. Use the **Session / Project / Global** selector and the **Allow path (`~/…` or `/…`)** field (with directory autocomplete) plus **Allow** to grant extra write paths without typing `/allow-writes`.

### Inline approval and recovery cards

When a session needs a decision or hits a recoverable error, an inline card appears right above the status strip so you can handle it without leaving the composer:

- **Command approval**: shows the full scrollable command and lets you approve or deny it once (for example, running a command outside the sandbox).
- **Trust this repository?**: appears on repositories that ship launch-time code you have not trusted yet, with **Trust** and **Not now** buttons.
- **Turn failure or expired sign-in**: offers **Sign in & Continue** (when a provider login expires), **Continue** (`/continue`), **Reopen** (if the session host stopped), or **Dismiss**.

## Steering and queueing mid-turn

You never have to wait for a turn to finish before typing your next instruction. The send-mode pill on the right of the toolbar (`steering` by default) controls what `Return` does while the agent is busy.

![Mid-turn composer status strip showing animated spinner, elapsed time, background jobs pill, and Plan 3/5 progress bar](../assets/screenshots/app/composer-status-strip-light.png#only-light){ .shot-medium }
![Mid-turn composer status strip showing animated spinner, elapsed time, background jobs pill, and Plan 3/5 progress bar](../assets/screenshots/app/composer-status-strip-dark.png#only-dark){ .shot-medium }

*Mid-turn status strip above the composer: animated phase spinner, running jobs pill, Plan progress bar, and Side/Thinking toggles.*

Click the send-mode pill or press `Ctrl+S` to cycle `steering` → `queue` → `interrupt` for your **next message only**. A one-off override displays `(once)` (accent-tinted; `interrupt` tints orange) and returns to your saved default as soon as you send. Change the default with `pcode config set send_mode steering` (or `queue` / `interrupt`).

| Mode | What happens when you press `Return` mid-turn |
| --- | --- |
| `steering` (default) | Delivers your message at the next model request after tools already in flight finish. If the turn is waiting on a shell command, the wait ends and hands the model a background job handle so it sees your steering right away. Runs as a follow-up turn if the current turn finishes first. |
| `queue` | Waits for the current turn to finish, then sends your messages as follow-up turns in order. |
| `interrupt` | Cancels the current turn, clears pending messages, and sends your new message right away. Shell commands the turn was waiting on keep running as background jobs. |

To interrupt and send immediately without cycling the pill, press `Ctrl+Return`.

Pending messages float right above the composer as preview bubbles (up to 3 visible at once, with a `+N more waiting` pill if more are lined up) while the status strip shows counts (`1 steering`, `2 queued`). Steering bubbles show an accented pulsing arrow and **Steering**; queued bubbles show a clock icon and **Queued**.

Preview bubbles are read-only; there is no per-message edit or delete button on individual queued items. To stop a running turn and clear the entire queue:

- Click the red **Stop** button (it replaces the send arrow whenever the composer is empty and a turn is running), or
- Press `Ctrl+C` with an empty composer. If you have text typed in the composer, the first `Ctrl+C` discards only your draft (undoable with `⌘Z` and kept in `↑` history) so one keypress never cancels a turn by accident; press `Ctrl+C` a second time to stop the turn and clear queued messages.

See [sending while the agent is working](../commands.md#sending-while-the-agent-is-working) for full details.

## Status strip above the composer

Directly above the composer card sits a fixed-height status strip that summarizes live session activity without shifting the transcript.

- **Spinner, phase, and elapsed timer (left)**: while a turn is running or starting, the left side displays an animated spinner, the current phase (`Waiting for model`, `Thinking`, `Working`, `Running…`, `Responding`, and so on), and an elapsed timer once a phase passes one second. Click the spinner or phase label to cycle through eight styles (**Adaptive 3D** by default, **Nebula**, **Filament**, **Mercury**, **Glyphs**, **Harmonic Matrix**, **Astrolabe**, and **Shimmer + Arc**); the first seven morph across waiting, thinking, executing, and responding states and shift to amber during retries or attention states.
- **Idle title or tips (left)**: between turns, the strip shows the last turn's outcome icon (green checkmark, muted minus for cancelled, or red exclamation mark for failed) and the session's title. On a brand-new session with no turns yet, it rotates through usage tips every 10 seconds and pauses while you type (`pcode config set tips off` disables tips).
- **Pending counts**: `N steering` and `N queued` pills while mid-turn messages are waiting.
- **Jobs pill**: `1 job` (or `N jobs`) while background shell jobs are running, or a red `1 job failed` (`N jobs · M failed`) pill if a background job exits non-zero or fails after a turn ends. Click it to clear the alert and jump straight to that job in the inspector's **Activity** tab.
- **`Plan n/m` meter**: shown whenever the agent has a plan, with a size-weighted progress bar underneath (turning green with a checkmark once complete). Click the meter or press `⇧⌘K` to toggle the plan checklist beside the conversation: on a wide pane it docks as a floating **Plan** card in the right gutter beside the transcript; on a narrower pane it opens as a popover anchored to the meter. See [activity and sub-agents](activity.md) for how step states and weights work.
- **MCP pill**: shown whenever MCP servers are configured (or on a config error), displaying `MCP`, `MCP N`, `MCP · N sign-in`, `MCP N · N issues`, or `MCP · error` with a colored status dot. Click it to open the **MCP Servers** popover, where you can toggle servers on or off for this session, click **Enable All**, **Sign In**, **Retry**, or **Cancel**, open each server's `…` menu (**Start on by default** / **Don't start by default**, **Retry connection**, **Sign Out & Disable**), or click **Open mcp.json** (see [MCP](../mcp.md)).
- **`Side` pill**: always visible in regular sessions (not shown in [Conductor](conductor.md), where side threads are not supported). Shows `Side`, `Side · N` for multiple threads, `Side · N running`, or `Side · N ready`, highlighting orange when open or active. Click it or press `Ctrl+Q` to open or close the side-thread drawer.
- **`Thinking` toggle**: pinned to the far right edge with an eye icon. Click it (or run `/show-thinking`) to show or hide the model's thinking blocks in the transcript immediately.

## Side threads for a second opinion

Suppose your main session on Claude is halfway through refactoring `acme-api`'s discount calculator, and you want a second opinion from another model (say `openai-codex:gpt-6-astra` or `antigravity:gemini-4-neon`) on whether a rounding rule breaks partial refunds. You do not need to pause the turn or clutter the main history. Open a side thread instead.

Side threads are built in to every regular session pane (no experimental flag required). They start from a snapshot of the current conversation up to its last completed step, run in parallel without interrupting the main turn, and stay out of the main conversation until you decide to bring a conclusion back.

![Native side-thread drawer open beside the main session with its own mini-composer, Summarize, and Merge actions](../assets/screenshots/app/side-thread-light.png#only-light)
![Native side-thread drawer open beside the main session with its own mini-composer, Summarize, and Merge actions](../assets/screenshots/app/side-thread-dark.png#only-dark)

*The /side drawer docked beside the main conversation with its own reply box, model and effort pickers, and one-click Summarize and Merge.*

### Starting and running a second opinion

You can open a side thread in three ways:

1. Click the **`Side`** pill in the status strip, press `Ctrl+Q`, or send a bare `/side` (or `/btw`) in the main composer. With no side threads yet, the drawer opens on **New side thread** ready for your first question; otherwise it reopens your last-viewed or newest unread thread.
2. Send `/side QUESTION` (or `/btw QUESTION`) straight from the main composer. To ask a different model or effort inline, include `$provider:model` or `+effort` anywhere in the line (for example, `/side $openai-codex:gpt-6-astra+high does this discount refactor break partial refunds?`). Name up to four models in one command to fan out parallel second opinions at once, each in its own thread.
3. Wait for an in-flight answer in the background: if you close the drawer while a side thread is still running, the `Side` pill counts `running` and `ready` replies and the drawer reopens automatically when an answer finishes without stealing focus from the main composer (disable auto-open with `pcode config set btw_auto_open off`).

On wide panes (820 pt or wider), the side-thread card docks side-by-side on the right so the main transcript and composer stay unobstructed; if the right-hand inspector is open, the side chat sits in the inspector's column. On narrower panes, it floats as an overlay card. Drag its left edge to resize it.

### Going back and forth in the side drawer

While the side drawer is open, the main composer stays dedicated to the main conversation. The drawer has its own multiline mini-composer underneath the side transcript (`Return` sends, `Shift+Return` / `Option+Return` / `Ctrl+J` inserts a newline, and clicking the orange **Stop** button or running `/stop` cancels a running side answer).

Below the side input sit three pills matching the main composer:

- **`@ File`**: opens the **Insert File** picker (inline `@` file completion also works in the side input).
- **Model pill**: opens **Side Model**, letting you pick any configured `provider:model` (or type a custom one) for your next question or follow-up. Leaving it on the conversation's model reuses the main session's prompt cache; switching models runs against the same snapshot with that model's own settings.
- **Effort pill**: opens **Thinking Effort** for the side thread (`Default`, `Low`, `Medium`, `High`, `XHigh`).

You can keep replying back and forth in the side thread while the main agent keeps working beside it. Use the drawer header to manage multiple threads:

- Click the thread title pill (showing `1/N` when you have multiple threads, with an orange dot if another thread has an unread reply) or press `Ctrl+\` to switch threads.
- Click the **`+`** (**New side thread**) button to start a fresh thread beside existing ones.
- Click `>>`, or press `Esc`, `Ctrl+Q`, or `⌘W`, to close the drawer and return focus to the main composer.

### Bringing the result back to the main chat

Once a side thread has a settled answer, two quick-action buttons appear below the side pills (and in the header's `…` **Thread actions** menu alongside **Copy latest answer** and **Stop running**):

- **Summarize** (`/summarize [focus]`): asks the side thread's model to distill the exchange and sends that summary straight to the main conversation as steering. If a turn is running, it joins at the model's next request; if idle, it starts a turn immediately. Use `/summarize` in the side input when you want to steer the summary with focus instructions (for example, `/summarize list only the edge cases to fix`).
- **Merge** (`/merge`): merges the side thread's questions and answers directly into the main conversation when the main session is idle and has not moved on since the thread opened. If the main session has moved on, the thread stays saved as a branch you can inspect or switch to in `/tree` (`⌥⌘3`).

After you keep a thread, a `Summarized` or `Merged` badge appears beside the quick-action buttons. You can also ask in plain words inside the side chat (such as "send the gist of this to main, focusing on the refund check"), and messages delivered from a side thread appear in the main transcript with a `From side thread` header.

Side-chat slash commands (`/summarize`, `/merge`, `/copy`, `/stop`, `/close`, `/side`, `/btw`) complete inline as you type `/`. For context snapshot rules, tool access, multi-model fan-out, and how side threads are saved in the conversation tree, see [Side threads](../side-questions.md).

## Switching back to the terminal editor

Pcode.app uses the native composer by default (`native_composer` is `on`). If you prefer pcode's terminal prompt editor inside app panes instead, turn it off:

```sh
pcode config set native_composer off
```

You can also run `/config set native_composer off` from the composer, or set `PCODE_NATIVE_COMPOSER=0` for a single launch. The change applies to session panes opened afterwards (see [configuration](../configuration.md#sessions-and-worktrees)). In terminal-editor panes, side threads still open in the native drawer beside the pane while the terminal editor sends follow-ups to the open thread.
