# Activity and sub-agents

For live work, a compact **Active agents** strip appears at the top of the Activity view whenever the current turn has sub-agents (letting you switch between **Main** and any worker's live stream or answer pending questions right in the pane), and clicking the **Sub-agents** bar below the conversation opens the [Sub-agent Overview](agents.md#sub-agent-overview). Use `/agents` to bring back the most recent team.

For the session's full history, open **Activity** from the toolbar or press `⌥⌘2`. The inspector shows the plan, workers, and commands beside the conversation. Use `/tools` to open the **Tools** filter directly, then **Reference** to bring command output into [the composer](composer.md).

Choose a worker model in the **Workers** row of the `⌘L` picker. For session overrides, see [Sub-agents](../subagents.md).

![Inspector Activity tab showing Plan 3/5, two cross-provider sub-agents, and shell commands](../assets/screenshots/app/activity-overview-light.png#only-light)
![Inspector Activity tab showing Plan 3/5, two cross-provider sub-agents, and shell commands](../assets/screenshots/app/activity-overview-dark.png#only-dark)

*The Activity tab beside a running turn: pinned Plan progress at the top, parallel sub-agents on gemini-4-neon and gpt-6.2-sol, and shell commands below.*

## Live sub-agents, direct steering, and nesting

When a session delegates work, every worker gets a live row in Activity with its task title, worker ID (`w1`, `w2`), elapsed timer, and non-default metadata: custom agent type, workspace mode (`isolated` or `shared`), live phase, and cross-provider model short name (for example `gemini-4-neon` or `gpt-6-astra` when a Claude session delegates to Antigravity or Codex). For how delegation works across providers, see [working with many agents](agents.md) and [parallel agents](../guide/parallel.md).

![Expanded sub-agent row in the Activity tab showing its model, tool count, and formatted report card](../assets/screenshots/app/subagent-detail-light.png#only-light)
![Expanded sub-agent row in the Activity tab showing its model, tool count, and formatted report card](../assets/screenshots/app/subagent-detail-dark.png#only-dark)

*Expanding a sub-agent row opens its live tool stream, model and token metadata, and final report card.*

### Inspecting a worker live

Click any sub-agent row to expand its detail card in place:

- Summary bar with total tool count, token usage (`12.4k tok`), git branch name for an isolated worktree worker (`task-w1`; see [worker worktrees](../tools.md#worker-worktrees)), and **Show in Transcript**.
- Full brief (collapsible when different from the row title) and the worker's own live **Plan (n/m)** checklist.
- Live **Activity** stream showing the worker's streamed text, thinking, and every nested tool call in order (with a red failure count if any call failed). It opens automatically while the worker runs and stays open after completion if you were watching. File links inside open directly in [Files](files.md).
- Rendered Markdown **Report** once finished, with clickable file links, copyable code blocks, and automatic loading of large spilled reports from disk.

### Answering and steering without interrupting the parent

When a worker asks the parent a question, its row and the **Activity** tab header flag an orange `?`, and its expanded card displays the question alongside any `If unanswered:` fallback the worker named.

While a worker is running or waiting, the control bar inside its card lets you step in directly:

- Type into the card's input field and press `Return` (or click **Answer** / **Send**) on top-level workers (`w1`, `w2`) to deliver an answer immediately or queue a steering message before the worker's next step, without interrupting the parent turn.
- Click **Via Parent** to prefill `Answer for w1:` or `Message for w1:` in the main composer when you want the parent agent to relay it.
- Click **Stop** to terminate a background worker directly. A foreground worker the parent turn is synchronously awaiting cannot be stopped directly; steer the parent first (moving the worker to the background) or cancel the turn.

See [talking to workers](../tools.md#talking-to-workers) for how worker messaging works across the session.

### Nesting up to three levels deep

Workers can spawn sub-agents of their own up to three levels deep under the main session (`w1.1`, `w1.1.1`), shown indented beneath their parent with tree connector lines. Active subtrees stay expanded; once an entire subtree settles, it folds into a single chip showing how many nested workers are hidden and carrying the loudest state inside (waiting, failed, or running).

Because nested workers are managed by their own parent rather than the session's top-level hub, **Answer**, **Message**, and **Stop** on nested cards prefill the main composer for the parent agent to relay.

## Commands, tools, and referencing output

The **Tools** view logs every shell command, background job, MCP call, external tool, and `!command` run (see [`!command`](../commands.md#running-a-command-yourself-command)). File edits stay in [Files](files.md) and reads stay in [the transcript](transcript.md).

Active workers and running commands stay pinned under **Active** in start order so rows do not shuffle while you read. Finished work groups by turn (newest turn first; click a turn header to jump there in the transcript). Fast successful commands (under 10 seconds) visually recede so running work, slow commands, non-zero exits (tinted orange with `exit N`), and failures (tinted red) stand out.

When a session uses multiple tool types, calls multiple MCP servers, or runs tools inside sub-agents, the toolbar filter menu adds:

- **Tool Type** (**Shell**, **MCP**, **Other**) and per-server **MCP Servers** filters.
- **Include Sub-agent Tools (N)**, which pulls every worker's shell, MCP, and external tool calls into the same flat **Tools** list tagged with each worker's ID chip (`w1`, `w2`).

Click any tool row to inspect full multiline commands or formatted MCP arguments, watch live streaming output (scrolling up pauses auto-scroll until you click **Tail**), and load full output from disk when large logs spill. Expanded rows give you two actions built for fast follow-up:

- **Reference** inserts a formatted summary and excerpt (up to 30 lines) straight into the composer so you can ask the agent about a traceback, test failure, or log line without copy-pasting.
- **Kill** stops a running background job and every process it spawned.

### Background jobs and `/jobs`

Shell commands that keep running after a turn ends stay pinned in **Active** (`BG`) until they exit or you click **Kill**. If a background job exits non-zero or fails after the turn finishes, a red pill (`1 job failed`) appears above the composer; clicking it clears the alert and jumps straight to that job in Activity.

Run `/jobs` in the composer for the **Jobs** sheet (**Watch** / **Unwatch**, **Stop**, **Stop All**), or use `/jobs stop ID`, `/jobs stop all`, `/jobs watch ID`, and `/jobs unwatch`. See [a shell for long-running work](../guide/shell.md), [shell jobs](../tools.md#shell-jobs), and [tool-call inspector](../commands.md#tool-call-inspector).

## Size-weighted Plan progress

When the agent creates a plan, a **Plan** section pins above the activity list across every filter (**All**, **Sub-agents**, **Tools**) and scrolls internally around the active or next blocked step so long checklists never push workers off screen.

The progress bar weights steps by size (`S` = 1, `M` = 3, `L` = 8, unsized steps counted as `M`), credits an in-progress step at half its weight, and leaves cancelled steps out, while the `n/m` header stays a plain step count.

Even with the inspector closed, the same `Plan n/m` meter sits above the composer. Click it or press `⇧⌘K` to pin the checklist in the right gutter beside the transcript (or as a popover on narrower panes).

![Session with inspector closed and the docked Plan checklist card open in the right gutter](../assets/screenshots/app/plan-gutter-card-light.png#only-light)
![Session with inspector closed and the docked Plan checklist card open in the right gutter](../assets/screenshots/app/plan-gutter-card-dark.png#only-dark)

*Press ⇧⌘K (or click the Plan pill) to pin the checklist in the right gutter even while the inspector is closed.*

## Live status outside the inspector and journal replay

You do not need to keep Activity open to track a session or inspect past work.

![Close-up of the mid-turn composer status strip showing phase spinner, jobs pill, Plan 3/5 meter, Side, and Thinking](../assets/screenshots/app/composer-status-strip-light.png#only-light){ .shot-medium }
![Close-up of the mid-turn composer status strip showing phase spinner, jobs pill, Plan 3/5 meter, Side, and Thinking](../assets/screenshots/app/composer-status-strip-dark.png#only-dark){ .shot-medium }

*The status strip above the composer surfaces phase, elapsed time, running jobs, and Plan progress without shifting the transcript.*

- The **Activity** tab header shows an orange `?` while any worker is waiting on an answer, a pulsing dot with the running count while work is active, or an orange dot if the latest turn had a failed worker or non-zero exit.
- The status strip above the composer tracks the current phase and elapsed timer, what the running tool is working on (such as the command or file), a clickable badge when a worker needs your answer, pending steering/queued messages, clickable background job pills, the `Plan n/m` meter, MCP status, `/btw` side threads, and the **Thinking** toggle (see [the composer](composer.md)). Pcode.app replaces the terminal's inline [activity panel](../commands.md#activity-panel) with this strip and the Activity tab, so `/show-activity`, `/show-tasks`, `/autohide-tasks`, and `/show-commands` are terminal-only.
- Each session runs in its own background host process, so switching sessions leaves running turns, sub-agents, and background jobs untouched while sidebar rows and the title bar surface live running, waiting, unread, and failure states (see [projects and sessions](sessions.md)).
- When you reopen a closed or saved session, Activity replays its past sub-agents, reports, and commands from the session journal.

See [keyboard shortcuts](shortcuts.md) for inspector and plan-card shortcuts.
