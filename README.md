# pcode

**A native macOS app and terminal coding agent built to run many agents in parallel, without the chaos.**

Use your existing Claude, Antigravity (Gemini), and ChatGPT (Codex) subscriptions together through their official SDKs and CLIs, or connect 25+ API providers. Watch a whole fleet of sessions from one native sidebar with Peek, delegate sub-agents across providers, hand off side tasks to new sessions without losing your place, and triage everything with Conductor.

**[Documentation](https://aweis89.github.io/pcode/)** · **[Pcode.app Tour](https://aweis89.github.io/pcode/app/)** · **[Install](#install)** · **[Quick start](#quick-start)** · **[Share feedback](https://github.com/aweis89/pcode/discussions/4)**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/hero-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/hero-light.png" />
  <img width="1440" alt="Pcode.app with To Do and Done sessions, Claude Opus 5.6, and a live diff for a discount fix" src="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/hero-dark.png" />
</picture>

*Pcode.app on macOS: the To Do sidebar keeps finished sessions in Done. Here, Claude Opus 5.6 explains a discount fix alongside the code and test changes.*

---

## Install

### Pcode.app (macOS, Apple Silicon)

Install the native macOS app (requires macOS 15 or later) along with the `pcode` CLI, `shfmt`, and `delta` via [Homebrew](https://brew.sh/):

```sh
brew install --cask aweis89/tap/pcode
```

Open **Pcode** from Applications or Spotlight, sign in under **Settings** (`⌘,`) → **Profiles** → **AI Logins**, and open a repository (`⇧⌘N`).

### Terminal CLI (macOS and Linux)

```sh
brew install aweis89/tap/pcode                  # Homebrew CLI (add --HEAD to track master)
uv tool install --python 3.15 'pcode[claude]'   # PyPI via uv (omit [claude] if you don't use a Claude subscription)
```

## Quick start

```sh
pcode -m claude:claude-sonnet-5                 # Claude subscription (/login claude)
pcode -m antigravity:gemini-4-neon              # Antigravity subscription (/login antigravity)
pcode -m grok:grok-4.7                          # Grok Build account (/login grok)
pcode -m openai-codex:gpt-5.6-luna              # ChatGPT subscription (/login openai-codex)
pcode -m anthropic:claude-sonnet-5              # or any API provider, with its key set
pcode                                           # reuses your saved model (⌘L / Ctrl+L)
pcode -C /path/to/repo "Summarize open TODOs"
git diff | pcode -p --no-save                   # non-interactive: reply to stdout
pcode --continue                                # resume this directory's newest session
```

> **Permissions & sandboxing:** By default, the agent edits files and runs shell commands with your permissions and no approval prompt. Toggle the built-in OS-level sandbox (macOS Seatbelt / Linux `bwrap`) from the composer's **Full access / Sandbox** pill or with `/sandbox on`, and read [tool permissions](https://aweis89.github.io/pcode/tools/#tool-permissions) before pointing `pcode` at anything you care about.

---

## Pcode.app: what a terminal UI can't give you

Pcode.app is built natively with Swift, AppKit, and Ghostty (no Electron or web view for your conversation). Visible answer text never jumps upward as tool rows above fold or settle, and running turns survive closing the window or restarting the app.

- **One app, every subscription, working together.** Sign in with your personal **Claude**, **Antigravity (Gemini)**, and **ChatGPT (Codex)** plans through each provider's official SDK or CLI, switch models mid-turn (`⌘L`), route a single prompt inline (`$provider:model+effort`), pair models with [Sub-agents](https://aweis89.github.io/pcode/subagents/) or [`/advisor`](https://aweis89.github.io/pcode/model-teams/#advisor), and track all three plans side by side in the title bar (`⇧⌘U`).
- **Delegate across providers and steer workers live.** Ask a Claude session to delegate a review to Gemini or tests to Codex (in isolated git worktrees, nested up to three levels deep, with automatic review gates on linked plan steps). Configure delegation usage (`off`/`auto`/`prefer`) and worker models (`same`/`auto`/specific) independently in **Settings → Agents**, the composer, or `/agents`, watch every worker's stream, plan, and tool calls in **Activity** (`⌥⌘2`), and answer or steer workers directly without interrupting the parent.
- **See a whole fleet at a glance with Sidebar & Peek.** Group sessions by status so anything waiting on you stays at the top (`⌃⌘U` jumps to the next unread session) and answer Question notifications in one click. Hover or `⌥`-hover any row to open a **Peek** card beside or over your active session and send a quick reply from its own composer without switching away.
- **Any session can drive other sessions, plus Conductor.** Sub-agents are for delegation (the report comes back). For a clean handoff, any ordinary session can spin up a separate session in this repo or another project, steer a running session, or question another session's full context without interrupting it (`ask_host`, including saved sessions). Open **Conductor** (`⌥⌘K`, global or per-project) to triage finished runs with **Summarize Inbox**.
- **Side threads that debate and hand off.** Press `Ctrl+Q` or type `/side` to run a side thread beside an active turn without pausing or cluttering main. Fan one question out to up to four models at once, debate main's live plan, or hand off side work to a brand-new session while main keeps coding, then click **Summarize** or **Merge** when you want the result back.
- **Pre-disk live diffs and a native source editor.** **Files** (`⌥⌘1`) renders diffs from streaming tool arguments before edits hit disk, switches to a native source editor with [language servers](https://aweis89.github.io/pcode/language-servers/), and drops `@path:Lstart-Lend` references into your prompt with `⌘L`.
- **Backlog & Task Board.** Agents file unrelated bugs and follow-ups straight into Backlog (tagged with the session that found them) instead of derailing your diff. Manage Backlog, Running, Inbox, and Done on the **Task Board** (`⌥⌘B`).
- **Built-in browser with private login handoff.** Find all tabs in **Browser** (`⌥⌘G`) or view one beside a conversation. Choose **Ask agent** without opening a project, or run `/browser` in a coding session to share a tab. Sign-in prompts pause control for you.

<details>
<summary>See cross-provider sub-agents in Activity and Conductor's Summarize Inbox</summary>

| Cross-provider sub-agents & live commands (`⌥⌘2`) | Conductor (`⌥⌘K`), here scoped to one project |
| --- | --- |
| <picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/activity-overview-dark.png" /><source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/activity-overview-light.png" /><img alt="Activity tab with gemini-4-neon and gpt-6.2-sol sub-agents" src="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/activity-overview-dark.png" /></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/conductor-summarize-inbox-dark.png" /><source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/conductor-summarize-inbox-light.png" /><img alt="Docked Conductor running Summarize Inbox on acme-api" src="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/conductor-summarize-inbox-dark.png" /></picture> |

</details>

## Your subscriptions, through official integrations

`pcode` uses provider-supported paths rather than scraping or hijacking consumer auth, while letting you mix subscriptions and API models in one harness:

- **Claude (`claude:`):** Runs through Anthropic's official [Claude Agent SDK](https://docs.claude.com/en/api/agent-sdk/overview) and the unmodified Claude Code login (`claude auth login --claudeai`). `pcode` never sees or stores tokens and scrubs API/cloud env vars so requests strictly bill your subscription.
- **Antigravity (`antigravity:`):** Runs Google's official `agy acp` CLI unmodified over the **Agent Client Protocol (ACP)**, with `pcode`'s tools (workers, `/browser`, conductor, session recall, `/advisor`) bridged over MCP and API keys scrubbed.
- **Grok Build (`grok:`):** Runs xAI's official `grok` CLI unmodified over ACP with your existing sign-in, with the same bridged tools.
- **ChatGPT (`openai-codex:`):** PKCE OAuth via `/login openai-codex` (or read-only fallback to Codex CLI).
- **25+ API, cloud, and local providers:** Anthropic, OpenAI, Google/Gemini, Vertex, Bedrock, Groq, xAI, DeepSeek, OpenRouter, Ollama, vLLM, and any other model [Pydantic AI](https://ai.pydantic.dev/) supports.

## Built for parallel work, in the app and the terminal

- **Automatic git worktree isolation.** Give every session its own git worktree and branch (`--worktree` or `pcode config project set worktree on`), with setup hooks, optional isolated worker branches (`worker_isolation`), and conflict-safe `/worktree merge`.
- **A shell built for long-running work.** Slow commands (tests, CI, dev servers) turn into tracked background jobs, wait on readiness lines, **survive restarts**, and wake the agent when they finish.
- **Conversation tree (`/tree`, `⌥⌘T`).** Rewind to any earlier prompt, edit it, and branch without losing the path you left (inspired by [pi](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/docs/tree.md)).
- **Cross-session recall & schedules.** Ask *"what did we decide about the retry logic last week?"* across saved sessions and worktrees via local SQLite FTS, or run recurring prompts on a schedule.
- **First-class terminal UI too.** On Linux or over SSH, `pcode` writes into real terminal scrollback with live retroactive toggles (`Ctrl+G`, `Ctrl+Z`, `Ctrl+]`), `/tools`, `/diffs`, background hosts (`pcode --attach`), and Gmail remote control (`pcode --email-listen`).
- **Make it your own with Pydantic AI.** An extension is a single Python file in `~/.config/pcode/extensions/` (or `.pcode/extensions/`) that hot-reloads with `/reload` and has the full power of [Pydantic AI](https://ai.pydantic.dev/) and [Harness](https://pydantic.dev/docs/ai/harness/).

---

## Documentation

### Pcode.app
- [Getting started](https://aweis89.github.io/pcode/getting-started/) — Homebrew cask, CLI installs, signing in, first session
- [Tour of Pcode.app](https://aweis89.github.io/pcode/app/) — the native window, regions, panes, and lifecycle
- [Working with many agents](https://aweis89.github.io/pcode/app/agents/) — cross-provider subscriptions, dynamic sub-agents, Conductor, `/side`, and inbox triage
- [Projects and sessions](https://aweis89.github.io/pcode/app/sessions/) — sidebar, Unread & Inbox, Peek, notifications, search, forks, and archive
- [The composer](https://aweis89.github.io/pcode/app/composer/) — `@` files, `/` commands, model/effort/sandbox controls, steering, and side threads
- [The transcript](https://aweis89.github.io/pcode/app/transcript/) — native rendering, smooth reveal, stable scrolling, tool groups, and Conversation Tree
- [Files and changes](https://aweis89.github.io/pcode/app/files/) — live diffs, branch review, native source editor, and language servers
- [Activity and sub-agents](https://aweis89.github.io/pcode/app/activity/) — plans, cross-provider workers, shell commands, and background jobs
- [The built-in browser](https://aweis89.github.io/pcode/app/browser/) — Ask agent, split view, tab sharing, and sign-in handoff
- [Conductor](https://aweis89.github.io/pcode/app/conductor/) — per-project and all-project coordination, Summarize Inbox
- [Task Board](https://aweis89.github.io/pcode/app/board/) — Kanban board and agent-filed Backlog items
- [Settings, profiles and usage](https://aweis89.github.io/pcode/app/settings/) — General, Profiles, Agents, AI Logins, Plan Usage meters, and Ghostty config
- [Keyboard shortcuts](https://aweis89.github.io/pcode/app/shortcuts/) — complete Pcode.app shortcut reference

### Guides & reference
- [Sub-agents](https://aweis89.github.io/pcode/subagents/) · [Parallel agents](https://aweis89.github.io/pcode/guide/parallel/) · [Side threads](https://aweis89.github.io/pcode/side-questions/) · [Conversation tree](https://aweis89.github.io/pcode/conversation-tree/) · [Long-running shell work](https://aweis89.github.io/pcode/guide/shell/) · [Scheduled prompts](https://aweis89.github.io/pcode/schedules/) · [Email remote control](https://aweis89.github.io/pcode/email/) · [Extending pcode](https://aweis89.github.io/pcode/guide/extending/) · [Advisor and model teams](https://aweis89.github.io/pcode/model-teams/) · [Manager mode (legacy)](https://aweis89.github.io/pcode/manager/)
- [Terminal scrollback](https://aweis89.github.io/pcode/guide/scrollback/) · [Providers and models](https://aweis89.github.io/pcode/providers/) · [Commands](https://aweis89.github.io/pcode/commands/) · [Configuration](https://aweis89.github.io/pcode/configuration/) · [Tools and sandbox](https://aweis89.github.io/pcode/tools/) · [MCP servers](https://aweis89.github.io/pcode/mcp/) · [Language servers](https://aweis89.github.io/pcode/language-servers/)
