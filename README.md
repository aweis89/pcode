# pcode

**A native macOS app and terminal coding agent built to run many agents in parallel, without the chaos.**

Use your existing Claude, Antigravity (Gemini), and ChatGPT (Codex) subscriptions through their official SDKs and CLIs, or connect 25+ API providers. Run multiple models in one window, delegate sub-agents across providers, watch live diffs and every command output in the side panel, and triage your fleet with Unread, Peek, and Conductor.

**[Documentation](https://aweis89.github.io/pcode/)** · **[Pcode.app Tour](https://aweis89.github.io/pcode/app/)** · **[Install](#install)** · **[Quick start](#quick-start)** · **[Share feedback](https://github.com/aweis89/pcode/discussions/4)**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/hero-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/hero-light.png" />
  <img width="1440" alt="Pcode.app workspace on acme-api showing sidebar, native transcript, composer, live Files diff, and title-bar usage meters" src="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/hero-dark.png" />
</picture>

*Pcode.app on macOS: projects and unread sessions on the left, natively rendered transcript and composer in the middle, live diffs on the right, and Claude, Codex, and Antigravity usage meters in the title bar.*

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
pcode -m openai-codex:gpt-5.6-luna              # ChatGPT subscription (/login openai-codex)
pcode -m anthropic:claude-sonnet-5              # or any API provider, with its key set
pcode                                           # reuses your saved model (⌘L / Ctrl+L)
pcode -C /path/to/repo "Summarize open TODOs"
git diff | pcode -p --no-save                   # non-interactive: reply to stdout
pcode --continue                                # resume this directory's newest session
```

> **Permissions & sandboxing:** By default, the agent edits files and runs shell commands with your permissions and no approval prompt. Toggle the built-in OS-level sandbox (macOS Seatbelt / Linux `bwrap`) from the composer's **Full access / Sandbox** pill or with `/extensions on sandbox`, and read [tool permissions](https://aweis89.github.io/pcode/tools/#tool-permissions) before pointing `pcode` at anything you care about.

---

## Pcode.app: native macOS speed for parallel agents

Pcode.app is built natively with Swift, AppKit, and Ghostty (no Electron or web view for your conversation), giving you smooth streaming reveal, crisp typography, and scrolling where visible answer text never jumps upward as tool rows above fold or settle.

- **One app, every subscription, with live usage meters.** Sign in with your personal **Claude**, **Antigravity (Gemini)**, and **ChatGPT (Codex)** plans through each provider's official SDK or CLI, switch models mid-turn (`⌘L`), and track session and weekly limits for all three side by side in the title bar (`⇧⌘U`).
- **Dynamic sub-agents across providers.** Ask a Claude session in plain English to delegate a code review to Gemini Neon or a test sweep to Codex Sol (optionally in isolated worktrees, nested up to three levels deep) and watch every worker's stream, tools, and report live in the **Activity** tab (`⌥⌘2`).
- **Live diffs and a native source editor.** The **Files** tab (`⌥⌘1`) shows session changes as the agent makes them, switches cleanly between Diff and Source modes with [language servers](https://aweis89.github.io/pcode/language-servers/), and drops `@path:Lstart-Lend` references back into your prompt with `⌘L`.
- **Total observability.** Every shell command, background job, MCP call, and full output is inspectable live in **Activity** (`⌥⌘2`), and stays replayable after you resume a session.
- **Unread, Inbox, Peek, and notifications.** Group sessions by status so everything waiting on you stays at the top (`⌃⌘U` jumps to the next unread session). Hover or `⌥`-hover any row to open a floating **Peek** card and send a quick reply from its embedded composer without switching panes.
- **Conductor per project or across all.** Open **Conductor** (`⌥⌘K`, or scoped to a single project from the sidebar) to inspect, side-query, steer, and start sessions, or click **Summarize Inbox** to triage everything waiting on you.
- **Second opinions with `/side`.** Press `Ctrl+Q` or type `/side` to open a native side-thread drawer beside a running turn, optionally on a different model or provider, go back and forth without interrupting the main agent, and click **Summarize** or **Merge** to bring the answer back.
- **Backlog so side issues don't get buried.** Agents file discovered follow-ups straight into your project's Backlog tagged with the session that found them, viewable in the sidebar and the experimental **Task Board** (`⌥⌘B`).
- **Built-in browser with human handoff.** Preview `localhost` in the **Browser** tab (`⌥⌘4`) or **Global Browser** (`⌥⌘G`), let the agent drive it with `/browser pane`, and step in cleanly for logins (with 1Password and Bitwarden fill).

<details>
<summary>See cross-provider sub-agents in Activity and Conductor's Summarize Inbox</summary>

| Cross-provider sub-agents & live commands (`⌥⌘2`) | Conductor scoped to one project (`⌥⌘K`) |
| --- | --- |
| <picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/activity-overview-dark.png" /><source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/activity-overview-light.png" /><img alt="Activity tab with gemini-4-neon and gpt-6.2-sol sub-agents" src="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/activity-overview-dark.png" /></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/conductor-summarize-inbox-dark.png" /><source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/conductor-summarize-inbox-light.png" /><img alt="Docked Conductor running Summarize Inbox on acme-api" src="https://raw.githubusercontent.com/aweis89/pcode/master/docs/assets/screenshots/app/conductor-summarize-inbox-dark.png" /></picture> |

</details>

## Your subscriptions, through official integrations

`pcode` uses provider-supported paths rather than scraping or hijacking consumer auth, while letting you mix subscriptions and API models in one harness:

- **Claude (`claude:`):** Runs through Anthropic's official [Claude Agent SDK](https://docs.claude.com/en/api/agent-sdk/overview) and the unmodified Claude Code login (`claude auth login --claudeai`). `pcode` never sees or stores tokens and scrubs API/cloud env vars so requests strictly bill your subscription.
- **Antigravity (`antigravity:`):** Runs Google's official `agy acp` CLI unmodified over the **Agent Client Protocol (ACP)**, with `pcode`'s tools (workers, `/browser`, conductor, session recall, `/advisor`) bridged over MCP and API keys scrubbed.
- **ChatGPT (`openai-codex:`):** PKCE OAuth via `/login openai-codex` (or read-only fallback to Codex CLI).
- **25+ API, cloud, and local providers:** Anthropic, OpenAI, Google/Gemini, Vertex, Bedrock, Groq, xAI, DeepSeek, OpenRouter, Ollama, vLLM, and any other model [Pydantic AI](https://ai.pydantic.dev/) supports.

## Built for parallel work, in the app and the terminal

- **Automatic git worktree isolation.** Give every session its own git worktree and branch (`--worktree` or `pcode config project set worktree on`), with setup hooks, optional isolated worker branches (`worker_isolation`), and conflict-safe `/worktree merge`.
- **A shell built for long-running work.** Slow commands (tests, CI, dev servers) turn into tracked background jobs, wait on readiness lines, **survive restarts**, and wake the agent when they finish.
- **Conversation tree (`/tree`, `⌥⌘3`).** Rewind to any earlier prompt, edit it, and branch without losing the path you left (inspired by [pi](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/docs/tree.md)).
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
- [The built-in browser](https://aweis89.github.io/pcode/app/browser/) — side-pane browser, `/browser pane`, human handoff, and Global Browser
- [Conductor](https://aweis89.github.io/pcode/app/conductor/) — per-project and all-project coordination, Summarize Inbox
- [Task Board](https://aweis89.github.io/pcode/app/board/) — experimental Kanban board and agent-filed Backlog items
- [Settings, profiles and usage](https://aweis89.github.io/pcode/app/settings/) — General, Profiles, AI Logins, Plan Usage meters, and Ghostty config
- [Keyboard shortcuts](https://aweis89.github.io/pcode/app/shortcuts/) — complete Pcode.app shortcut reference

### Guides & reference
- [Parallel agents](https://aweis89.github.io/pcode/guide/parallel/) · [Manager mode](https://aweis89.github.io/pcode/manager/) · [Side threads](https://aweis89.github.io/pcode/side-questions/) · [Conversation tree](https://aweis89.github.io/pcode/conversation-tree/) · [Long-running shell work](https://aweis89.github.io/pcode/guide/shell/) · [Scheduled prompts](https://aweis89.github.io/pcode/schedules/) · [Email remote control](https://aweis89.github.io/pcode/email/) · [Extending pcode](https://aweis89.github.io/pcode/guide/extending/)
- [Terminal scrollback](https://aweis89.github.io/pcode/guide/scrollback/) · [Providers and models](https://aweis89.github.io/pcode/providers/) · [Commands](https://aweis89.github.io/pcode/commands/) · [Configuration](https://aweis89.github.io/pcode/configuration/) · [Tools and sandbox](https://aweis89.github.io/pcode/tools/) · [MCP servers](https://aweis89.github.io/pcode/mcp/) · [Language servers](https://aweis89.github.io/pcode/language-servers/)
