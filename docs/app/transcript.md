# The transcript

The transcript is the main conversation area in the center of the Pcode.app window. It renders your prompts, the agent's Markdown replies, inline reasoning, tool runs, and edit diffs natively with Swift and AppKit instead of inside a web view or terminal cell grid.

![Native transcript showing prompt band, inline thinking block, collapsed tool summaries, Markdown answer, and Python code block](../assets/screenshots/app/transcript-light.png#only-light)
![Native transcript showing prompt band, inline thinking block, collapsed tool summaries, Markdown answer, and Python code block](../assets/screenshots/app/transcript-dark.png#only-dark)

*A finished turn in the native transcript: full-bleed prompt band, muted thinking block, collapsed tool groups, rich Markdown, and syntax-highlighted code with Copy.*

## Native rendering and smooth scrolling

Drawing the transcript directly with native macOS text layout avoids the trade-offs of terminal scrollback and browser-based chat panes:

- Text uses native font rendering with **Sans + Mono** by default (Avenir for prose and bundled JetBrains Mono for code and tool rows), or all-**Mono** if you prefer. Tabular digits keep list numbers and numeric table columns aligned, and code ligatures stay off so operators such as `->`, `!=`, and `==` show their literal characters. Pick any installed font, weight, or light and dark theme in **Settings > General** (see [settings, profiles and usage](settings.md)).
- Markdown renders headings, lists, blockquotes, tables, and fenced code blocks cleanly. Wide code blocks and tables scroll horizontally without distorting the rest of the column. Tables automatically right-align numeric columns, and fenced code blocks highlight syntax with language labels and one-click copy.
- File paths the agent mentions in prose or inline code (such as `src/orders.py:42` or `README.md`) resolve against your workspace on hover. If the file exists and is viewable, clicking it opens straight to that line in the [Files tab](files.md).
- Completed Markdown blocks settle before they appear, so streamed replies never flash raw `**bold**` markers or re-wrap mid-word.
- Answer text on screen never jumps upward when a row above it changes height on its own. When a tool call finishes, a live output line clears, or rows fold above an answer you are reading, the transcript holds the text in place until it scrolls out of view. Only expanding or collapsing a row yourself moves content below it.

Scrolling up pauses auto-follow so new output never pulls you away from what you are reading, and shows a floating **↓ Jump to bottom** pill above the composer. Returning to a session with unread replies marks the boundary with a **New** hairline divider above the first unseen row.

### Streaming reveal effects

Control how newly streamed text appears in **Settings > General > Streaming**:

| Pace | Behavior |
| --- | --- |
| **Rows** (default) | Rolls each settled block smoothly into view from top to bottom |
| **Typed** | Sweeps prose in left-to-right across each line while code blocks, tables, tools, and diffs roll in |
| **Off** | Shows each block immediately without animation |

Changing the pace applies to sessions opened afterwards. When pace is not **Off**, streaming prose uses a soft alpha feather at the leading edge by default. You can layer optional edge effects on top, individually or together:

- **Blur and rise**: incoming glyphs sharpen from a slight blur and lift into place.
- **Accent tint**: incoming glyphs briefly glow in your accent color before settling to the text color.
- **Also on diffs, code and tool output**: applies the selected edge effects to block rows as well as prose (in **Rows** pace, effects only appear when this option is on).

When either effect is enabled, sliders appear for **Edge width** (16–160 pt, default 48 pt), **Blur** (0–8 pt, default 3.5 pt), **Rise** (-6.0 to +6.0 pt, default +3.0 pt), and **Tint** (0–100%, default 85%), along with **Reset Sliders**. Click **Preview…** (or open **Window > Text Reveal Playground**) to compare reveal styles side by side on live sample output, including an experimental **Word fade** option in the playground.

## Reading a turn

Every part of a turn is formatted so you can skim the agent's work first and drill into details only when you need them.

### Your prompts

Prompts keep your literal text while styling balanced inline `` `code` `` spans and turning existing file paths into clickable links. Choose how prompts are framed in **Settings > General > Prompt Style**, from the transcript right-click menu (**Prompt Style**), or with `/prompt-style [band|left-wash|right-pill|bar]`:

| Style | Appearance |
| --- | --- |
| **Full-Bleed Band** (default) | Edge-to-edge shaded band with subtle top and bottom hairlines |
| **Left Soft Wash** | Left-aligned shaded surface hugging the prompt text |
| **Right Soft Pill** | Right-aligned rounded pill hugging the prompt text |
| **Accent Bar** | Slim vertical accent bar along the left edge |

Hovering a prompt reveals an inline action bar with **Edit prompt** (rewinds before that turn and loads its text into [the composer](composer.md) to create a new branch), **Copy prompt**, and **More actions** (`⋯`). When you have branched from a prompt, an inline switcher (`‹ 2/3 ›`) appears on the row so you can flip between sibling branches directly in the transcript.

### Agent prose, answers, and mid-turn notes

Final answers render at full weight and size, with action buttons at the trailing edge of the answer: **Copy answer as Markdown**, **Branch from here** (on turns before the active tip), and **More actions** (`⋯`, which adds **Fork into New Session…** and **Show in Tree**).

When the agent writes short progress text before calling tools in the same turn, Pcode.app automatically dims that mid-turn note and clamps it to two lines with a soft fade at the end. Click the row's chevron to expand the full note in place, and click **Show less** to fold it back. The turn's final answer, and any direct reply to a mid-turn steering message, always stay at full size. To show all mid-turn prose at full height instead, turn off **Dim and shorten notes between tool calls** in **Settings > General > Notes**.

### Thinking

Model reasoning renders inline in the reading column as quiet, slightly smaller muted text beside a left hairline rule that pulses while thoughts are still streaming. Individual thinking blocks do not collapse on their own; instead, you show or hide thinking for the session as a whole:

- Click the **Thinking** pill at the right edge of the status strip above the composer.
- Or run `/show-thinking` (or `/show-thinking on` / `/show-thinking off`).

Toggling thinking saves your default and updates the existing transcript right away. Hidden reasoning is still recorded with the session, so turning it back on reveals earlier thoughts without rerunning anything.

### Tool calls and settled grouping

Running tool calls appear as active rows with a spinner and live elapsed clock. Once two or more consecutive tool or edit calls finish, Pcode.app folds them into a single expandable summary row showing the total count, top categories, any failures, and combined duration (for example, `10 shells` or `18 tools · 11 shells · 4 edits · +1 more`). A single settled call stays on its own row.

Sub-agent calls keep their own row rather than folding into a tool group. While a sub-agent runs, its row shows a live single-line ticker of its current step; once finished, it shows its nested tool count. Expanding a sub-agent displays its Markdown report and nested calls underneath an accent rail.

![Expanded tool group revealing individual plan, file edit, and shell command rows](../assets/screenshots/app/transcript-tools-expanded-light.png#only-light)
![Expanded tool group revealing individual plan, file edit, and shell command rows](../assets/screenshots/app/transcript-tools-expanded-dark.png#only-dark)

*Clicking a folded tool group expands its individual calls — file edits with +/− counts and shell commands — without shifting text above.*

To list every tool call on its own row instead of folding runs together, use any of these:

- **Settings > General > Tool Groups**: toggle **Fold consecutive tool calls into one row** (on by default). You can also turn on **Cross-fade the summary as a call folds in** for a softer transition as finished calls fold into a group.
- Right-click in the transcript and toggle **Group Tool Calls**.
- Run `/group-tools` (or `/group-tools on` / `/group-tools off`).

### Inline diffs in edit rows

Completed file edits and writes appear as one-line rows showing the tool name, file path, added/removed line counts (`+14 −3`), and duration. When live edit previews are enabled, an edit being generated shows `(preview)` with a spinner until applied.

Click an edit row to expand a color-coded unified diff inline (up to 200 lines in the transcript, with horizontal scrolling for long lines). Expanded diff cards include a **Copy** button for the patch and a **Collapse** bar at the bottom.

### Shell command rows and output previews

Collapsed shell rows display `$` followed by the command summary, any job ID, the number of output lines available on expand, a non-zero exit code badge when applicable, and the elapsed time. While a foreground or streaming command is running, its newest non-blank line of output appears directly underneath on a single preview line (`⎿ …`) so you can follow progress without opening the inspector.

Click the row to expand the full command and its captured output inline, with a **Copy** button in the header and a **Collapse** bar at the bottom.

## Inspecting rows without losing your place

You can inspect tool output, diffs, and folded notes without leaving your spot in the conversation.

### Expanding and collapsing inline

Click the header (or chevron) of any collapsed tool group, tool call, diff row, or dimmed mid-turn note to expand it in place. Long tool outputs and diffs place a **Collapse (N lines)** bar at the bottom of the card so you can close them without scrolling back to the top. Dragging across a header still selects text rather than toggling the row.

### Hover peek on collapsed rows

Rest the pointer for a moment over any settled collapsed row to float a preview card above or below it without expanding the row or shifting the transcript:

- Tool groups list the full category breakdown and up to 12 individual calls with status glyphs and durations (`+N more` for the rest).
- Tool calls show the full command or summary and the first 10 lines of output (or rendered Markdown for a sub-agent's report).
- Edit rows show the summary and the beginning of the patch.
- Collapsed mid-turn notes show an extended Markdown excerpt.

Hover peek cards never steal focus or block clicks. Moving the pointer off the row, scrolling, clicking, or pressing any key dismisses the card immediately. Actively running rows do not peek because they already display live progress inline.

### Jumping to Files or Activity in the inspector

Hovering a row reveals quick-jump icons on the right side of its header that open the right-hand inspector to the exact item:

| Row type | Hover button | Where it opens |
| --- | --- | --- |
| Edit / diff row | **Open diff in Inspector** | [Files tab](files.md) diff view for that change |
| Edit / diff row | **Open file in Inspector** | [Files tab](files.md) source viewer for that file |
| File-read tool row | **Open file in Inspector** | [Files tab](files.md) at the lines read |
| Shell command row | **Open command in Inspector** | [Activity tab](activity.md) commands list |
| Tool group row | **Show in Activity** (also in right-click menu) | [Activity tab](activity.md) on the group's latest failure, or latest command |
| Sub-agent row or nested group | **Open agent in Inspector** / **Open agent in Activity** | [Activity tab](activity.md) sub-agent stream |

## Finding, selecting, and copying

Standard Mac search, selection, and clipboard shortcuts work across the transcript.

| Action | Shortcut / control |
| --- | --- |
| Find in transcript | `⌘F` (**Edit > Find > Find...**) |
| Next / previous match | `⌘G` / `⇧⌘G` while the Find bar is open |
| Copy selection | `⌘C` (or right-click **Copy**) |
| Select all transcript text | `⌘A` (when focus is in the transcript) |
| Clear selection and return to composer | `Esc` (or click without dragging) |
| Increase / decrease / reset text size | `⌘+` (or `⌘=`) / `⌘-` / `⌘0` (**View > Increase/Decrease/Reset Font Size**) |

### In-transcript find

Press `⌘F` to open the Find bar above the transcript. Matches highlight incrementally as you type across prompts, answers, code blocks, tables, and expanded rows. `⌘G` and `⇧⌘G` move between matches, and `Esc` closes the bar. `⌘F` works even when focus is in the composer.

### Selection behavior

Drag across any mix of prose, prompts, code blocks, tables, and expanded rows. Selection is tracked against the transcript content rather than individual scrolled views, so scrolling offscreen or receiving streamed output at the bottom does not drop your selection.

Focus never gets trapped in the transcript:

- Press `⌘C` to copy your transcript selection even after focus returns to the composer, as long as the composer has no selection of its own.
- Start typing any regular character while the transcript is focused and Pcode.app hands focus straight back to the composer and inserts what you typed.
- Selecting across a collapsed mid-turn note from end to end copies the entire note, not only the two visible lines.

### Copying Markdown, quotes, and code

Beyond plain-text selection, Pcode.app provides dedicated copy controls wherever formatting matters:

- Click the copy icon under an answer, or right-click anywhere on it and choose **Copy Answer as Markdown**, to copy the raw Markdown source.
- Click **Copy** on a blockquote (or right-click and choose **Copy Quote**) to copy unwrapped quote text.
- Click **Copy** in a fenced code block header, or hover an expanded diff or tool card and click **Copy**, to grab code, patches, or command output.
- Run `/copy` (or `@copy`) in the composer to open a searchable picker listing responses newest first with their quotes and fenced code blocks underneath.

### Text size

Press `⌘+` (or `⌘=`), `⌘-`, and `⌘0` to adjust text size between `11 pt` and `22 pt` (default `15 pt`), or drag the **Size** slider in **Settings > General**. Text size scales the transcript, diff viewer, source editor, and built-in shell together.

## Conversation tree (`⌥⌘3`)

Press `⌥⌘3`, run `/tree`, or pick **Show in Tree** from any turn's `⋯` or right-click menu to open the **Conversation Tree** popup. It displays every turn and branch in the current session as a visual rail graph, with **Conversation start** at the top, numbered turns (`#1`, `#2`, …), `/btw` side questions, and **Compacted** checkpoints.

Badges mark the active tip (**HEAD**), whichever turn is currently visible in the transcript (**IN VIEW**), where inactive branches split off (`from #2`, `from /btw`, `from compact`), tool and edit counts, and `Live`, `Failed`, or `Cancelled` status. Use the toolbar to search with **Filter turns…**, toggle **All** vs. **Active** branches, or show and hide **/btw** and **Compactions** rows. Long inactive branches can be collapsed and re-expanded in place.

Click any turn to select it and reveal its inline actions (and, for an inactive branch, an **Inactive branch preview** panel at the bottom showing its full prompt and response):

1. **Edit prompt**: rewinds context to before that turn and places its prompt in the composer so sending creates a new branch.
2. **Continue** / **Continue from here**: restores context after that turn (switching to that branch if inactive) so your next message continues from there.
3. **Jump**: closes the popup and scrolls the transcript directly to that turn on the active path.
4. **Fork session**: opens the Fork sheet to launch a separate parallel session starting from that turn (also available as **Fork into new session from here…** in the row's right-click menu, and as a hover icon on every row).

Hover **Conversation start** and click **Start fresh** to switch to an empty context within the same session without deleting existing branches.

Inside the popup, `↑` and `↓` move between rows (even while the cursor is in **Filter turns…**), `Return` runs the selected row's primary action (**Edit prompt** on an active prompt turn, **Continue from here** on an inactive branch, or **Jump** at **HEAD**), and `Esc` closes the sheet. While a turn is running, the header notes **Working · scroll-only**: branch switching is disabled until the turn finishes or is cancelled, while jumping to active turns and forking into a new session remain available.

For how branches are persisted, what changes when you switch paths, and why workspace files are never rolled back on a branch switch, see [conversation tree navigation](../conversation-tree.md).

## Relationship to the terminal transcript

Pcode.app shares the same session history and preferences as the terminal `pcode` CLI, so a session opened in either one shows the same conversation. Because the app draws the transcript natively and moves full diffs and command streams into the right-hand inspector, a few terminal scrollback controls differ:

- `/show-thinking`, `/group-tools`, `/tree`, and `/copy` work natively in both Pcode.app and the terminal.
- Terminal-only scrollback toggles (`/show-edits`, `/show-commands`, `/show-activity`, and `/redraw`) are not needed in Pcode.app: edits and commands stay folded inline in the transcript and appear in full in the [Files](files.md) and [Activity](activity.md) tabs.
- Terminal-only `Ctrl` toggles (`Ctrl+G`, `Ctrl+T`, `Ctrl+O`, `Ctrl+]`) are not bound in the app; see [keyboard shortcuts](shortcuts.md) for the app's shortcuts.

For the terminal UI's scrollback toggles, delta diff rendering, and `/tools` or `/diffs` browsers, see [the terminal transcript](../transcript.md) and [scrollback and transparency](../guide/scrollback.md).
