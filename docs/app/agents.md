# Working with many agents

Pcode.app is built for running several models and agents side by side rather than babysitting one chat at a time. You can mix Claude, Antigravity (Gemini), and ChatGPT (Codex) inside the same window and even inside the same turn, let sessions coordinate with one another or through Conductor, open side threads for a second opinion without stopping work in flight, and stay on top of a busy sidebar without losing your place.

## One app, every provider on your own subscriptions

You do not need separate apps, proxies, or pay-per-token API keys to work across providers. Sign in once under **Settings > Profiles > AI Logins** (`⌘,`) or from the composer with `/login`, and every subscription provider appears in the same model picker (`⌘L`).

| Provider | Model prefix | How it connects |
| --- | --- | --- |
| **Claude** | `claude:` | Uses your Claude subscription through the bundled Claude Code CLI and Claude Agent SDK (`/login claude`). Pcode never reads or stores Claude's credential and clears `ANTHROPIC_API_KEY` and cloud-route variables so runs stay on your subscription. |
| **Antigravity** | `antigravity:` | Uses your Google AI Pro or Ultra subscription by running Google's official Antigravity CLI (`agy acp`) unmodified as an Agent Client Protocol front end (`/login antigravity`, requires `agy` on `PATH`). Clears Gemini and Google Cloud API-key variables so runs bill your subscription. |
| **OpenAI Codex** | `openai-codex:` | Uses your ChatGPT subscription via browser OAuth PKCE (`/login openai-codex`, local callback on port `1455`), with read-only fallback to the Codex CLI's `auth.json` on the Default profile. Never falls back to `OPENAI_API_KEY`. |

API-key providers (`anthropic:`, `openai:`, `google:`, `openrouter:`, `bedrock:`, and others) sit in the same picker alongside your subscriptions; add keys in **Settings > Profiles > Environment & Secrets** if you use them. Switching models with `⌘L` (or `/model`) keeps your conversation, history, plan, and draft intact, and a switch mid-turn takes effect at the next model request. See [providers and models](../providers.md) and [settings, profiles and usage](settings.md) for setup and multi-profile account isolation.

### Watching subscription quota in the title bar

When you spread work across subscriptions, the title bar tracks your remaining quota across **Claude**, **Codex**, and **AGY** side by side. The pill keeps providers in that fixed order so the numbers do not jump around as you switch sessions.

![Title-bar usage meters and Plan Usage panel showing Claude Code, Codex, and Antigravity limits side by side](../assets/screenshots/app/usage-popover-light.png#only-light){ .shot-compact }
![Title-bar usage meters and Plan Usage panel showing Claude Code, Codex, and Antigravity limits side by side](../assets/screenshots/app/usage-popover-dark.png#only-dark){ .shot-compact }

*Live subscription meters for Claude, Codex, and Antigravity in the title bar, with the Plan Usage panel (⇧⌘U) showing rolling limits, even-pace markers, and reset timers.*

- The active session's provider appears in bold with its window labels (such as `5h` and either `wk` or a reset countdown like `4d12h`, or dollar spend on spend-capped plans). Any other non-hidden subscription provider you used in the past 14 days sits beside it in compact form.
- Numbers are colored by spending pace against each window's reset time, not raw percentage alone. Usage stays neutral while on track (or under `25%` used), turns orange at 5 or more percentage points ahead of even pace, and turns red at 15 or more points ahead or once the limit is reached. Without a reset time, orange and red start at `75%` and `90%`.
- Between live syncs (every 5 minutes), Pcode projects percentages from your local usage ledger and marks projected figures with `~` (for example `~42%`).

Click the pill, press `⇧⌘U`, or run `/usage` to open the non-modal **Plan Usage** panel. Each provider card shows **Session (5h)** and **Weekly** progress bars (plus **Extra usage** or **Monthly limit** on Claude, and per-model-family groups on Antigravity) with a vertical even-pace tick mark, reset countdown, estimated API value, and an eye button (**Hide from titlebar** / **Show in titlebar**). See [settings, profiles and usage](settings.md) for the full panel breakdown and automatic **Rate-Limit Backups**.

## Dynamic sub-agents across providers

Inside any session, you can ask your main agent in plain English to delegate sub-tasks to a specific model on another provider. Each sub-agent runs as a full tool-using worker with its own clean context and plan, so the files it reads and command output it checks never crowd your main conversation.

Suppose your main `acme-api` session is running on `claude:claude-fable-5-2` and you have just finished a change to discount stacking. You can fan out verification and a second implementation across your other subscriptions in one prompt:

```text
Delegate two workers in parallel:
1. Have antigravity:gemini-4-neon write edge-case tests for stacked discounts and partial refunds under tests/orders/test_discounts.py.
2. Have openai-codex:gpt-5.6-sol review the diff in acme_api/pricing.py for rounding bugs and report any issues without editing files.
```

The main agent calls `delegate_task` with each `provider:model` name. Pcode resolves that model on demand using your saved login and that model's own defaults and saved `/effort` (a bare model name without a prefix resolves against the session's provider first). If you want the agent to choose among extra models on its own without being named in every prompt, register a standing list with `/subagents`:

```text
/subagents antigravity:gemini-4-neon openai-codex:gpt-5.6-sol
```

To let parallel editing workers change code without colliding, turn on worktrees and worker isolation for the repository:

```sh
pcode config project set worktree on
pcode config project set worker_isolation on
```

With both settings on, each delegated worker starts on its own branch (`task-w1`, `task-w2`) from the parent session's commit, and the main agent reviews and integrates or discards the branch instead of letting workers write over your checkout. See [sub-agents on other models](../tools.md#sub-agents-on-other-models) and [worker worktrees](../tools.md#worker-worktrees).

### Watching and steering workers live in Activity

Press `⌥⌘2` to open the inspector to the **Activity** tab (or run `/agents` in the composer to open it filtered to **Sub-agents**). Every running worker pins to the top under **Active**, with its short model name (`gemini-4-neon`, `gpt-6.2-sol`), workspace mode (`isolated` or `shared`), live phase, worker ID (`w1`, `w2`), and elapsed timer right on the row.

![Claude session delegating sub-agents to gemini-4-neon and gpt-6.2-sol in the Activity tab](../assets/screenshots/app/activity-overview-light.png#only-light)
![Claude session delegating sub-agents to gemini-4-neon and gpt-6.2-sol in the Activity tab](../assets/screenshots/app/activity-overview-dark.png#only-dark)

*A Claude session delegating two parallel review workers — one on gemini-4-neon (Antigravity) and one on gpt-6.2-sol (OpenAI Codex) — watched live in Activity.*

Click any worker row to expand its live stream, plan checklist, tool calls, token usage, worktree branch, and final Markdown report. When a worker needs input, its row and the **Activity** tab header both show an orange `?`.

- Use the input field inside a top-level worker's card (`w1`, `w2`) to click **Answer** or **Send** (or press `Return`) directly without interrupting the parent turn, click **Via Parent** to prefill the main composer, or click **Stop** on a running background worker.
- Workers can delegate sub-agents of their own up to three levels deep under the main session, with dotted IDs such as `w1.1` and `w1.1.1`. Nested rows appear indented under their parent with tree connector lines, stay expanded while anything inside is running or waiting, and fold behind a count chip once the subtree settles.

See [activity and sub-agents](activity.md) for the full inspector controls, [talking to workers](../tools.md#talking-to-workers) for worker messaging, [model teams and advisor](../model-teams.md) when you want a standing pairing of a stronger model with a faster or cheaper one (either letting the stronger model orchestrate workers with `team:NAME`, or keeping the cheaper model in charge and consulting `/advisor` only when needed), and [manager mode](../manager.md) when you want the main agent to act strictly as a coordinator with diff review gates.

## Agents coordinating across sessions, plus Conductor per project

Sub-agents live inside one conversation and disappear when they finish. When you want separate long-lived sessions (each with its own worktree, transcript, and sidebar row) to work together, you have two tools: cross-session controls built into every ordinary session, and **Conductor** (`⌥⌘K`).

### Sessions talking to other sessions

Every regular session ships with the `conductor` extension enabled by default, so you can ask the session you are already in to check on, steer, or launch other sessions in `acme-api` or another repository.

| Tool | Available to | What it does |
| --- | --- | --- |
| `list_hosts` | Main session and workers | Lists open and recently stopped sessions, filterable by workspace path and state (`all`, `working`, `idle`, `stopped`). |
| `inspect_host` | Main session and workers | Reads a live session's in-memory state: plan, running jobs, side threads, current activity, and why it is busy. |
| `ask_host` | Main session only | Runs a headless side question against another session's full context without touching its main conversation or waiting behind an active turn (accepts an optional `model` override; ask for reporting only if you do not want edits, since side questions keep workspace tools). |
| `send_to_host` | Main session only | Sends a prompt to another session's main conversation. Steers a running turn at the next model request or starts a new turn when idle; `wait=False` (default) lets you fan out in parallel. |
| `wait_for_hosts` | Main session only | Waits for one or more running sessions to finish (`mode="all"` or `mode="any"`). |
| `stop_host` | Main session only | Stops another running session. Refuses if it is busy or has a terminal attached unless `force=True`, and never deletes its worktree. |
| `start_session` | Main session only | Spawns a new session in the current project (when `project` is omitted) or another project, with optional `prompt`, `model`/`effort`, `task_id`, `worktree`, and `wait`. |

`ask_host` and `send_to_host` accept either a running host ID or a saved session ID and automatically resume a stopped session in its original workspace. Workers stay read-only (`list_hosts` and `inspect_host`) so delegated sub-agents cannot spawn or steer sibling sessions on their own. For example, from an `acme-api` feature session you can ask:

```text
Start a new session in acme-api on openai-codex:gpt-6.2-sol to audit our SQL migrations for lock risks, wait for it to finish, and summarize what it found.
```

See [orchestrating other sessions](../sessions.md#conductor-orchestrating-other-sessions) for disabling the extension or using it from the terminal.

### Conductor scoped to one project (or across all of them)

**Conductor** (`⌥⌘K`, **View > Conductor**, or the sparkles button in the title bar) is a dedicated coordinator card docked on the right of the window (or popped out into its own window from its `…` menu). It does not write code itself; it manages your sessions, worktrees, schedules, and Task Board across one project or your entire fleet.

![Docked Conductor scoped to acme-api showing a Summarize Inbox triage report](../assets/screenshots/app/conductor-summarize-inbox-light.png#only-light)
![Docked Conductor scoped to acme-api showing a Summarize Inbox triage report](../assets/screenshots/app/conductor-summarize-inbox-dark.png#only-dark)

*Conductor scoped to acme-api after running Summarize Inbox, grouping sessions by status and offering to mark finished work done.*

You can point Conductor at a single project like `acme-api` whenever you want a focused view of that repo's agents:

1. Hover the `acme-api` header in the sidebar and click the sparkles button (**Open Conductor for acme-api**), or open the project's `…` menu and choose **Open in Conductor**.
2. To switch scope later, click the scope chip on the left of Conductor's header and pick **All projects** or any project in that profile. You can also set the default starting scope in **Settings > General > Conductor** under **Scope** (**All projects** or **Current project**).

When Conductor is scoped to `acme-api`, its header counts (**unread**, **running**, **needs you**), quick actions, **Mark all N unread as read**, and **Summarize Inbox** all target `acme-api` (you can still name another project in a prompt if needed).

Click **Summarize Inbox** (the checkmark icon in Conductor's header, its `…` menu, or its empty-state quick action) whenever several sessions finish at once. Conductor reads every waiting, failed, and unread session in scope, fanning out parallel read-only workers when more than three need checking, and returns a three-part triage:

- **Needs you**: questions, blockers, and failed turns.
- **Not actually done**: sessions that stopped early or missed repository rules.
- **Ready to mark read/done**: finished work you can close out.

Conductor then offers to mark the finished sessions read or done, or nudge the unfinished ones, and changes nothing until you confirm. Conductor has its own model and effort in **Settings > General > Conductor** (or `⌘L` / `⌥⌘N` / `⌥⌘P` while Conductor is focused). See [Conductor](conductor.md) for everything it can do.

## Second opinions with `/side`

When a session is mid-turn on a big change in `acme-api` and you want to sanity-check a design decision or ask a quick question, open a **side thread**. Side threads start from a snapshot of the conversation up to the last completed step, run alongside the active turn without interrupting or steering it, and stay out of the main history unless you bring a conclusion back.

![Side-thread drawer open beside the main acme-api session with its own composer, Summarize, and Merge buttons](../assets/screenshots/app/side-thread-light.png#only-light)
![Side-thread drawer open beside the main acme-api session with its own composer, Summarize, and Merge buttons](../assets/screenshots/app/side-thread-dark.png#only-dark)

*A /side thread docked beside the main conversation with its own reply box, model and effort pickers, and one-click Summarize and Merge.*

Open one in whichever way fits the moment:

- Send `/side QUESTION` (or `/btw QUESTION`) from the main composer. Add `$provider:model` and optionally `+effort` anywhere in the line to ask another provider immediately, or name up to four models at once to fan out parallel second opinions:

  ```text
  /side $openai-codex:gpt-5.6-sol+high $antigravity:gemini-4-neon does capping stacked discounts at 60% break partial refunds?
  ```

- Click the **`Side`** pill in the status strip above the composer, press `Ctrl+Q`, or send a bare `/side` to open the native side drawer directly.

The drawer docks beside the transcript on wide panes (and floats over narrow ones) with its own mini-composer, `@ File` picker, **Side Model** pill, and **Thinking Effort** pill (`Default`, `Low`, `Medium`, `High`, `XHigh`). Leave **Side Model** on the session's model to reuse its prompt cache, or switch models for an independent second opinion against the same snapshot. Click the header thread pill (`1/N`) or press `Ctrl+\` to switch between threads, click `+` (**New side thread**) to start another, and press `Esc`, `Ctrl+Q`, or `⌘W` to close the drawer.

When you reach a conclusion, bring it back into the main thread in one click:

- **Summarize** (`/summarize [focus]`): asks the side thread's model to distill the exchange and delivers it to the main session as steering (mid-turn) or as a new turn (when idle). You can also say it in plain words inside the side chat (for example, "send the gist of this to main, focusing on the partial refund check"). Messages delivered from a side thread appear in the main transcript with a `From side thread` header.
- **Merge** (`/merge`): merges the side exchange directly into the main conversation if the session is idle and has not moved on since the thread opened; otherwise it stays saved as a branch in `/tree` (`⌥⌘3`).

Side threads can also check on the main turn live (`inspect_host("self")`, `wait_for_hosts(["self"])`) or go back and forth with the main session (`ask_host("self", ...)` and `send_to_host(target="self", ...)` up to six round-trips per side turn). See [the composer](composer.md) and [Side threads](../side-questions.md).

## Staying on top of a busy fleet

Running five or ten agents across worktrees only works if you can see what needs attention in seconds and deal with it without losing context. Four sidebar and session features handle that loop.

![Sidebar grouped by status with a floating Peek card and embedded composer over the active session](../assets/screenshots/app/peek-card-light.png#only-light)
![Sidebar grouped by status with a floating Peek card and embedded composer over the active session](../assets/screenshots/app/peek-card-dark.png#only-dark)

*Unread and running sessions at the top of the sidebar, with a Peek card floating over the active session so you can read and reply without switching panes.*

### Unread and Inbox

By default, the sidebar uses **Group by Status** (switchable from the sort button in the sidebar toolbar or **View > Group Sessions by Status**). Inside each project, pinned sessions stay at the top whatever they are doing, and the rest sort into three bands:

1. **Inbox**: sessions with an unanswered notification flag, a paused approval, a failed turn, or an unread reply. Waiting sessions come first in the order they started waiting, followed by failed and unread sessions, so the oldest blocker sits at the top.
2. **Running**: sessions currently mid-turn, longest-running first.
3. **Idle**: everything else, tucked beneath a thin **IDLE** divider, most recent first. Click the **IDLE** divider to fold idle sessions out of sight.

Whenever a turn finishes while you are looking elsewhere (even if Pcode.app is in the background or closed), the row gets a blue dot, its project header shows an unread count, and the Dock icon badges the total across all projects (up to `99+`).

| Action | How |
| --- | --- |
| Show one flat list of every unread session (oldest first) | Click **Unread** in the sidebar toolbar |
| Jump to the next unread session | `⌃⌘U` (**Window > Next Unread**) |
| Jump to the previous unread session | `⌃⇧⌘U` (**Window > Previous Unread**) |
| Toggle unread on the current session | `⌥⌘U` (**Window > Mark as Unread** / **Mark as Read**) |

### Peek and quick messaging

You do not have to switch away from your active session to check on another agent or give it a quick nudge:

1. Rest the pointer on any sidebar row to float a **Peek** card beside the sidebar (hold `⌥` while pointing to open it immediately, or right-click a row and choose **Peek**).
2. Read the latest answer or scroll back through the session's transcript.
3. Click the composer at the bottom of the Peek card, type a reply or mid-turn steering instruction, and press `Return`. If the session is closed or asleep, clicking the composer wakes it in place.
4. Press `Esc` to close the card. Your main session stays right where you left it.

### Notifications and one-click answers

Sessions stay quiet for routine finished turns (those use Unread) and raise a notification via `notify_user` only when they need you or have a heads-up:

| Kind | When an agent raises it | Mark | Puts in Inbox |
| --- | --- | --- | --- |
| **Question** | Needs a decision or answer | Orange question mark | Yes |
| **Blocked** | Hit an external wall such as missing credentials or permissions | Red hand | Yes |
| **Incomplete** | Finished only part of the request or could not satisfy a repository rule | Yellow warning triangle | Yes |
| **Notice** | Heads-up that requires no action | Bell | No |

When Pcode.app is in the background, you get a macOS notification with sound. When the app is in front, a card slides in at the top right (staying for 10 seconds, or while hovered). When an agent includes suggested choices on a **Question** notification, they appear as buttons on the card and on the session banner: one click opens the session and sends that choice as your reply.

### Backlog so side issues do not get buried

Mid-turn, an agent working on `acme-api` discount rounding often spots an unrelated bug, a missing test, or a follow-up cleanup. Rather than derailing the current diff or dropping the finding on the floor, both main sessions and delegated workers file it straight to the project's local Backlog with `task_create`, recording the session where it was discovered (shown as a clickable `from a1b2c3` link on the card).

Agents file to the local Backlog store whether or not the **Task Board** UI is enabled, so side discoveries accumulate safely from day one and can be listed from a shell with `pcode task list` at any time.

!!! note "Task Board (experimental)"
    The **Task Board** (`⌥⌘B`), its sidebar **Backlog** section, and `/todo` in the app are hidden until you turn on experimental features in **Settings > General > Experimental > Show unfinished features** (or `pcode config set experimental on`). Turning it on reveals every task your agents have already filed and lets you start any Backlog card in its own worktree session with one click.

See [projects and sessions](sessions.md) for the full sidebar, Peek, and notification reference, and [Task Board](board.md) for working through the Backlog.
