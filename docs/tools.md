# Tools

## Tools and bundled extensions at a glance

| Built-in / extension | Default | Provides | How to toggle |
| --- | --- | --- | --- |
| **Core tools** | On | `read_file`, `write_file`, `edit_file`, `list_files`, `grep`, `shell` + job tools, planning, `delegate_task` / `manage_worker` / `task_worktree` | Always on ([sandbox](#write-policy-and-shell-sandbox-opt-in) restricts writes) |
| `web_research` | On | `web_search` and `get_page` (or provider-native search/fetch) | `/extensions off web_research` or `web_search off` |
| `session_history` | On | `search_sessions` and `read_session` for [recalling earlier sessions](sessions.md#recalling-earlier-sessions) | `/extensions off session_history` |
| `conductor` | On | `list_hosts`, `inspect_host`, `ask_host`, `send_to_host`, `wait_for_hosts`, `stop_host`, `start_session` for [orchestrating other sessions](sessions.md#conductor-orchestrating-other-sessions) | `/extensions off conductor` |
| `tasks` | On | `task_create`, `task_list`, `task_update`, `task_delete` for project [Task Board](app/board.md) items | `/extensions off tasks` |
| `schedules` | On | `schedule_create`, `schedule_list`, `schedule_update`, `schedule_delete` for [scheduled prompts](schedules.md) | `/extensions off schedules` |
| `notify` | On | `ask_user` for questions with answers to pick from, and `notify_user` for blockers and notices, in Pcode.app | `/extensions off notify` |
| `share_secret` | On | `request_secret` and `secret_request`, to use a password or key [without showing it to the model](#sharing-a-secret-with-the-agent) | `/extensions off share_secret` |
| `browser` | On (idle until enabled) | Share tabs in the [built-in browser](app/browser.md) or use Chrome from the terminal | `/browser` in Pcode.app · [Terminal commands](#browser-per-conversation) |
| `gui_sandbox` | On (macOS; Pcode.app asks before each session uses it, see [GUI Sandbox](app/gui-sandbox.md)) | `gui_launch`, `gui_screenshot`, `gui_tree`, `gui_click`, `gui_type`, `gui_press`, `gui_scroll`, `gui_close` to test dev apps on a virtual display owned by Pcode.app | Settings > Agents > GUI Sandbox in Pcode.app · `/extensions off gui_sandbox` |
| `plan_mode` | On | `/plan` plan-first workflow before implementing | `/extensions off plan_mode` |
| `reflect` | On | `/reflect` turn session failures into harness improvements | `/extensions off reflect` |
| `sandbox` | Loaded, enforcement off by default | Write policy, OS shell sandbox, `/allow-writes`, and `run_unsandboxed` | `/sandbox on\|off` (or `/sandbox default on\|off`, `--sandbox`) |
| `manager` | On | Automatic review gates for linked worker plan steps and legacy `/manager` memory ([Sub-agents](subagents.md), [Manager mode](manager.md)) | `/extensions off manager` |
| `workflows` | Opt-in | `run_workflow` scripted sub-agent fan-out ([below](#workflows-opt-in)) | `/extensions on workflows` |
| `ponytail` | Opt-in | `/ponytail` minimal-diff discipline ruleset | `/extensions on ponytail` |

Run `/reload` after `/extensions on|off` to apply the change to the running session.

## Tool permissions

**The agent edits files and runs shell commands for real. There is no per-call approval UI, and no sandbox unless you turn it on.** pcode does not rely on prompt text as a safety control. Turn on the sandbox with `/sandbox on` (see [below](#write-policy-and-shell-sandbox-opt-in)), or run pcode inside a container or VM.

Without the sandbox, the agent can do all of the following without asking:

- Run any shell command as your user, reading or modifying anything the OS allows (including files the file tools protect).
- Read and write files anywhere the OS permits via file tools, including credential files. The only file-tool exception: `.git/*`, `.env`, `.env.*`, `*.pem`, `*.key`, and `**/secrets*` are read-only through file tools (shell is unaffected).
- Call any enabled tool: [MCP servers](mcp.md), the [browser](#browser-per-conversation), web tools, and extensions.
- Delegate to sub-agents with the same capabilities.

Files and command output returned by tools are sent to the model. Relative file-tool paths always resolve against the workspace even after a shell command changes directory. Sessions started by [email remote control](email.md#the-remote-profile) always run with the sandbox locked on.

### Write policy and shell sandbox (opt-in)

Turn on the sandbox live for the current session or set it as the default for new sessions:

```text
/sandbox on              # Enforce now in this session
/sandbox off             # Turn off in this session
/sandbox default on      # Start every new session sandboxed (saves `sandbox on`)
/sandbox default off     # Restore default unsandboxed start
/sandbox                 # Show active status and writable paths
```

You can also pass `--sandbox` / `--no-sandbox` for one launch (or toggle the composer toolbar pill in Pcode.app). One policy governs both file tools and every `shell` command:

- **Writable:** the workspace, its repo's main checkout (covering `.worktrees/` siblings), temp dirs, `~/.cache`, `~/Library/Caches`, `~/.npm`, Go/Cargo dependency caches (`~/go/pkg/mod`, `~/go/pkg/sumdb`, `~/.cargo/registry`, `~/.cargo/git`), and paths you grant. Executable install dirs (`~/go/bin`, `~/.cargo/bin`, `~/.local/bin`, uv tools/Pythons, Homebrew) stay out unless granted.
- **Read-only even inside writable roots:** pcode's config directory, any `.pcode/`, and any `.git/hooks/`.
- **Unreadable:** SSH private keys (`~/.ssh/id_*`), `~/.aws`, `~/.gnupg`, `~/.netrc`, `~/.kube/config`, GitHub/Docker/uv/git logins, Bitwarden and 1Password app and CLI data, saved logins, cookies and extension storage in Chrome, Brave, Edge, Arc and Chromium, Pcode Browser's website data, extension storage and history, and pcode's, Codex's, and Claude Code's credential files and session state.

Shell commands run inside macOS `sandbox-exec` (Seatbelt) or Linux `bwrap` (install your distro's `bubblewrap` package; on Ubuntu 24.04+, pcode prefers `/usr/bin/bwrap`). If no OS sandbox is available, `shell` refuses to run rather than running unprotected. Your own `!command` runs are never sandboxed.

**One-time escape (`run_unsandboxed`):** when a command genuinely cannot run inside the OS sandbox (for example Docker, codesigning, Homebrew, or Keychain access), the model can call `run_unsandboxed` with a brief reason. pcode prompts you with the exact command, working directory, and reason for one-time **Run once** approval (still hiding LLM keys and non-`--shell` profile secrets). Sub-agents cannot call `run_unsandboxed` directly (they ask the parent), and it is disabled in locked remote sessions.

**Granting extra paths with `/allow-writes`:**

```text
/allow-writes ../other-repo                     # this session
/allow-writes --project ../shared-lib           # persistent for this repo
/allow-writes --global ~/.local/share/chezmoi   # persistent for every session
/allow-writes                                   # show current policy
```

Persistent grants live in `sandbox.json` beside `preferences.json`, where you can also customize `"write"`, `"projects"`, `"deny_read"` (replaces the default deny list when present), `"deny_clipboard": false` (macOS: by default shell commands can't read or write the clipboard, so a password you copy from your vault stays out of reach; `false` lets local commands use `pbcopy`/`pbpaste` again, while remote profiles always block it), or `"shell_sandbox": false` (keeps file-tool checks only). Invalid JSON blocks writes and shell calls until fixed.

What the sandbox does not cover:

- Network access is unrestricted.
- Exported environment variables (such as direnv tokens) still reach shell commands (use [profile variables](configuration.md#profile-variables-and-secrets) without `--shell` to hide secrets).
- MCP servers run as their own processes outside the sandbox unless configured with `"sandbox": true` for stdio servers.
- Files executed later outside the sandbox (`Makefile`, `.envrc`, `.git/config`, shared build caches) are not isolated.
- Single-file grants allow `edit_file`, but atomic-rename shell tools (`sed -i`) need the parent directory.
- Other build tool stores (Gradle, Maven, pnpm) need an explicit grant. On Linux, `.pcode/` and `.git/hooks/` are protected only where they exist at command start.

## Sub-agents

The built-in `worker` sub-agent is a full tool-using agent (file tools, shell, web tools, enabled MCP servers, and extensions) that starts with fresh context and its own plan. See [Sub-agents](subagents.md) for usage/model policy (`Settings → Agents`, `⌘L` → **Workers**, `/agents`), automatic review gates, token budgets, and `allowed_models`, and [Parallel agents](guide/parallel.md) for patterns across workers and sessions.

Workers are launched via `delegate_task`, can nest up to three levels deep (`w1.1`), and have no request cap or timeout. Steering the parent while it waits on a sub-agent moves that sub-agent to the background so your message reaches the parent immediately; Ctrl+C cancels active sub-agents with the turn. Concurrency defaults to `max_concurrent: 10` in `agents.json` (`0` for unlimited; legacy `worker_concurrency` still applies when unset).

### Talking to workers

Every worker gets a short ID (`w1`, `w2`, ...) for the life of the session:

- Structured briefs: besides the task, a delegation can specify `context` (relevant files, earlier decisions), `boundaries` (what not to touch), `done_when` (verification criteria), earlier workers' reports, and a linked plan step.
- Structured reports: workers return a summary, changed files, commands run, what was actually verified vs. unverified, open questions, and decisions for other workers.
- Background runs and resuming: the parent can launch workers in the background and keep working, and can **resume a finished worker** with its full context for follow-ups ("add the test you skipped") instead of briefing a fresh one (works for shared-workspace workers, not isolated worktree workers).
- Workers ask instead of guessing: when a brief is genuinely ambiguous, a worker finishes independent steps, then calls `ask_parent` and waits (falling back to a stated assumption if unanswered in time).
- Stepping in yourself: in Pcode.app, reply on a [worker card](app/agents.md#sub-agent-overview). In the terminal, open `/agents` (`? asks parent` marks waiting workers) and press `a` to answer, `m` to message any worker, or `r` to read its report, or simply tell the agent in chat ("stop w2", "tell w1 to skip the migration").

Plan steps linked to workers automatically enforce review gates before being checked off, without writing extra memory files by default. Legacy [Manager mode](manager.md) (`/manager`) remains available if you also want `.pcode/manager/` memory across turns.

### Sub-agents on other models

Workers default to the session's current model. To send them elsewhere, pick this session's workers from `⌘L` → **Workers** in Pcode.app or with `/agents model SPEC` (add `--save` for new sessions too), or turn on the optional quota spill in **Settings → Agents → Advanced** (and optionally restrict worker models with `allowed_models`). See [how the worker model is chosen](subagents.md#how-the-worker-model-is-chosen).

Any delegation can also specify a `provider:model` on demand (unless restricted by `allowed_models`):

```text
❯ ask openai-codex:gpt-6-astra to review this diff
```

To give the model a standing list of extra models it can choose from on its own:

```text
❯ /subagents openai-codex:gpt-6-astra anthropic:claude-sonnet-5
```

- Bare `/subagents` lists configured models and checks that each still resolves; `/subagents off` clears the list.
- Changes save `subagent_models` and `/reload` automatically. A repository's [`.pcode/preferences.json`](configuration.md#per-repository-overrides) overrides your user list (edit with `pcode config project`).
- Delegations on another model start without the parent's prompt cache.
- Legacy [model teams](model-teams.md#model-teams) (`team:NAME`) also remain supported for compatibility, and [`/advisor`](model-teams.md#advisor) consults a stronger model without spawning workers.

### Worker worktrees

Workers share the parent's workspace by default, even when `worktree` is on. To isolate each built-in worker in its own git worktree (`task-<id>` branch under `.worktrees/`), enable both:

```sh
pcode config project set worktree on
pcode config project set worker_isolation on
```

Both are checked per delegation (no reload needed; one-launch `--worktree` doesn't count). In [manager mode](manager.md), `worktree=on` alone enables worker isolation for the session.

- Each isolated worker branches from the **parent's current commit** (the parent must have no tracked uncommitted changes; untracked files are not copied). Trusted `worktree-setup` scripts run first (15-minute limit).
- File tools, shell, instructions, and extensions run inside the child checkout; shared services (MCP servers, browser, ports, DBs, OS permissions) remain shared.
- Only the parent manages tasks via `task_worktree`: `list`, `integrate` (merges into the **parent branch**, never mainline; both checkouts must be clean), and `discard` (dirty/unintegrated tasks require `confirm=True`).
- `/worktree list` labels task checkouts with owner and status; `/worktree merge` refuses task branches so they cannot land directly on mainline.

### Workflows (opt-in)

`/extensions on workflows` (then `/reload`) enables `run_workflow`, letting the model fan work out to many sub-agents from a single async Python script (`worker(task=...)`). The script runs as one tool call and returns only its final expression, keeping large batches from flooding context.

- Up to 200 sub-agent calls per turn; caps concurrent workflow workers at **8** when `worker_concurrency` is `0` (otherwise uses `worker_concurrency`).
- Workflow workers inherit the session model, tools, MCP servers, and guardrails, but always share the parent's checkout, have no worker ID (`ask_parent` / `manage_worker` unavailable), and `run_workflow` is parent-only.

## File and shell tools

Core tools include `read_file`, `write_file`, `edit_file`, `list_files`, `grep` (ripgrep-backed, honoring ignore files), `shell`, job controls, planning, delegation, web research, and [session recall](sessions.md#recalling-earlier-sessions). `edit_file` supports multi-edit replacements validated before writing once (malformed calls retry automatically; see [retries](sessions.md#retries-and-continue)).

### Images

`read_file` on a PNG, JPEG, GIF, or WebP file (detected by contents, up to 3.75 MB and 8000 px) shows the image directly to vision-capable models. Larger images are described so the model can resize a copy. See [Images](context.md#images) for vision detection and per-request limits.

### Shared resources

For a command that must wait for exclusive access, the agent can pass `resource` to Pcode’s `shell` tool. For example, `shell(command="make app", resource="app-build")` gets a tracked job, waits its turn, and runs in that session’s own checkout. A busy resource returns a handle instead of tying up the turn. Stop a waiter with `/jobs stop ID` to remove it without running the command. Use the existing job’s result instead of launching a second copy.

`project_resources()` discovers names and `project_resources(name="build", aliases=["tmp/build.lock"])` registers a shared name for a lock. Queues are first-in, first-out across linked worktrees, not across unrelated clones. A plain `make app` in the Pcode checkout uses `app-build` automatically. Specify the name for compound shell commands. Provider-native terminals and external processes don't acquire these reservations; keep the original filesystem lock.

For shared outcomes rather than independent jobs, see [Conductor coordination](app/conductor.md#coordinate-work-across-sessions).

### Shell jobs

Every command the model runs becomes a tracked **job** (`j1`, `j2`, ...) that keeps running even if a wait times out (max 270s) or you steer the turn. See [A shell for long-running work](guide/shell.md) for the workflow overview.

- Job exits are delivered before the model's next request (failed notices include the last 2 KB) rather than polled. If the turn already ended with a background job running, its exit **wakes the agent** into a new turn (`pcode config set job_wake off` disables waking).
- Typing a follow-up while the model waits on a command ends the wait and keeps the job running; Ctrl+C stops the command being waited on. Explicitly backgrounded jobs survive both.
- For the model's next three tool steps after your message, a wait that is holding back another tool's result moves to the background after five seconds, so a build doesn't delay what you just asked for. Foreground sub-agents do the same. A wait with a file edit queued behind it runs its course, so the edit can't change files under the command. `antigravity:` and `grok:` models manage their own steps, so this doesn't apply to them.
- Use `/jobs` (Ctrl+W watches a job's tail in the preview, Ctrl+K stops), `/jobs watch ID`, `/jobs unwatch`, `/jobs stop ID`, or `/jobs stop all`. Stopping sends `SIGTERM` to the whole process group, then `SIGKILL` after 2 seconds.
- Logs (last 128 KiB, capped at 50 finished logs) live in `~/.local/state/pcode/jobs/` even with `--no-save`. Jobs still running when pcode exits are **adopted** by the next pcode launch so `/jobs` can still read and stop them.

### Sharing a secret with the agent

When a task needs a password, token or key, the agent asks for it with a masked prompt instead of in chat. It gets back only the name. You can also start it yourself:

```text
/secret STRIPE_KEY                   For commands the agent runs
/secret STRIPE_KEY api.stripe.com    Only for HTTP requests to that host
/secret                              List shared names and what they may be used for
/secret forget STRIPE_KEY
```

- **For commands:** a command gets the value as an environment variable only when it names the secret. Other commands don't have it.
- **For named hosts:** pcode sends the HTTP request itself, only to the hosts shown in the prompt and only over HTTPS (or to localhost). No command can read the value, so prefer this for keys that matter.
- **Hidden in output:** pcode replaces the value, and common encodings of it such as base64, with `[secret:STRIPE_KEY]` in tool results, live output and everything it sends to the model. Values must be 8 to 8,192 characters: shorter ones can't be hidden reliably.
- **Kept in memory:** a shared secret lasts until the session's pcode process ends. Tick **Save to this profile** to keep it with your [profile variables](configuration.md#profile-variables-and-secrets); the next session that needs it still asks, and you pick **Use Saved Value**.

This protects against accidents, not against a command that sets out to leak the value. A command you share a secret with can write it to a file, transform it or send it somewhere. Its log holds the raw output while it runs, and is cleaned when it finishes. The log of a command that wasn't given the secret isn't cleaned, so `cat .env` leaves the value in that log on your disk, though the model still sees it hidden.

`antigravity:` and `grok:` models can use shared secrets too. They run ordinary commands with their own terminal tool, and pcode lends them its shell for the ones that need a secret. pcode can't clean what their own tools print, so a value they read some other way (`cat .env`) reaches the model.

## Web search

By default, `web_search auto` sends queries to Exa whenever `EXA_API_KEY` is set. Without a key, it uses provider-native search where supported (`anthropic:`, `claude:`, OpenAI, Gemini 3+) and DuckDuckGo elsewhere. `web_search native` prefers provider search and uses Exa or DuckDuckGo only when native search is unavailable.

Both modes choose page fetching separately. Anthropic and supported Gemini models fetch pages natively by default. Local `get_page` uses Exa when configured, otherwise HTTP converted to Markdown.

On `claude:` models, `get_page` is used by default so the model receives verbatim page text instead of Claude Code's small-model summary (set `web_fetch native` to opt into summaries, or `web_fetch local` for `get_page` everywhere).

```sh
pcode config set web_search native  # Prefer provider search even with an Exa key
pcode config set web_search local   # Force local search and page fetching
pcode config set web_search off     # Disable all web tools
pcode config set web_fetch local    # Always use local get_page
pcode config set web_fetch native   # Allow Claude Code's summarizing fetch
```

Search returns up to 5 results; `get_page` returns up to 100,000 characters (10,000 via Exa), spilled to disk under normal [tool output limits](context.md#tool-output-limits). Apply changes with `/reload`. Anthropic ties native search results to the account that ran them; see [Retries](sessions.md#retries-and-continue) for cross-account resume handling.

## Seeing Pcode.app

Enable **Pcode Settings > General > Model Access** to let any agent with a shell inspect or drive Pcode.app via `pcode app-ui`. Because Pcode.app renders its own windows, **no macOS Screen Recording or Accessibility permission is required**, and snapshots capture only Pcode windows.

| Mode | An agent can |
| --- | --- |
| Off (default) | Nothing |
| View Only | Take window PNGs (`pcode app-ui snap`), inspect layout, terminal text, view trees, and hit-tests |
| Full Control | Also type, click, drag, scroll, and invoke menu items |

Tell any agent to run `pcode app-ui --help` for full usage. View Only still exposes terminal scrollback inside Pcode.app; [remote-profile](email.md#the-remote-profile) sessions cannot reach the app socket at all.

## Browser (per conversation)

In Pcode.app, run `/browser` to [share a tab or stop sharing](app/browser.md#share-tabs-with-a-coding-session). To ask about a page without opening a project, choose **Ask agent** in Browser.

### Terminal browser commands

If a session is already using an external browser, disconnect it in the app's `/browser` picker or run `/browser off` in that session's terminal before sharing a built-in tab.

Browser tools are off until enabled per conversation. Changes take effect after the current turn finishes.

| `/browser …` | Does |
| --- | --- |
| `pane` | Use the built-in browser when the terminal session is also attached to a Pcode.app window |
| `live` | Experimental, Pcode.app only: share a hidden Chrome with the agent, shown in the Inspector's **Live** tab |
| `launch` | Open pcode's own Chrome window with a persistent profile (`~/.local/state/pcode/chrome`; falls back to Playwright Chromium if Chrome is absent) |
| `attach` | Join Chrome, Chromium, or Edge you already have open, including all existing logins |
| `off` | Close the browser (or pcode's tab when attached) and remove the browser tools |
| `status` | Show active browser mode and state |

`launch` and `attach` expose Harness's [Playwright tools](https://pydantic.dev/docs/ai/harness/playwright/) plus `browser_open()`, `browser_tabs()`, `save_file()`, `upload_file()`, and a `browser` sub-agent so multi-step browsing stays out of the main context. Because `launch` drives your real Chrome binary (`PCODE_BROWSER_CHROME` to override), standard sign-in pages accept it and logins persist across sessions.

With the [live browser](app/browser.md#live-browser-experimental) (`⌥⌘L` in Pcode.app, or `/browser live`), you and the agent use the same page and take turns. Click or type in it to take over for a moment, or press **Take Over** to keep the agent off until you press **Hand Back**. If the agent needs you to sign in, it asks above the page and waits. A page's question ("Delete this?") waits for you if you set it off; one the agent sets off is dismissed and reported to it, and it can accept on a second try. Its logins are deleted when the browser closes, unless you [save them for the project](app/browser.md#keep-a-projects-logins). On a Chrome your employer manages, installed extensions may still sign that profile in to work accounts; set `PCODE_BROWSER_CHROME` to another Chromium browser to avoid that.

With `/browser attach`, the model works in its own tab and can list open tabs via `browser_tabs()`. The first run opens `chrome://inspect/#remote-debugging` (in Edge, enable `edge://inspect/#remote-debugging` first); override discovery with `PCODE_BROWSER_CDP_URL` or `PCODE_BROWSER_PORT_FILE`. **Attach is the higher-risk mode: the model can act as every account signed in to that browser**, and any page the model reads can try to steer its actions.

In `launch` and `attach`, when a page holds a password or one-time code that you or your password manager filled, pcode replaces those values with `[REDACTED]` in what the model reads, and refuses its clicks, typing, key presses, hovering, option selection, uploads, `save_file` clicks and `execute_js` until you finish signing in or the page navigates. A value the model typed itself is exempt. Screenshots aren't scrubbed, so a password you reveal with a "show password" toggle can appear in one. This catches the common cases, not a determined agent: a page that copies a password somewhere else under a different form is not caught, and a browser extension can still fill a form the model is about to submit. In the browser you attach to, turn off your password manager's **autofill on page load** setting.
