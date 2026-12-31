# Working with many agents

Pcode.app is built for running several models and agents side by side rather than babysitting one chat at a time. Mix Claude, Antigravity (Gemini), and ChatGPT (Codex) inside one window, delegate sub-agents across providers while watching and steering them live, hand off independent work into new sessions across projects, and keep track of a busy fleet with Sidebar Inbox and Peek.

## One app, every subscription, working together

Sign in once under **Settings > Providers** (`⌘,`) or with `/login`, and every subscription appears in the same model picker (`⌘L`):

| Provider | Prefix | How it connects |
| --- | --- | --- |
| **Claude** | `claude:` | Anthropic's Claude Agent SDK and Claude Code login (`/login claude`); scrubs API-key env vars so runs bill your subscription. |
| **Antigravity** | `antigravity:` | Google's unmodified `agy acp` CLI over ACP (`/login antigravity`); scrubs Gemini and Google Cloud API keys. |
| **OpenAI Codex** | `openai-codex:` | ChatGPT OAuth PKCE (`/login openai-codex`), with read-only fallback to Codex CLI auth on the Default profile. |

API and local providers (`anthropic:`, `openai:`, `google:`, `openrouter:`, `bedrock:`, Ollama, and others) sit in the same picker. Switch models mid-conversation with `⌘L`, route a single prompt inline with `$provider:model+effort`, configure [Sub-agents](../subagents.md) or [`/advisor`](../model-teams.md#advisor), or set automatic **Rate-Limit Backups** across providers.

![Slim Plan Usage panel showing Claude, Codex, and Antigravity limits](../assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Slim Plan Usage panel showing Claude, Codex, and Antigravity limits](../assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }

*Live subscription meters for Claude, Codex, and Antigravity in the slim Plan Usage panel (`⇧⌘U`): rolling limits, even-pace markers, and reset timers you can leave open beside the transcript. See [settings, profiles and usage](settings.md) for usage details and profile isolation.*

## Delegation vs. handoff

When you want parallel work, pcode separates two patterns cleanly:

| Pattern | Mechanism | What happens |
| --- | --- | --- |
| **Delegation** | Sub-agents (`delegate_task`) | The parent stays responsible. Workers run in clean contexts (optionally on other models or worktrees) and return their reports into the parent's conversation. |
| **Handoff** | New sessions (`start_session`) | The work gets its own long-lived session (own model, worktree, sidebar row, even in another repository). Nothing comes back by default, though the caller can check in later. |

## Dynamic sub-agents across providers

Inside any session, ask your main agent in plain English to delegate sub-tasks to a specific model on another provider. Each worker starts with a clean context and its own plan, so the files it reads and command output it checks never crowd your main conversation:

```text
Delegate two workers in parallel:
1. Have antigravity:gemini-4-neon write edge-case tests for stacked discounts and partial refunds under tests/orders/test_discounts.py.
2. Have openai-codex:gpt-6.2-sol review the diff in acme_api/pricing.py for rounding bugs and report any issues without editing files.
```

Choose the model this session's workers use under **Workers** in the `⌘L` picker. The model pill then shows both, like `Fable 5.2 → Opus 5.5`. Set the default workers for new sessions, limits, and the optional quota spill in **Settings → Agents** (`⌘,`), or change how much one session delegates (`off`, `auto`, `prefer`) with `/agents`. Pcode does not route workers across providers without opt-in. You can also register a standing list of extra models with `/subagents antigravity:gemini-4-neon openai-codex:gpt-6.2-sol`. For parallel editing without collisions, turn on worktrees and worker isolation (`pcode config project set worktree on` and `worker_isolation on`) so each worker gets its own branch for review and merge. See [Sub-agents](../subagents.md) and [worker worktrees](../tools.md#worker-worktrees).

### Sub-agent Overview

Click **All agents** above the editor or type `/agents` to open the **Sub-agent Overview**. Each worker gets a card so you can follow several workers side by side. Type an answer or a message on a card and press `Return` to [steer that worker](../tools.md#talking-to-workers) without interrupting the main turn. For nested workers (`w1.1`, `w1.1.1`), this fills in the main composer instead. Send the message there for the parent to relay.

![Sub-agent Overview with live worker cards below the conversation](../assets/screenshots/app/subagent-overview-light.png#only-light)
![Sub-agent Overview with live worker cards below the conversation](../assets/screenshots/app/subagent-overview-dark.png#only-dark)

- **Pick the workers you want:** click a sub-agent's row in the conversation to open just its card. Each further row you click adds a card beside it. Click the row again, or the card's close button, to put it away. **Show all** brings in the rest of the team.
- **Follow an exchange:** in the main transcript, click a one-line worker message or question to open **Threads** at that message. Right-click and choose **Copy Message** for the full text. Click the delegation itself to see the worker’s card, or **Report** above the editor to read what it found.
- **Read a conversation:** click **Threads** in the Sub-agents bar. Pick a worker on the left (or from the menu in a narrow pane) to read its brief, questions, replies, and reports across delegations. Expand **Activity** for tool calls and streamed output. A blue dot marks an unread thread. Direct messages you send from the app appear in the live thread but aren't saved in session history. Click **Cards** to return to the grid.
- **Open one transcript:** choose **Full transcript** from Threads, click the arrow on a card, or double-click an open card's title. The overview closes and the editor addresses that worker. Click **Main** to return. Your draft follows the worker between cards, threads and the full transcript.
- **Resize or close:** drag the divider to set the split height. Pcode remembers the size. The main editor tucks away unless it has a draft. Click **Composer** to toggle it, or close the overview to return all the space to the conversation.
- **Large teams:** active workers come first. Card previews cap at a readable width and center on large displays, and finished cards fold down to their titles. Scroll the grid to see more workers, or open a card's full transcript or **Threads** to read one worker on its own.
- **Find a question:** click the orange waiting count to scroll to the worker that needs an answer, even when its card is offscreen.
- **Expand the grid:** click the two arrows at the top right to use the conversation space. Click again to restore the conversation. When you're not editing, `Escape` closes **Threads** first, then restores the conversation.

When a worker returns a report, its card shows the report in place. Use **Show activity** to review how it got there, then **Show report** to switch back. Once the team finishes, the next turn clears the pane. Use `/agents` to reopen this session's most recent team, or [Activity](activity.md) (`⌥⌘2`) for the full history.

### Automatic review gates

When a plan step is linked to a worker, pcode requires diff and verification review before that step can be checked off. Legacy [Manager mode](../manager.md) remains available if you want `.pcode/manager/` project memory files.

## Sessions driving other sessions, plus Conductor

Every ordinary session ships with cross-session tools enabled by default, so you do not need a special mode to coordinate across worktrees or repositories:

- **Hand off across projects (`start_session`):** spin up a new session in this repo or another project with its own model, effort, worktree, and optional Task Board link.
- **Query without interrupting (`ask_host`):** run a headless side question against another session's full context even while it is mid-turn, or revive a saved session from last week in its original workspace to ask what it decided.
- **Steer, wait, or stop (`send_to_host`, `wait_for_hosts`, `stop_host`):** nudge another session mid-turn, fan out prompts in parallel, or wait for runs to finish.

```text
Start a new session in acme-web on openai-codex:gpt-6.2-sol to update the checkout form for this field, and ask last week's billing migration session what rounding convention it used.
```

Workers stay read-only across sessions (`list_hosts` and `inspect_host` only), so delegated sub-agents cannot spawn or steer sibling sessions on their own. See [orchestrating other sessions](../sessions.md#conductor-orchestrating-other-sessions) for the full tool reference.

### Conductor per project or across all

**Conductor** (`⌥⌘K`, or scoped to one project from its sidebar header) is a dedicated coordinator card that manages sessions, worktrees, schedules, and Backlog without writing code itself.

![Docked Conductor scoped to acme-api showing a Summarize Inbox triage report](../assets/screenshots/app/conductor-summarize-inbox-light.png#only-light)
![Docked Conductor scoped to acme-api showing a Summarize Inbox triage report](../assets/screenshots/app/conductor-summarize-inbox-dark.png#only-dark)

*Conductor scoped to `acme-api` after running Summarize Inbox.*

Click **Summarize Inbox** when several runs finish at once: Conductor reads every waiting, failed, and unread session in scope, checks git and PR state, and groups them into **Needs you**, **Not actually done** (sessions that stopped early or missed repo rules), and **Ready to mark read/done**, then waits for your confirmation before closing anything out. See [Conductor](conductor.md).

## Side threads that debate and hand off

Press `Ctrl+Q` or type `/side` to open a native side-thread drawer beside a running turn without pausing or cluttering the main conversation.

![Side-thread drawer open beside the main acme-api session with its own composer, Summarize, and Merge buttons](../assets/screenshots/app/side-thread-light.png#only-light)
![Side-thread drawer open beside the main acme-api session with its own composer, Summarize, and Merge buttons](../assets/screenshots/app/side-thread-dark.png#only-dark)

*A `/side` thread docked beside the main conversation with its own model picker and Summarize / Merge buttons.*

- **Multi-model fan-out:** name up to four models in one line (`/side $openai-codex:gpt-6.2-sol+high $antigravity:gemini-4-neon does this break partial refunds?`) to run parallel second opinions against the same snapshot.
- **Debate main live:** a side thread can read main's live plan, wait for it to finish, or go back and forth with main over up to six round trips.
- **Hand off to a new session:** while main keeps coding, ask the side thread to spin up a new session in this repo or another (`start_session`) for follow-up work that does not belong in the current thread.
- **Bring conclusions back:** click **Summarize** (`/summarize`) to steer main mid-turn or start a turn when idle, or **Merge** (`/merge`) when idle and unmoved.

See [side threads](../side-questions.md) for the full workflow.

## Seeing a whole fleet at a glance

Running ten agents across repos is where a terminal UI breaks down. Four Pcode.app features keep a large fleet readable:

![Sidebar grouped by status with a floating Peek card and embedded composer over the active session](../assets/screenshots/app/peek-card-light.png#only-light)
![Sidebar grouped by status with a floating Peek card and embedded composer over the active session](../assets/screenshots/app/peek-card-dark.png#only-dark)

*Status-grouped sidebar with a floating Peek card so you can read and reply without switching sessions.*

- **Status-grouped sidebar and Unread (`⌃⌘U`):** the sidebar lists what needs your attention first (questions, approvals, failures, then unread answers), with active runs beneath and sessions you have read folded under **Read**. Jump straight through waiting sessions with `⌃⌘U`.
- **Peek and quick reply:** hover (or `⌥`-hover) any sidebar row to open **Peek** beside your session when space permits, or over it in a narrower window, read its latest reply, and type a follow-up or mid-turn nudge without switching panes.
- **One-click answers on notifications:** agents raise notifications only when they genuinely need input (`Question`, `Blocked`, `Incomplete`). Suggested choices appear as buttons on the notification card so one click answers and unblocks the session.
- **Agent-filed Backlog and Task Board (`⌥⌘B`):** when an agent spots an unrelated bug or cleanup mid-turn, it files a Backlog item tagged with the session that found it instead of derailing your diff. Launch any Backlog card into its own worktree session from the [Task Board](board.md).

See [projects and sessions](sessions.md) for sidebar, Peek, and notification details.
