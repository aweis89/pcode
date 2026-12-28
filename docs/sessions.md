# Sessions and recovery

Live conversations save automatically on the first submitted prompt. Opening pcode, running commands, or quitting without sending a prompt creates no session.

## Session lifecycle quick reference

| Action | Local session (default) | Hosted session (`--host` or after `/detach`) |
| --- | --- | --- |
| **Lifetime** | Runs in this terminal; ends on quit or close | Runs in a background host; outlives the terminal until [idle](#idle-hosts-stop) |
| **`/detach`** | Moves conversation, worktree, and jobs into a host (stays attached) | Quits this terminal and leaves the host running for `pcode --attach` |
| **`/attach`** | Opens host picker; switching ends this session (refused mid-turn) | Opens host picker; switches views while this host keeps running |
| **`Ctrl+^` (`/attach -`)** | Returns to the previous session (carried on in a host) | Flips between the last two sessions mid-turn without stopping either |
| **`/fork PROMPT`** | Starts a copy in a new host and worktree; moves this session to a host once idle | Starts a copy in a new host and worktree; this terminal stays put |
| **`/resume` / `--continue`** | Reopens a saved session in place (or a copy if open in another local terminal) | Reopens a saved session in a host, or attaches where it already runs |
| **`pcode --attach ID -p`** | — | Sends one prompt or slash command to a running (or stopped) host and detaches |

## Background sessions

Sessions start inside the terminal by default. Run `/detach` to move a saved session (along with its worktree, queued prompts, and running shell jobs) into a headless **session host** while staying attached; mid-turn, the turn pauses at its last checkpoint and resumes automatically in the host. Once hosted, `/detach` again (or closing the terminal) leaves it running in the background. Pass `--host` (or set `session_host on`) to start sessions hosted from the beginning.

```sh
pcode                            # start in this terminal
pcode --host                     # start in a background host
pcode --hosts                    # list running hosts (--json for scripts)
pcode --attach                   # reattach to the newest host in this repo
pcode --attach 3f9c              # reattach by host or session ID prefix
pcode --kill-hosts idle          # stop idle hosts (or: stale, all)
pcode --restart-hosts stale      # restart hosts on older code (or: all)
```

`--kill-hosts idle` stops idle hosts even if a forgotten terminal tab is still attached, preserving unmerged worktrees and unread replies while skipping any host with active work.

Inside a hosted session:

- `/attach` (alias `/switch`) lists running hosts and stopped sessions with unread replies (with forks nested under their parent). Enter attaches or resumes; Ctrl+N starts a new session; Ctrl+X (or Delete) twice stops or dismisses one. `/attach HOST` jumps directly; `/attach -` (**Ctrl+^**) toggles back to the previous session.
- `/new PROMPT` and `/fork PROMPT` launch background hosts while this terminal stays put.
- `/restart` restarts this host on the currently installed pcode without losing the conversation, worktree, or original environment (continuing an in-flight turn from its checkpoint); `/restart all` restarts every stale host.
- If pcode is updated under a running session and that breaks a turn, a session open in Pcode.app restarts on the new version and tries the turn again, once. Elsewhere, the error suggests a restart instead.
- Quitting (Ctrl+D, `/quit`, `/stop`) ends the host and runs normal worktree exit checks; `/detach` leaves the host running until [idle](#idle-hosts-stop).

### Parallel sessions

Hosted sessions run side by side and switch mid-turn without stopping either:

```text
/detach                         # move this session into a host (stay attached)
/fork try the other approach    # copy starts working in its own worktree
Ctrl+^                          # switch to the copy; original keeps working
Ctrl+^                          # switch back
```

Because the copy inherits full history, it needs no briefing, and in git it gets its own worktree so edits never collide. If you skip `/detach`, `/fork PROMPT` and `/new PROMPT` still run the new session in the background and automatically move your current session into a host once it goes idle.

### Scripting a running host

`--attach` with `--print` (`-p`) sends one prompt or slash command to a running host without opening the editor, prints the turn (reply on stdout, notes on stderr), and detaches. If the host has already stopped, passing its session ID prefix resumes it automatically.

```sh
pcode --attach 3f9c -p "Run the tests and summarize failures"
pcode --attach 3f9c -p /compact
pcode --attach 3f9c -p /stop
```

Write `pcode --attach -p "..."` or `pcode --attach 3f9c "..." -p` (not `pcode -p --attach "..."`, which parses the prompt as a host ID).

- Prompts wait behind active work and run as their own turn (leading `!` is sent to the model, not executed as a shell command). Exit status reflects turn success; Ctrl+C detaches (exit 130) while leaving the turn running in the host.
- Session commands (`/compact`, `/effort`, `/model NAME`, `/stop`) run in the host and exit non-zero on error, warning, or interactive picker commands.
- The host's own session settings apply (`-m`, `--no-save`, `--worktree`, and `--continue` are ignored).

Background sessions stay out of other terminals' scrollback. When a hosted turn finishes, pcode sends an OSC 9 desktop notification (`desktop_notifications off` disables; Pcode.app uses unread badges instead) and drives the tab [progress bar](terminal.md#progress-bar) while active.

### Idle hosts stop

A host stays alive while it has an attached terminal, running/queued work, background shell jobs, or a side thread. Fifteen seconds after going idle with no terminal attached, it stops automatically, keeping unmerged worktree commits intact and leaving unread sessions listed as `stopped` in `/attach` (Enter or `Ctrl+^` resumes them). Set `session_host_idle_minutes` to wait longer, or `off` to never auto-stop.

### Host processes

Each hosted session runs in its own OS process, inheriting its launching terminal's environment (`PATH`, `.envrc` credentials), so a crash in one never affects another. To speed up launches, pcode keeps a warm credential-free spare process per install (`spare_host off` disables). With `worktree on`, new hosts create their own worktrees from the main checkout and tidy them on exit without prompting (keeping any unmerged work).

Host sockets and logs live in `~/.local/state/pcode/hosts/` (override with `PCODE_HOST_DIR`, keeping the path short for Unix socket limits).

## Resuming

```sh
pcode --sessions
pcode --continue                             # newest session in this directory
pcode --continue SESSION_ID
pcode --continue SESSION_ID --fork           # branch a copy, keep the original
pcode -m openai-codex:gpt-5.6-sol --no-save  # opt out of saving
```

`-c` / `--continue` restores the saved model, workspace, and message history (accepting an 8+ character ID prefix) and redraws the transcript without re-running tools (see [transcript regeneration](transcript.md#regenerating-the-terminal-transcript)). A different `-m` or a `-C` in another repo is rejected.

`/resume` browses saved sessions in the current repository and its linked worktrees (forks nested under their parent). Type immediately to search prompts, responses, tool calls, titles, worktree names, or 4+ character ID prefixes. Shortcuts (using your [shortcut prefix](keybindings.md#prefixes-and-action-menus)): **Ctrl+F** focus search, **Ctrl+R** prompts only, **Ctrl+G** all workspaces, **Ctrl+X** (or Delete) archive, **Ctrl+A** view archived sessions (**Ctrl+T** restore, **Ctrl+X** twice to delete permanently).

Resuming a session from another worktree of the same repository switches the workspace (file tools, shell, extensions, skills) to that worktree and tidies the one you left. Sessions from another repository are refused.

### Archiving sessions

Archiving hides finished sessions from `--sessions`, `/resume`, `--continue` (newest-pick), and `session_history` without deleting data, archiving linked Task Board tasks alongside them.

```sh
pcode --archive-session SESSION_ID
pcode --sessions --archived
pcode --unarchive-session SESSION_ID
pcode --delete-session SESSION_ID            # permanent
```

All commands refuse sessions open in another process (`/delete` removes the active session). `--continue SESSION_ID` can still open an archived session directly. In Pcode.app, archive from any session row and restore or permanently delete from **Archived** at the bottom of the sidebar.

### Session titles

On a new session's first turn, pcode asks the session's model for a short title in the background (low effort, first message only) to display in `/resume`, `/attach`, the editor header, and the terminal [tab](terminal.md#tab-and-pane-titles). Disable with `pcode config set session_naming off`.

`/rename NAME` overrides the title (`-` clears it). Bare `/rename` re-titles the session in the background from the full conversation without interrupting a running turn.

### Continuing a session that is open elsewhere

Running `--continue` or `/resume` on a session open in another unhosted terminal opens a **copy** with its own ID rather than failing, leaving the original untouched. An in-flight turn copies from its last settled step. Both share the same working directory, and quitting either leaves a shared `pcode-` worktree intact while the other remains active.

Sessions running in a [background host](#background-sessions) are not copied; `--continue` and `/resume` attach to the live host instead.

### Forking a session on purpose

- **From the CLI:** `pcode --continue SESSION --fork` always branches a copy in the same directory (even for a hosted session).
- **Inside a session:** `/fork [PROMPT]` copies the conversation into a new background host and, in git, a new `pcode-<id>` worktree from the current commit (uncommitted changes stay behind). With `PROMPT`, the copy starts immediately while this terminal stays put (`Ctrl+^` switches to it).
- **Forking mid-turn:** bare `/fork` opens the copy idle just before the active turn with that turn's prompt loaded in the editor so you can edit it, switch models, or resend (keeping steps already taken on a `/tree` branch). `/fork PROMPT` (or `--fork-keep-turn`) keeps the turn from its last settled step so your new prompt can build on it.

Every fork records its origin (`forked from <id>`) and nests under its parent in `/resume` and `/attach`. Its transcript says "Forked from …" where the copied conversation ends, so you can see which messages are only in the fork. In Pcode.app that line links to the original, and after `/fork PROMPT` the original follows the fork above its editor, with an **Open Fork** button (tap `⌃`, then `b`), until the first turn has ended and you have switched to another session (or you dismiss it). To branch within a single session instead, use [`/tree`](conversation-tree.md).

### Continuing a session from another tool

`/import` copies a conversation from **Claude Code, Antigravity, Grok Build or Codex** into pcode, so you can carry on with it on any model. It lists this project's sessions (worktrees included), newest first, and copies the one you pick with its prompts, answers and tool calls. The original is only read. In `/resume`, **Ctrl+O** opens the same list, and in a project you haven't used pcode in, a new session offers recent ones from Claude Code and Codex: Pcode.app lists the newest three, and one click continues a copy.

Images come over as placeholders, thinking is left out, and very long tool outputs are shortened. Sessions pcode made itself are not listed, nor are scripted runs (`claude -p`, `codex exec`).

From a shell:

```sh
pcode import                    # list this project's sessions
pcode import claude:SESSION_ID  # copy one; prints how to continue it
```

**Going back and forth with Claude Code.** `/open-in-claude` continues the conversation in Claude Code: Pcode.app opens it in a terminal tab, and a terminal shows the command to run. The last answer has to come from a `claude:` model, unless you just imported the session from Claude Code. When you come back, pcode says if there are new turns, and `/catch-up` adds them. If you had also carried on in pcode meanwhile, they go on a branch of their own in [`/tree`](conversation-tree.md), so nothing is mixed or lost.

`/catch-up` also works for sessions imported from the other tools. Only the conversation moves: Claude Code won't have pcode's own tools, sub-agents or plan. Take turns rather than running both at once, since they would be editing the same files.

### When the workspace was deleted

If a session's worktree was removed externally, `--continue` falls back to `-C DIR` or the repo's main checkout (and `/resume` stays in the current workspace). Only a session whose repository is gone is refused. If a workspace is deleted mid-session, the next tool call stops with an error; quit and resume elsewhere.

## Recalling earlier sessions

The bundled `session_history` extension lets the model search and read past saved sessions (`search_sessions`, `read_session`) without resuming them, citing session IDs and turns ("What did we decide about editor flicker?" or pasting an 8-char ID and asking "what happened in this one?").

- Defaults to the current repo and its worktrees (even deleted ones); ask for "this directory only" or "across all my projects" to adjust scope. Also searches the current session to recover details dropped by compaction.
- Searches prompts, steering messages, replies, tool summaries/commands, and failure reasons (not full tool output, reasoning, or `--no-save` sessions). Abandoned `/tree` branches and failed attempts are clearly labeled.
- Runs locally over a fast keyword index in the session directory (automatically updated and safe to delete to rebuild).

### Semantic search (opt-in)

Add embedding-based search alongside keyword matching by setting an embedding model at launch:

```sh
PCODE_HISTORY_EMBEDDING_MODEL=openai:text-embedding-3-small pcode
```

Excerpts and queries are sent to that embedding provider (best-effort redaction only, so avoid hosted embeddings for restricted history; Claude subscriptions have no embedding models). Disable recall altogether with `/extensions off session_history` and `/reload`.

## Conductor: orchestrating other sessions

**Every ordinary session** (alongside Pcode.app's dedicated [Conductor](app/conductor.md), `⌥⌘K`) ships with the bundled `conductor` extension enabled by default, letting any session or [`/side`](side-questions.md) thread inspect, query, start, steer, and stop other sessions across repositories:

| Tool | Who can call it | What it does |
| --- | --- | --- |
| `list_hosts` | Parent and workers | Lists open and recently stopped `/attach` hosts, filterable by `workspace`, `state` (`all`, `working`, `idle`, `stopped`), and `include_stopped`. |
| `inspect_host` | Parent and workers | Reads a live host's state (plan, running jobs, side threads, activity, busy reason) by host or session ID prefix. |
| `ask_host` | Parent only | Runs a headless [`/btw`](side-questions.md) side question against another session's full context without mutating its thread or waiting behind an active turn (optional `model` override). Also accepts a saved session ID and auto-resumes it in its original workspace. (The target side thread still has workspace tools, so ask for read-only reporting if you don't want edits.) |
| `send_to_host` | Parent only | Sends a prompt to another host's main conversation (or auto-resumes a saved session). Steers an active turn or starts a new one. `wait=False` (default) queues and returns immediately for parallel fan-out; `wait=True` waits up to `timeout` seconds (1–1800, default 120) and returns the reply. |
| `wait_for_hosts` | Parent only | Waits for one or more hosts to finish active and queued turns (`mode="all"` or `"any"`, `timeout` 1–1800s, default 120). |
| `stop_host` | Parent only | Stops another running host. `force=False` (default) refuses if busy or attached; `force=True` stops anyway. Never deletes worktrees. |
| `start_session` | Parent only | Hands off work to a new session host in this project or another project directory/name, with optional `prompt`, `model`/`effort` overrides, `task_id`, `worktree`, and `wait`. |

Main threads cannot target themselves (interactive `/side` threads can target `"self"` to inspect or message their own main session), and auto-resume skips sessions open in unhosted terminals or missing workspaces. Disable with `/extensions off conductor` and `/reload`; automatically disabled in [email remote-control](email.md#the-remote-profile) sessions.

## Where sessions are stored

Sessions live under `$XDG_STATE_HOME/pcode/sessions` (default `~/.local/state/pcode/sessions`; override with `--session-dir` or `PCODE_SESSION_DIR`). Each session directory contains `session.json`, `steps.sqlite3`, `transcript.jsonl`, and `errors.log`.

**Privacy:** directories are mode 0700 and files 0600, but **conversations, repository snippets, and tool outputs are stored in plaintext** (redaction on errors is best-effort). Keep them out of version control and use `--no-save` for sensitive sessions. Sessions are never deleted automatically; to reclaim disk space, delete a closed session's directory.

## Checkpoints

pcode checkpoints after every completed tool call, not just at turn end. Resuming continues from the most recent checkpoint without replaying finished or pending tools (interrupted tools may still have left workspace edits). Checkpoints do not restore files, running processes, or in-memory state; use `/tree` to move between turns.

## Retries and `/continue`

Dropped connections, timeouts, and streamed overload errors retry automatically up to `retry_attempts` times (default 3) from the last checkpoint without adding a "continue" message. Auth, HTTP status, tool errors, and cancellations are not retried (Anthropic rate-limit and server errors surface immediately instead of silent SDK backoff).

- **Cross-account Anthropic web search:** if a resumed session hits `Invalid encrypted_content in search_result block` under a different login, pcode strips the encrypted payloads (keeping titles, URLs, and the model's reading) and retries once automatically.
- **Malformed tool arguments:** schema validation failures get `tool_retries` (default 3) automatic correction turns (`strict_tools`, on by default, also enables Anthropic [strict tool use][strict] on `edit_file`).

[strict]: https://platform.claude.com/docs/en/build-with-claude/structured-outputs

Run `/continue` (alias `/retry`) while idle to manually resume a failed or cancelled turn from its last checkpoint without sending a new prompt or re-running finished tools. If a turn was interrupted mid-tool, `/continue` tells the model which calls started so it checks workspace state before proceeding.
