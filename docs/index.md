---
hide:
  - navigation
  - toc
---

<div class="pcode-landing" markdown>

<section class="pcode-hero" markdown>

<div class="pcode-eyebrow"><span class="pcode-eyebrow__dot"></span>Native macOS app · Apple Silicon &amp; Terminal</div>

# Run many coding agents.<br><span class="pcode-text-gradient">Without the chaos.</span>

<p class="pcode-hero__lead">A native macOS app built with Swift, AppKit, and Ghostty (plus a full terminal UI) for running Claude, Antigravity, and ChatGPT agents in parallel, with smooth native rendering, live diffs, and total observability.</p>

<div class="pcode-cta-row" markdown>
[Get started](getting-started.md){ .pcode-btn-primary }
[Tour Pcode.app](app/index.md){ .pcode-btn-ghost }
</div>

<div class="pcode-install-bar" markdown>
```sh
brew install --cask aweis89/tap/pcode
```
</div>

<p class="pcode-install-hint">Apple Silicon · macOS 15+ · CLI also runs on macOS and Linux via <code>brew install aweis89/tap/pcode</code></p>

<div class="pcode-hero-shot" markdown>
![Pcode.app workspace on acme-api showing sidebar, native transcript, composer, live Files diff, and title-bar usage meters](assets/screenshots/app/hero-light.png#only-light)
![Pcode.app workspace on acme-api showing sidebar, native transcript, composer, live Files diff, and title-bar usage meters](assets/screenshots/app/hero-dark.png#only-dark)
</div>
<p class="pcode-hero-shot__caption">One native window: projects and unread sessions on the left, natively rendered transcript and composer in the middle, live diffs on the right, and subscription usage meters in the title bar.</p>

</section>

<section class="pcode-strip">
  <p class="pcode-strip__label">Your subscriptions, native speed</p>
  <div class="pcode-pill-row">
    <a class="pcode-pill pcode-pill--lavender" href="providers/"><span class="pcode-pill__dot"></span>Claude</a>
    <a class="pcode-pill pcode-pill--cyan" href="providers/"><span class="pcode-pill__dot"></span>Antigravity</a>
    <a class="pcode-pill pcode-pill--blue" href="providers/"><span class="pcode-pill__dot"></span>ChatGPT / Codex</a>
    <a class="pcode-pill pcode-pill--emerald" href="providers/"><span class="pcode-pill__dot"></span>25+ API providers</a>
    <a class="pcode-pill" href="app/transcript/"><span class="pcode-pill__dot"></span>Native Swift &amp; AppKit</a>
    <a class="pcode-pill" href="app/"><span class="pcode-pill__dot"></span>Ghostty core</a>
  </div>
</section>

<div class="pcode-meta-row">
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Native Swift + AppKit</p>
    <p class="pcode-meta-item__label">No Electron or web view for your conversation. Smooth text reveal, native typography, and scrolling that never jumps upward.</p>
  </div>
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Official SDKs &amp; CLIs</p>
    <p class="pcode-meta-item__label">Sign in with personal Claude, Antigravity, and ChatGPT plans through each provider's own SDK or CLI, or use any API key.</p>
  </div>
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Total observability</p>
    <p class="pcode-meta-item__label">Watch live diffs, every sub-agent stream, every shell command, and full outputs right beside your conversation.</p>
  </div>
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Worktree isolation</p>
    <p class="pcode-meta-item__label">Give every session its own git worktree and branch so five parallel agents on one repository never overwrite each other.</p>
  </div>
</div>

<section class="pcode-section pcode-section--bordered" markdown>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Cross-provider subscriptions</span>

## Use the plans you already pay for

Mix Claude, Antigravity (Gemini), and ChatGPT (Codex) inside one window and even inside one turn, alongside 25+ API and local providers. Every subscription connects through the provider's official integration: Anthropic's Claude Agent SDK and Claude Code login, Google's unmodified `agy acp` CLI, and Codex OAuth, with API keys scrubbed so requests bill the subscription you picked.

Live meters in the title bar track your **Claude**, **Codex**, and **AGY** session and weekly limits side by side. Press <kbd>⇧</kbd><kbd>⌘</kbd><kbd>U</kbd> to open Plan Usage with even-pace ticks and reset countdowns, and press <kbd>⌘</kbd><kbd>L</kbd> to switch models mid-conversation.

[Settings, profiles and usage →](app/settings.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Title-bar usage meters and Plan Usage panel showing Claude Code, Codex, and Antigravity limits](assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Title-bar usage meters and Plan Usage panel showing Claude Code, Codex, and Antigravity limits](assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Dynamic sub-agents &amp; total observability</span>

## Delegate across providers, see every command

Ask a Claude session in plain English to delegate a review to Gemini Neon or a test sweep to Codex Sol, optionally in isolated worktrees. Workers can even nest up to three levels deep.

Nothing runs in a black box. Open the **Activity** tab (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>2</kbd>) to watch the session's plan, every worker's live tool calls and report, and every shell command or background job with its full output. Answer a worker's question, steer it directly, or kill a stuck job without leaving the window.

[Working with many agents →](app/agents.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Inspector Activity tab showing Plan progress, gemini-4-neon and gpt-6.2-sol sub-agents, and shell commands](assets/screenshots/app/activity-overview-light.png#only-light)
![Inspector Activity tab showing Plan progress, gemini-4-neon and gpt-6.2-sol sub-agents, and shell commands](assets/screenshots/app/activity-overview-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Live diffs &amp; native editor</span>

## Review edits as the agent writes them

The **Files** tab (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>1</kbd>) streams session changes live as the agent edits files, with unified or side-by-side diffs, branch comparison, and word-level highlights.

Switch to **Source** to edit files directly in the built-in editor with syntax highlighting and [language servers](language-servers.md) for jump to definition and completions. Select any lines in a diff or source file and press <kbd>⌘</kbd><kbd>L</kbd> to drop an exact `@path:Lstart-Lend` reference straight into your prompt.

[Files and changes →](app/files.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted native editor](assets/screenshots/app/inspector-files-editor-light.png#only-light)
![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted native editor](assets/screenshots/app/inspector-files-editor-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Coordinator per project or across all</span>

## Let Conductor triage your fleet

Press <kbd>⌥</kbd><kbd>⌘</kbd><kbd>K</kbd> to open **Conductor**, or open it scoped directly to one repository from the sidebar. Conductor inspects, side-queries, steers, and starts your other sessions.

Click **Summarize Inbox** when several runs finish at once: Conductor checks every waiting, failed, or unread session in scope and sorts them into what needs your input, what is not actually done, and what is ready to mark read or done. Ordinary sessions can also talk to each other across hosts.

[Conductor →](app/conductor.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Docked Conductor scoped to acme-api displaying a three-group Summarize Inbox report](assets/screenshots/app/conductor-summarize-inbox-light.png#only-light)
![Docked Conductor scoped to acme-api displaying a three-group Summarize Inbox report](assets/screenshots/app/conductor-summarize-inbox-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Unread, Inbox &amp; Peek</span>

## Always know what is waiting on you

Group the sidebar by status so sessions needing your attention stay at the top, active runs sit underneath with live spinners, and idle conversations drop below the **IDLE** divider. Filter to **Unread**, jump through waiting sessions with <kbd>⌃</kbd><kbd>⌘</kbd><kbd>U</kbd>, and answer Question notifications in one click.

Hover a session row (or hold <kbd>⌥</kbd>) to open a floating **Peek** card right over your current workspace. Read the latest reply and send a quick follow-up from the card's own composer without switching away from what you were doing.

[Projects and sessions →](app/sessions.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Floating Peek card over the active session showing another session's answer and quick-message composer](assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the active session showing another session's answer and quick-message composer](assets/screenshots/app/peek-card-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Side threads</span>

## Get a second opinion with `/side`

Press <kbd>Ctrl</kbd>+<kbd>Q</kbd> or type `/side` to open a native side-thread drawer beside a running turn without pausing or cluttering the main conversation. Pick a different model or provider in the drawer's model picker, go back and forth on a design question while the main agent keeps coding, and click **Summarize** or **Merge** when you want to send the conclusion back.

[The composer and side threads →](app/composer.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Native side-thread drawer open beside the main session with its own composer, Summarize, and Merge buttons](assets/screenshots/app/side-thread-light.png#only-light)
![Native side-thread drawer open beside the main session with its own composer, Summarize, and Merge buttons](assets/screenshots/app/side-thread-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Backlog &amp; Task Board</span>

## Side issues never get buried

When an agent spots an unrelated bug, missing test, or cleanup opportunity mid-turn, it files a Backlog item tagged with the session that found it instead of derailing your current change or burying a note in scrollback. Turn on the experimental **Task Board** (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>B</kbd>) to manage Backlog, Running, Inbox, and Done across your project.

[Task Board →](app/board.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Task Board for acme-api showing Backlog with agent-filed task, Running, Inbox, and Done columns](assets/screenshots/app/board-overview-light.png#only-light)
![Task Board for acme-api showing Backlog with agent-filed task, Running, Inbox, and Done columns](assets/screenshots/app/board-overview-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Built-in browser</span>

## Preview localhost and hand off logins

Keep a real web browser docked in the **Browser** tab (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>4</kbd>) or expand **Global Browser** (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>G</kbd>) across sessions. Run `/browser pane` to let the agent inspect pages, click elements, and read console errors, then take over in place when a login wall appears (with 1Password and Bitwarden fill) and click **Resume Agent** when you're signed in.

[The built-in browser →](app/browser.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Inspector Browser tab rendering a local Acme Supply Orders page beside the session](assets/screenshots/app/inspector-browser-light.png#only-light)
![Inspector Browser tab rendering a local Acme Supply Orders page beside the session](assets/screenshots/app/inspector-browser-dark.png#only-dark)
</div>
</div>

</section>

<section class="pcode-section pcode-section--bordered" markdown>

<div class="pcode-section__header" markdown>
<span class="pcode-section__eyebrow">Engineered for daily work</span>

## Fast UI on top, battle-tested harness underneath

<p class="pcode-section__lead">Every workflow works across Pcode.app and the terminal CLI, backed by persistent session hosts and Pydantic AI.</p>
</div>

<div class="pcode-grid pcode-grid--3" markdown>

<div class="pcode-card pcode-card--accent" markdown>
<p class="pcode-card__eyebrow">Rendering</p>

### Smooth scrolling that stays put

Natively rendered Markdown, syntax-highlighted code blocks, configurable text reveal, and a layout engine built so visible answer text never jumps upward when tool rows above fold or settle.

[The transcript →](app/transcript.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Shell &amp; jobs</p>

### Long-running commands that wake the agent

Slow test suites, CI watches, and dev servers become tracked background jobs that survive restarts, wait on readiness lines, and wake the agent when they exit so it can fix failures automatically.

[Long-running shell work →](guide/shell.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Branching</p>

### Rewind and fork any conversation

Every conversation is a tree. Press <kbd>⌥</kbd><kbd>⌘</kbd><kbd>3</kbd> (or `/tree`) to jump back to an earlier prompt, edit it, and try another path while keeping the branch you left intact.

[Conversation tree →](conversation-tree.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Memory &amp; automation</p>

### Cross-session recall &amp; schedules

Ask what you decided last week across any worktree using local SQLite full-text search, or set scheduled prompts to triage overnight CI failures and check dependencies automatically.

[Sessions and recall →](sessions.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Terminal UI</p>

### First-class terminal mode on macOS &amp; Linux

Prefer your own terminal or SSH? The CLI writes straight into real terminal scrollback with retroactive toggles (`Ctrl+G`, `Ctrl+Z`, `Ctrl+]`), `/tools`, `/diffs`, and background hosts you can attach from anywhere.

[Scrollback and transparency →](guide/scrollback.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Pydantic AI</p>

### Extend in plain Python

Drop one Python file into `~/.config/pcode/extensions/` (or `.pcode/extensions/` for a repo) to add tools, slash commands, guardrails, or custom sub-agents, and hot-reload with `/reload`.

[Extending pcode →](guide/extending.md){ .pcode-card__link }
</div>

</div>

</section>

<section class="pcode-section pcode-section--compact" markdown>

!!! warning "Permissions and opt-in OS sandbox"
    By default, the agent edits files and runs shell commands with your user
    permissions and no approval prompt. Toggle the OS-level sandbox (macOS
    Seatbelt / Linux `bwrap`) live from the composer's **Full access / Sandbox**
    pill or with `/extensions on sandbox`, and read
    [tool permissions](tools.md#tool-permissions) before pointing pcode at
    sensitive environments.

</section>

<section class="pcode-section pcode-section--bordered" markdown>

<div class="pcode-link-grid">
  <a class="pcode-link-card" href="app/">
    <span class="pcode-link-card__title">Pcode.app Tour →</span>
    <span class="pcode-link-card__desc">Sidebar, composer, transcript, live diffs, Activity, Browser, Conductor, and shortcuts.</span>
  </a>
  <a class="pcode-link-card" href="app/agents/">
    <span class="pcode-link-card__title">Working with Many Agents →</span>
    <span class="pcode-link-card__desc">Cross-provider subscriptions, dynamic sub-agents, Conductor, /side, and inbox triage.</span>
  </a>
  <a class="pcode-link-card" href="guide/scrollback/">
    <span class="pcode-link-card__title">Terminal UI &amp; CLI →</span>
    <span class="pcode-link-card__desc">Real terminal scrollback, live replay toggles, background hosts, and remote workflows.</span>
  </a>
</div>

<div class="pcode-cta-band" markdown>

## Ready to run agents in parallel?

Install Pcode.app and the CLI in one command, sign in with your existing subscription, and open your first repository.

<div class="pcode-install-bar" markdown>
```sh
brew install --cask aweis89/tap/pcode
```
</div>

<div class="pcode-cta-row" markdown>
[Get started](getting-started.md){ .pcode-btn-primary }
[Read the app tour](app/index.md){ .pcode-btn-ghost }
</div>

</div>

</section>

</div>
