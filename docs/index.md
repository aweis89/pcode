---
hide:
  - navigation
  - toc
---

<div class="pcode-landing" markdown>

<section class="pcode-hero" markdown>

<div class="pcode-eyebrow"><span class="pcode-eyebrow__dot"></span>Native macOS app · Apple Silicon &amp; Terminal</div>

# Run many coding agents.<br><span class="pcode-text-gradient">Without the chaos.</span>

<p class="pcode-hero__lead">A native macOS app (plus a full terminal UI) for running Claude, Antigravity, and ChatGPT agents together. Watch a whole fleet of sessions at a glance with Peek, delegate work across providers, and hand off side tasks without losing your place.</p>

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
    <p class="pcode-meta-item__value">Your subscriptions, combined</p>
    <p class="pcode-meta-item__label">Use Claude, Antigravity, and ChatGPT plans together through official SDKs and CLIs, and let one delegate to another.</p>
  </div>
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Smooth native rendering</p>
    <p class="pcode-meta-item__label">Built in Swift and AppKit (no Electron, no terminal flicker): crisp typography, smooth text reveal, and scrolling that never jumps upward.</p>
  </div>
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Fleet-scale UI with Peek</p>
    <p class="pcode-meta-item__label">Status-grouped sidebar across repos, floating Peek replies, worktree isolation, and running turns that survive app restarts.</p>
  </div>
  <div class="pcode-meta-item">
    <p class="pcode-meta-item__value">Live worker observability</p>
    <p class="pcode-meta-item__label">Watch every sub-agent's stream, plan, and diff in real time, and answer or steer workers directly.</p>
  </div>
</div>

<section class="pcode-section pcode-section--bordered" markdown>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Cross-provider subscriptions</span>

## Use your subscriptions together

Mix Claude, Antigravity (Gemini), and ChatGPT (Codex) inside one window and even inside one turn, alongside 25+ API and local providers. Every subscription connects through the provider's official integration (Claude Agent SDK, unmodified `agy acp`, and Codex OAuth) with API keys scrubbed so requests bill the subscription you picked.

Switch models mid-conversation (<kbd>⌘</kbd><kbd>L</kbd>), route a single prompt inline with `$provider:model+effort`, delegate with [Sub-agents](subagents.md) or [`/advisor`](model-teams.md#advisor), or set automatic rate-limit backups. Live meters in the title bar track **Claude**, **Codex**, and **AGY** session and weekly pace side by side.

[Providers and models →](providers.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Title-bar usage meters and Plan Usage panel showing Claude Code, Codex, and Antigravity limits](assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Title-bar usage meters and Plan Usage panel showing Claude Code, Codex, and Antigravity limits](assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Dynamic sub-agents &amp; live observability</span>

## Delegate across providers, steer workers live

Ask a Claude session in plain English to delegate a review to Gemini or a test sweep to Codex, optionally in isolated git worktrees. Workers can nest up to three levels deep, plan steps linked to workers get automatic review gates, and you can tune delegation usage and worker models independently in **Settings → Agents**, the composer, or `/agents` ([Sub-agents](subagents.md)).

Nothing runs in a black box. Open **Activity** (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>2</kbd>) to follow the plan, every worker's live stream and tool calls, and every command output. Answer a worker's question or steer it directly without interrupting the parent turn.

[Working with many agents →](app/agents.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Inspector Activity tab showing Plan progress, gemini-4-neon and gpt-6.2-sol sub-agents, and shell commands](assets/screenshots/app/activity-overview-light.png#only-light)
![Inspector Activity tab showing Plan progress, gemini-4-neon and gpt-6.2-sol sub-agents, and shell commands](assets/screenshots/app/activity-overview-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Beyond a terminal UI</span>

## See a whole fleet at a glance with Peek

Juggling ten agents in terminal tabs means constantly losing track of who is waiting on you. Pcode.app groups your sidebar by status so sessions needing input stay at the top, active runs sit underneath, and idle chats fold out of the way. Jump through waiting sessions with <kbd>⌃</kbd><kbd>⌘</kbd><kbd>U</kbd>, or unblock an agent in one click right from its notification card.

Hover any session row (or hold <kbd>⌥</kbd>) to float a **Peek** card over your workspace. Read the latest answer and send a quick reply or mid-turn nudge from the card's own composer without switching away from what you are working on.

[Projects and sessions →](app/sessions.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Floating Peek card over the active session showing another session's answer and quick-message composer](assets/screenshots/app/peek-card-light.png#only-light)
![Floating Peek card over the active session showing another session's answer and quick-message composer](assets/screenshots/app/peek-card-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Cross-session handoff &amp; Conductor</span>

## Any session can drive other sessions

Sub-agents are for **delegation** when you want a report back in your current context. When you want a clean **handoff**, any ordinary session can spin up a separate session in this repo or another project (with its own model, worktree, and sidebar row), steer a running session, or question another session's full context without interrupting it (`ask_host`, which can even revive a saved session from last week).

Open **Conductor** (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>K</kbd>) for a dedicated coordinator scoped to one repo or your entire fleet. Click **Summarize Inbox** when several runs finish at once: Conductor checks git and PR state to separate what needs your input, what stopped early, and what is actually ready to close.

[Conductor →](app/conductor.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Docked Conductor scoped to acme-api displaying a three-group Summarize Inbox report](assets/screenshots/app/conductor-summarize-inbox-light.png#only-light)
![Docked Conductor scoped to acme-api displaying a three-group Summarize Inbox report](assets/screenshots/app/conductor-summarize-inbox-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Side threads</span>

## Ask, debate, or hand off while main keeps coding

Press <kbd>Ctrl</kbd>+<kbd>Q</kbd> or type `/side` to open a side thread beside an active turn without pausing or cluttering the main conversation. Fan one question out to up to four models at once (`/side $model1 $model2 ...`), let a side thread read and debate main's live plan, or ask it to **hand off a side task to a brand-new session** in this project or another.

When a side thread reaches a conclusion you want in the main run, click **Summarize** to steer the active turn or **Merge** to fold it into history.

[Side threads →](side-questions.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Native side-thread drawer open beside the main session with its own composer, Summarize, and Merge buttons](assets/screenshots/app/side-thread-light.png#only-light)
![Native side-thread drawer open beside the main session with its own composer, Summarize, and Merge buttons](assets/screenshots/app/side-thread-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row pcode-feature-row--reverse" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Live diffs &amp; native editor</span>

## Review edits before they hit disk

The **Files** tab (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>1</kbd>) renders diffs straight from streaming tool arguments as the agent writes them, with unified or side-by-side views and branch comparisons.

Switch to **Source** to edit files in the built-in native editor backed by [language servers](language-servers.md), or select lines in any diff and press <kbd>⌘</kbd><kbd>L</kbd> to drop an exact `@path:Lstart-Lend` reference into your prompt.

[Files and changes →](app/files.md){ .pcode-feature-row__link }
</div>
<div class="pcode-feature-row__media" markdown>
![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted native editor](assets/screenshots/app/inspector-files-editor-light.png#only-light)
![Inspector Files tab in Source mode showing acme/orders.py in the syntax-highlighted native editor](assets/screenshots/app/inspector-files-editor-dark.png#only-dark)
</div>
</div>

<div class="pcode-feature-row" markdown>
<div class="pcode-feature-row__text" markdown>
<span class="pcode-feature-row__kicker">Backlog &amp; Task Board</span>

## Side discoveries stay out of your diff

When an agent spots an unrelated bug, missing test, or cleanup mid-turn, it files a Backlog item tagged with the session that found it instead of derailing your current change or burying a note in scrollback. Open the **Task Board** (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>B</kbd>) to track Backlog, Running, Inbox, and Done across your project, and launch any card in its own worktree session in one click.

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

## Agent browsing with private login handoff

Dock a real browser in the **Browser** tab (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>4</kbd>) or expand **Browser** (<kbd>⌥</kbd><kbd>⌘</kbd><kbd>G</kbd>) across sessions. Choose **Ask agent** to work directly in Browser, or run `/browser` in a coding session to share a tab. When a login wall appears, the agent pauses automatically so you can sign in (with 1Password and Bitwarden fill) without password fields ever reaching the model, then click **Resume Agent**.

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

<p class="pcode-section__lead">Every workflow runs across Pcode.app and the terminal CLI, backed by persistent session hosts and Pydantic AI.</p>
</div>

<div class="pcode-grid pcode-grid--3" markdown>

<div class="pcode-card pcode-card--accent" markdown>
<p class="pcode-card__eyebrow">Sub-agents &amp; routing</p>

### Sub-agents, `/advisor`, and fallback chains

Control delegation (`off`, `auto`, `prefer`) and worker models (`same`, `auto`, or a specific model) independently, consult a stronger `/advisor` only when stuck, or set automatic cross-provider fallback chains when a subscription hits its limit.

[Sub-agents →](subagents.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Native rendering</p>

### Scrolling that never jumps upward

Natively rendered Markdown and code blocks in Swift and AppKit, engineered so visible answer text stays put when tool rows above fold or settle, and running turns survive app restarts.

[The transcript →](app/transcript.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Shell &amp; jobs</p>

### Background jobs that wake the agent

Slow test suites, CI watches, and dev servers become tracked background jobs that survive restarts, wait on readiness lines, and wake the agent when they exit so it can react without polling loops.

[Long-running shell work →](guide/shell.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Branching &amp; memory</p>

### Tree history, recall, and schedules

Every conversation is a `/tree` you can rewind and fork without losing the branch you left. Search and cite past sessions across projects with local full-text search, or let agents schedule their own follow-ups.

[Conversation tree →](conversation-tree.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Terminal UI</p>

### First-class CLI on macOS &amp; Linux

Over SSH or in your own terminal, `pcode` writes into real scrollback with retroactive toggles (`Ctrl+G`, `Ctrl+Z`, `Ctrl+]`), plan-weighted tab progress bars, attachable hosts, and email remote control.

[Scrollback and transparency →](guide/scrollback.md){ .pcode-card__link }
</div>

<div class="pcode-card" markdown>
<p class="pcode-card__eyebrow">Pydantic AI</p>

### Extend in plain Python, refine with `/reflect`

Drop a Python file into `.pcode/extensions/` (or ask pcode to write one for you) to add tools, commands, guardrails, or sub-agents, and run `/reflect` to turn recurring friction into rule and skill updates.

[Extending pcode →](guide/extending.md){ .pcode-card__link }
</div>

</div>

</section>

<section class="pcode-section pcode-section--compact" markdown>

!!! warning "Permissions and opt-in OS sandbox"
    By default, the agent edits files and runs shell commands with your user
    permissions and no approval prompt. Toggle the OS-level sandbox (macOS
    Seatbelt / Linux `bwrap`) live from the composer's **Full access / Sandbox**
    pill or with `/sandbox on`, and read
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
