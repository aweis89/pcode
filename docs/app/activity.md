# Activity and sub-agents

Every plan step, sub-agent, shell command, MCP call and background job a session runs is visible live in the inspector's **Activity** tab, with full output and nothing hidden behind summaries. Open it alongside the conversation to watch workers stream in real time, steer or stop them directly, and inspect or reference any command's output.

![Inspector Activity tab showing Plan 3/5, two cross-provider sub-agents, and shell commands](../assets/screenshots/app/activity-overview-light.png#only-light)
![Inspector Activity tab showing Plan 3/5, two cross-provider sub-agents, and shell commands](../assets/screenshots/app/activity-overview-dark.png#only-dark)

*The Activity tab beside a running turn: pinned Plan progress at the top, parallel sub-agents on gemini-4-neon and gpt-6.2-sol, and shell commands below.*

## Opening the Activity tab

Press `⌥⌘2` to open the inspector straight to **Activity**, or click **Activity** in the inspector header. `⌘I` (or the right-sidebar button in the title bar) toggles the inspector, and `⇧⌘F` expands it to full width and back. Drag the inspector's left edge to resize it, or double-click the edge to expand and restore. On a narrow window, the inspector slides over the session as a drawer and `Esc` closes it.

You can also jump straight to Activity from the conversation:

- Type `/agents` in the composer to open Activity filtered to **Sub-agents**.
- Type `/tools` in the composer to open Activity filtered to **Tools**.
- Click the inspect button on a sub-agent or command row in the transcript, or right-click a tool group and choose **Show in Activity**, to jump to and expand that exact entry.
- Click the jobs pill (`1 job`, or a red `1 job failed`) in the status strip above the composer to jump to that background job.

The **Activity** tab header summarizes live state even while you are on **Files** or **Browser**:

| Tab indicator | Meaning |
| --- | --- |
| Orange `?` | One or more sub-agents are waiting on an answer |
| Pulsing dot with count | Sub-agents or commands are currently running |
| Orange dot | Nothing is running, and the latest turn had a failed sub-agent or a command with a non-zero or failed exit |
| Plain count | Total settled sub-agents and main-session tools in this session |

### Idle vs. mid-turn

Before the session runs any tools or sub-agents, the tab shows **No activity yet** (or **No sub-agents** / **No tools yet** under those filters). Once work begins, the toolbar shows a pulsing `N running` count and pins every active sub-agent and running command at the top under **Active** in start order, so rows do not shuffle while you read them.

Finished entries appear below, grouped by turn (**Turn 1**, **Turn 2**, each with the first line of that prompt) with the newest turn first and calls in chronological order inside each turn. Click a turn header to scroll the transcript to that turn. Fast successful commands (under ten seconds) recede visually so running work, slow commands (ten seconds or longer), non-zero exits (tinted orange) and failures (tinted red) stand out in a long list.

Use the segmented control at the top of the tab to switch between **All**, **Sub-agents** and **Tools**, and use the `…` button on the right for **Expand All** and **Collapse All**.

## The plan

When the agent creates a plan, a **Plan** section pins itself above the activity list and stays visible regardless of which filter (**All**, **Sub-agents** or **Tools**) is active. Sessions without a plan hide the section completely.

Click the **Plan** header to collapse or expand the checklist. Its header shows the completed count (`3/6`) and a checkmark once all non-cancelled steps finish, above a thin progress bar. The bar turns green when the plan is complete.

| Step state | Appearance |
| --- | --- |
| Not started | Open circle |
| In progress | Spinner and accent highlight; shows the step's active phrasing |
| Completed | Green checkmark, dimmed text |
| Blocked | Orange exclamation mark and `Blocked` label |
| Cancelled | Minus circle and strikethrough text |

Sub-steps indent beneath their parent step. Long plans cap their height and scroll inside the section, keeping the active step (or the next unstarted or blocked step) in view so a long checklist never pushes sub-agents and commands off screen.

The progress bar weights steps by size (`S` = 1, `M` = 3, `L` = 8, with unsized steps counted as `M`), counts an in-progress step at half its weight, and leaves cancelled steps out. The `completed/total` fraction in the header is a plain step count.

### Following the plan without the inspector

Even with the inspector closed, the status strip above the composer displays the same `Plan n/m` meter and progress bar. Click it, or press `⇧⌘K`, to view the checklist beside the conversation:

- On a wide pane, the checklist docks as a floating card in the right gutter beside the transcript and stays open until you click its close button or press `⇧⌘K`.
- On a narrower pane, it opens as a popover anchored to the meter and closes when you click elsewhere.

![Session with inspector closed and the docked Plan checklist card open in the right gutter](../assets/screenshots/app/plan-gutter-card-light.png#only-light)
![Session with inspector closed and the docked Plan checklist card open in the right gutter](../assets/screenshots/app/plan-gutter-card-dark.png#only-dark)

*Press ⇧⌘K (or click the Plan pill) to pin the checklist in the right gutter even while the inspector is closed.*

See [the composer](composer.md) for the rest of the strip controls.

## Sub-agents

When a session delegates tasks to workers, each sub-agent gets its own row in Activity so you can follow its progress, inspect its tool calls and reasoning, answer its questions, or step in while it runs. For how delegation works and how to ask for sub-agents on other providers' models, see [working with many agents](agents.md) and [parallel agents](../guide/parallel.md).

![Expanded sub-agent row in the Activity tab showing its model, tool count, and formatted report card](../assets/screenshots/app/subagent-detail-light.png#only-light)
![Expanded sub-agent row in the Activity tab showing its model, tool count, and formatted report card](../assets/screenshots/app/subagent-detail-dark.png#only-dark)

*Expanding a sub-agent row opens its live tool stream, model and token metadata, and final report card.*

### Reading a sub-agent row

Each row shows:

- Status icon on the left: spinner (**Running**), orange `?` (**Waiting** on an answer), green checkmark (**Done**), red `×` (**Failed**), or grey slash (**Cancelled**).
- The worker's purpose or task title.
- A subtitle combining any non-default details separated by `·`: custom agent type (if not the built-in worker), model name when delegated to another model, workspace mode (`isolated` or `shared`), live phase (`Waiting for model`, `Thinking`, `Working`, `Responding`, or `? asks parent`), tool call count once settled, and manager review outcome (`reviewed` or `rejected`).
- Trailing worker ID chip (`w1`, `w2`) and a live or final elapsed timer.

When a session delegates a worker to a different provider's model (for example, a session on Claude Fable delegating a review to Antigravity's `antigravity:gemini-4-neon`, or to Codex's `openai-codex:gpt-6-astra`), the model's short name (`gemini-4-neon` or `gpt-6-astra`) appears right in that worker's subtitle so you can tell at a glance which model is running each piece of work.

### Nested sub-agents

Workers can delegate sub-agents of their own (up to three levels deep under the main session), which receive dotted IDs such as `w1.1`. Nested workers appear directly below their parent row, indented with tree connector lines, so the hierarchy is visible without opening anything.

While a parent or any worker beneath it is running or waiting, its subtree stays expanded. Once an entire subtree settles, it folds under its parent row behind a small chip showing how many sub-agents are hidden. When folded, that chip picks up the loudest state inside: orange if a nested worker is waiting on an answer, red if one failed, or the accent color if one is still running. Click the chip to fold or unfold that subtree, or open the `…` toolbar menu for **Show All Sub-agents** and **Hide Finished Sub-agents**.

### Inspecting a worker's live stream, tool calls and report

Click any sub-agent row to expand its detail card in place. At the top, a summary bar shows the status label, total tool call count, token usage (for example `12.4k tok`), the git branch name for an isolated worktree worker (`task-w1`), and a **Show in Transcript** button (also on right-click).

Below the summary bar, the card shows each part of the worker's run as it arrives:

- A collapsible **Prompt** disclosure with the full brief, whenever it differs from the row's short title.
- A live **Plan (n/m)** checklist while the worker maintains its own plan.
- An **Activity** (or **`N tool calls · Read ×4 · Shell ×2`**) section embedding a live view of the worker's streamed text, thinking and every nested tool call in order, with a red `N failed` count if any call failed. It opens automatically while the worker runs and stays open after it finishes if you were watching; for already-finished workers, click the bar to open it. File links inside open in the inspector's **Files** tab.
- A **Report** section once the worker finishes, rendered as Markdown with clickable file links and copyable code blocks. Long reports show the first 40 lines with **Show N more lines**, **Show all** and **Show less** controls, and large spilled reports load automatically from disk. Click **Copy** to copy the full Markdown report.

For isolated worktree workers, the subtitle displays `isolated` and the summary bar displays the worker's task branch. See [worker worktrees](../tools.md#worker-worktrees) for how those branches are reviewed, integrated or discarded.

### Answering, messaging and stopping a worker

When a worker asks the parent a question, its status switches to **Waiting** (orange `?` on both the row and the **Activity** tab) and its expanded card displays an orange **Question from wN** banner along with any `If unanswered:` fallback the worker named.

While a worker is running or waiting, the control bar inside its card lets you steer it directly:

| Control | What it does |
| --- | --- |
| Text field + **Answer** / **Send** (or `Return`) | On top-level workers (`w1`, `w2`), delivers your answer immediately or queues a steering message before the worker's next step without interrupting the parent turn |
| **Via Parent** | Prefills `Answer for w1:` or `Message for w1:` in the main composer so the parent agent relays it |
| **Stop** | Stops a running background worker directly. A foreground worker the parent turn is synchronously waiting on cannot be stopped directly; steer the parent first (which moves the worker to the background) or cancel the turn |

Nested workers (`w1.1`) are managed by their own parent rather than the session's top-level hub, so **Answer**, **Message** and **Stop** prefill the main composer for the parent agent to relay. See [talking to workers](../tools.md#talking-to-workers) for how worker messaging works across the session.

## Commands, tools and background jobs

The **Tools** view is the live log of every shell command, background job, MCP call and external tool the session runs, alongside your own `!command` runs (see [`!command`](../commands.md#running-a-command-yourself-command)). File reads, searches and edits stay out of **Tools** because edits belong in [files and changes](files.md) and reads are already in [the transcript](transcript.md).

![Expanded background shell command in Activity > Tools showing command line, live output, and action buttons](../assets/screenshots/app/command-live-output-light.png#only-light)
![Expanded background shell command in Activity > Tools showing command line, live output, and action buttons](../assets/screenshots/app/command-live-output-dark.png#only-dark)

*Expanding any command or background job (BG) reveals its full command line, output, and Wrap, Copy Output, and Reference actions.*

### Filtering tools and including sub-agent commands

By default, **All** and **Tools** list the main session's calls while each sub-agent's own commands live inside its expanded card. Whenever the session has more than one tool category, calls across two or more MCP servers, or commands run by sub-agents, a filter menu appears in the toolbar:

- **Tool Type**: **All Tools**, **Shell** (shell commands, `!command` and background jobs), **MCP** (MCP server searches and tool calls), and **Other** (web search, page fetch, code runs, workflows, advisor and extension tools). Only categories present in the session are listed.
- **MCP Servers**: appears once the session calls two or more MCP servers, letting you narrow the list to a single server.
- **Include Sub-agent Tools (N)**: switches to **Tools** and pulls every sub-agent's shell, MCP and external tool calls into the same flat list, tagged with each worker's ID chip (`w1`, `w2`), so nothing a worker ran is out of sight.
- **Reset Filters**: returns to all main-session tools.

There is no failures-only filter inside the Activity tab; failed calls and non-zero exit commands are tinted red or orange with an `exit N` chip so you can spot them while scanning.

### Reading a tool row and its full output

Each row displays a status icon, a tool-kind icon (terminal, puzzle piece for MCP, globe for web tools, wrench for other tools), the command or `server / tool` title, trailing chips (`wN` for sub-agent tools, `BG` for background jobs, `exit N` for non-zero exits), and duration. Hover a truncated row to read the full command in a tooltip, or right-click for **Show in Transcript**, **Copy Command** (or **Copy Arguments**) and **Copy Output** (or **Copy Result**).

Click any row to expand its detail pane. Long or multiline shell commands show up to eight lines in place (with a copy button that takes the whole command), while MCP and other tools show a formatted **Arguments** box with its own copy button. Underneath sit a status pill (**Running**, **Background · Running**, **Background · Done**, **Exit N**, **Failed** or **Failed · Exit N**) and the job ID chip (`j1`, `j2`) when the command is a shell job.

Output streams into a selectable monospace pane that auto-scrolls to the bottom while running. Scroll up to read earlier lines and auto-scrolling pauses until you scroll back down or click **Tail**. When a command produces more output than is kept inline, an **Output truncated** bar appears at the bottom with **Load full output** (and **Open file** when backed by a local spill file) so you can inspect the complete log in place.

| Button | What it does |
| --- | --- |
| **Wrap** | Toggles line wrapping for command output (saved across sessions) |
| **Tail** | Shown when you scroll up on a running command; jumps back to the bottom and resumes following |
| **Kill** | Shown on running background jobs; stops the job and every process it started |
| **Copy Cmd** | Shown on short single-line shell commands; copies the command text |
| **Copy Output** / **Copy Result** | Copies the full output (including loaded spilled output) |
| **Reference** | Inserts a formatted summary and excerpt (up to 30 lines) into the composer so you can ask the agent about it |
| **Show in Transcript** | Scrolls the conversation to that call |

### Background jobs and `/jobs`

Shell commands that keep running in the background stay pinned in **Active** after the turn ends, marked `BG` and `Background · Running`, until they exit or you click **Kill**. If a background job exits non-zero or fails after the turn has ended, the status strip above the composer shows a red pill (`1 job failed`, or `2 jobs · 1 failed` when others are still running). Clicking that pill clears the alert and jumps straight to the failed job in Activity.

Running `/jobs` in the composer opens a **Jobs** sheet listing currently running background jobs with **Watch** / **Unwatch**, **Stop**, **Refresh** and **Stop All** buttons. The direct subcommands (`/jobs stop ID`, `/jobs stop all`, `/jobs watch ID`, `/jobs unwatch`) also work from the composer.

For how pcode treats long-running shell commands and job-wake, see [a shell for long-running work](../guide/shell.md) and [shell jobs](../tools.md#shell-jobs). For the terminal equivalents of this tab, see [tool-call inspector](../commands.md#tool-call-inspector) and [`/jobs`](../commands.md#slash-commands).

## Activity outside the inspector

You do not have to keep the inspector open to know what a session is doing.

![Close-up of the mid-turn composer status strip showing phase spinner, jobs pill, Plan 3/5 meter, Side, and Thinking](../assets/screenshots/app/composer-status-strip-light.png#only-light){ .shot-medium }
![Close-up of the mid-turn composer status strip showing phase spinner, jobs pill, Plan 3/5 meter, Side, and Thinking](../assets/screenshots/app/composer-status-strip-dark.png#only-dark){ .shot-medium }

*The status strip above the composer surfaces phase, elapsed time, running jobs, and Plan progress without shifting the transcript.*

### Status strip above the composer

While a turn is running, the strip above the composer shows an animated spinner, the current phase (`Waiting for model`, `Thinking`, `Working`, `Running…`, `Responding`, and so on) and an elapsed timer once a phase passes one second. Click the spinner to cycle through its visual styles. Between turns, the left side shows the last turn's outcome icon and the session's name, or rotating tips on a brand-new session (paused while you type).

The right side of the strip surfaces live indicators as they apply:

- Pending mid-turn messages (`1 steering`, `2 queued`).
- Running or post-turn failed background jobs (`1 job`, or red `1 job failed`), clickable to open in Activity.
- The `Plan n/m` progress meter, clickable (or `⇧⌘K`) to toggle the plan checklist.
- The MCP server indicator, `/btw` side-thread pill, and **Thinking** toggle.

Pcode.app replaces the terminal's inline [activity panel](../commands.md#activity-panel) with this strip and the inspector's **Activity** tab, so `/show-activity`, `/show-tasks`, `/autohide-tasks` and `/show-commands` are terminal-only.

### Title bar, sidebar and background sessions

Because every session runs in its own background host process, switching away leaves running turns, sub-agents and background jobs untouched. The window title bar shows a spinner, waiting indicator or failed dot beside the active session's title, and each sidebar row shows live state: a spinner while running, an orange dot or attention icon while waiting on you, a red dot after a failure, or a blue dot for an unread answer (collapsed project headers surface those states too; see [projects and sessions](sessions.md)).

While the inspector is closed or you are viewing another session, each host keeps streaming events. Background job updates reach the composer's jobs pill right away, opening the inspector or switching back to the session catches up with all accumulated sub-agent and tool activity immediately, and reopening a saved session replays its past commands and sub-agents from its journal.

## Keyboard shortcuts

Rows and buttons inside the Activity list are operated with the pointer; the shortcuts below control the panel, the plan card and worker replies. See [keyboard shortcuts](shortcuts.md) for the full list.

| Key | Action |
| --- | --- |
| `⌥⌘2` | Open the inspector to the **Activity** tab |
| `⌘I` | Show or hide the inspector |
| `⇧⌘F` | Expand the inspector to full width, or restore the split |
| `⇧⌘K` | Show or hide the plan checklist (gutter card or popover) |
| `Esc` | Close the inspector when shown as a narrow-window drawer, or restore from full width (outside an active text field) |
| `Return` | Send the answer or message while focused in a sub-agent's input field |
