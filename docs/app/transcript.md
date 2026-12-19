# The transcript

The transcript renders your conversation natively with Swift and AppKit: no Electron, no web view, and no terminal cell grid or flicker. Markdown, inline reasoning, tool runs, and unified diffs scroll smoothly and stay visually anchored while the agent works.

![Native transcript showing prompt band, inline thinking block, collapsed tool summaries, Markdown answer, and Python code block](../assets/screenshots/app/transcript-light.png#only-light)
![Native transcript showing prompt band, inline thinking block, collapsed tool summaries, Markdown answer, and Python code block](../assets/screenshots/app/transcript-dark.png#only-dark)

*A finished turn in the native transcript: full-bleed prompt band, inline thinking block, collapsed tool groups, rich Markdown, and syntax-highlighted code with Copy.*

## Activity and Results

Use **Activity | Split | Results** at the top of the main session pane. **Activity** is the transcript described on this page: what the session is doing, in the order it happened. **Results** is what came out of it:

- **Needs you** lists anything waiting on you (a question, an approval, a sub-agent's question, work that is ready for review or blocked), each with its action. Answering a sub-agent's question jumps straight to that worker in Activity so you can reply inline without opening the inspector.
- **Current work** stays compact above the answer, showing the session's active pull request (`branch → base`, checks, review status, last-checked time, and a **Refresh** button to re-check GitHub without starting another turn) and an expandable list of changed files that opens directly in [Files](files.md).
- **Answer** is the latest final answer in full, exactly as the model wrote it, with **Copy**, **Show in transcript**, **Branch** (on earlier turns), and **Fork**. Earlier answers are listed below it, newest first, each named by the prompt that produced it.
- **Completed artifacts and evidence** sit below the answer so they never push it down: earlier pull requests opened by the session with live GitHub status, observed verification runs (tests, lint, typecheck, and build commands with pass/fail status, exit codes, and expandable output), finished sub-agent outcomes and review findings with expandable Markdown reports, newly created documents, browser pages and downloads, and model-reported **Plan steps** (kept clearly separate from verified command and GitHub state).

Choose **Split** to keep watching Activity above a live tray of work cards. The tray shares space with the sub-agent grid. Click **⅓** or **½** to change its height across sessions, expand it for full Results, or close it to return to Activity. Split stays on for follow-ups in that session until you switch views or open the worker grid.

Outside Split, Pcode picks the view for you. Sending a prompt or opening a running session shows Activity. Opening an idle session, a review item, or a past pull request shows Results, and so does a turn finishing while you are following along. Opening a worker question switches straight to Activity with that worker selected. If you have scrolled up to read earlier activity when a turn finishes, the view stays where it is and offers **View results**. When you switch by hand, your choice is kept for that session until the next prompt or the end of the next turn. Each view keeps its own scroll position.

While a turn is running, Results keeps showing the last finished answer and marks the session as working; a half-written reply is never shown as the answer.

## Native rendering, smooth reveal, and layout stability

Visible answer text on screen never jumps upward because a row above it changed height on its own. When a tool call finishes, a live output line clears, or consecutive rows fold above the prose you are reading, the transcript holds the text in place until it scrolls out of view. Only expanding or collapsing a row yourself moves content below it.

Prose and code render directly through native macOS text layout: **Sans + Mono** by default (Avenir for prose and bundled JetBrains Mono for code and tool rows, or all-**Mono**), with tabular digits, right-aligned numeric table columns, syntax-highlighted code blocks with copy buttons, and horizontal scrolling for wide tables and code blocks. File paths the agent mentions (such as `src/orders.py:42`) resolve against your workspace on hover and open directly to that line in the [Files tab](files.md).

Completed Markdown blocks settle before they appear, so streamed replies never flash raw `**bold**` markers or re-wrap mid-word. You can pick **Rows** (default), **Typed**, or **Off** in **Settings > Transcript > Streaming**, optionally layering **Blur and rise** or **Accent tint** edge effects and previewing them live in **Window > Text Reveal Playground**. Scrolling up pauses auto-follow so new output never yanks you back down.

When you open an unread session after the turn finishes, the transcript shows the start of the latest answer. Click the up chevron to return to your previous position, or to the **New** divider if only the unread boundary is available.

## Reading a turn

Prompts keep your literal text, style inline `` `code` `` spans, and link workspace file paths. Change how prompts are framed (**Full-Bleed Band** by default, **Left Soft Wash**, **Right Soft Pill**, or **Accent Bar**) via `/prompt-style` or the context menu. Hover any prompt to edit it and start a new branch; when sibling branches exist, an inline `‹ 2/3 ›` switcher lets you flip between them right in place.

Automated messages use **event cards** instead of your prompt style. Click a card header to expand or collapse it. Successful jobs, scheduled follow-ups, and agent reports start compact; failures, questions, and instructions from Conductor or a side thread open with their text visible. Adjacent routine results share a summary you can expand to see each one. Use the action on a card to inspect output or answer a worker without losing your place.

Progress notes the agent writes between tool calls render at full size in Activity so you can follow its investigation and decisions as they happen (final answers still stand out with their copy, branch, and fork actions). If you prefer quieter transcripts, turn on **Dim progress notes** in **Settings > Transcript** to clamp them to two dimmed lines and fold them into work groups. Final answers and direct replies to steering messages always stay full size.

Model reasoning is shown by default in Activity, set slightly back from final answers beside a left hairline rail that pulses while streaming. Toggle reasoning per session with the **Thinking** pill above the composer or `/show-thinking`; hidden thoughts stay recorded and appear immediately when turned back on.

When a turn spawns sub-agents, a compact **Active agents** strip stays pinned below the session view switcher showing **Main** and each worker's current operation, live elapsed clock, and status. Finished workers collapse into a count you can expand. Click any worker chip to watch its live stream in place without losing your scroll position in Main, or to answer a worker's pending question directly.

## Expandable tool calls, diffs, and hover peek

Running tools stay inline with an accent-colored spinner and a right-aligned clock. Waiting for a running background job updates its original row rather than adding another clock. With tool grouping enabled, a failed delegation followed immediately by a successful retry of the same task is tucked under the replacement agent. Expand it to see the earlier attempt.

Running shell commands stream up to their five newest output lines (`│` / `╰`) directly underneath so you can follow a build or test run without opening the inspector. Live file edits (up to 60 lines) open with their inline diff while they arrive when **Edits and writes** auto-expand is on, and stay open until you close them. Failed tool calls and commands that exit non-zero with output keep their own row with their closing lines in failure colour instead of folding into a collapsed group. Once two or more consecutive routine tool or edit calls finish, they fold into a single expandable summary row showing the count, file edits, and the other top categories (such as `18 tools · 4 edits · 11 shells · 3 reads`). Sub-agents keep their own row with a live step ticker, expanding to reveal their report and nested calls. Toggle grouping with `/group-tools` or in **Settings > Transcript**.

In **Settings > Transcript > Auto-expand tool groups**, choose which calls open their containing groups. **Edits and writes** is on by default so you can see filenames and line counts without opening each diff. Searches and file listings, file reads, and shell commands are opt-in. You can still collapse a group yourself.

Background commands and sub-agents are the rows worth following, so each shows how it ended: a checkmark, or a red mark with its exit code beside the clock. A row's job id and output line count appear when you hover it.

A long stretch of work would otherwise alternate between those rows and the summaries of the tools between them. Once a stretch has three such summaries it is organized instead: finished commands under a **Commands** heading, finished sub-agents under **Sub-agents**, file changes under **Edits**, one summary row for the remaining tools and notes, then whatever is still running, in the order it started. A command or sub-agent joins its section when it finishes. Expanding the summary row shows the stretch in order again, with a dim line marking where each command and sub-agent ran.

![Expanded tool group revealing individual plan, file edit, and shell command rows](../assets/screenshots/app/transcript-tools-expanded-light.png#only-light)
![Expanded tool group revealing individual plan, file edit, and shell command rows](../assets/screenshots/app/transcript-tools-expanded-dark.png#only-dark)

*Clicking a folded tool group expands its individual calls (file edits with +/− counts and shell commands) without shifting text above.*

- Click any folded tool group, shell command, or edit row to expand full output or a color-coded inline unified diff (long cards include a **Collapse** bar at the bottom so you do not have to scroll back up).
- Hover a collapsed row for a moment to float a non-blocking preview card (the calls inside a tool group, the start of a command's output or patch, or a sub-agent's report) without shifting the transcript.
- Hover buttons on tool, edit, and file-read rows jump straight to the diff, file line, or command in [Files](files.md) or [Activity](activity.md). On a sub-agent row, the inspect button focuses that worker's card in the [Sub-agent Overview](agents.md#sub-agent-overview).

## Finding, selecting, and copying

Press `⌘F` (even while focus is in the composer) to search across prompts, answers, code blocks, tables, and expanded rows. See [keyboard shortcuts](shortcuts.md) for all transcript shortcuts.

Selection tracks the transcript content rather than individual views, so dragging across mixed prose, code, and expanded rows survives scrolling offscreen and live streaming at the bottom. Focus never gets trapped in the transcript: `⌘C` copies your transcript selection even after focus returns to the composer (as long as the composer has no selection of its own), and typing any character hands focus straight back to the composer. Selecting across a collapsed mid-turn note copies the entire note.

For formatted copies, use the answer copy button (raw Markdown), **Copy** on blockquotes, code blocks, diffs, and tool cards, or `/copy` for a searchable picker of recent responses, quotes, and code blocks.

## Conversation tree (`⌥⌘T`)

Press `⌥⌘T`, run `/tree`, or choose **Show in Tree** on any turn to open the **Conversation Tree**. It maps every turn, branch, `/btw` side thread, and **Compacted** checkpoint in the session as a visual rail graph, marking **HEAD**, **IN VIEW**, branch origins (`from #2`), tool counts, and failed or cancelled turns. Filter turns by text or toggle inactive branches, `/btw` rows, and compactions.

Selecting any turn (with a full prompt and response preview for inactive branches) offers four actions:

- **Edit prompt** rewinds context before that turn and loads its text into the composer to create a new branch.
- **Continue from here** restores context after that turn (including onto an inactive branch) without rolling back workspace files.
- **Jump** scrolls the transcript directly to that turn on the active path.
- **Fork session** launches a separate parallel session starting from that turn.

You can also click **Start fresh** on **Conversation start** to begin an empty context inside the same session without deleting earlier branches. While a turn is running, branch switching pauses until the turn finishes, while jumping and forking remain available. See [conversation tree navigation](../conversation-tree.md) for branching semantics.

## Relationship to the terminal transcript

Pcode.app shares the same session history and preferences as the terminal `pcode` CLI: `/show-thinking`, `/group-tools`, `/tree`, and `/copy` work in both. Terminal-only scrollback toggles (`/show-edits`, `/show-commands`, `/show-activity`, `/redraw`, and their `Ctrl` keys) are unnecessary in the app because historical diffs and commands stay folded inline, live edits open automatically when **Edits and writes** auto-expand is on, and full details appear in [Files](files.md) and [Activity](activity.md). See [the terminal transcript](../transcript.md) for the CLI view.
