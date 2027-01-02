# The transcript

The transcript renders your conversation natively with Swift and AppKit: no Electron, no web view, and no terminal cell grid or flicker. Markdown, inline reasoning, tool runs, and unified diffs scroll smoothly and stay visually anchored while the agent works.

![Native transcript showing prompt band, inline thinking block, collapsed tool summaries, Markdown answer, and Python code block](../assets/screenshots/app/transcript-light.png#only-light)
![Native transcript showing prompt band, inline thinking block, collapsed tool summaries, Markdown answer, and Python code block](../assets/screenshots/app/transcript-dark.png#only-dark)

*A finished turn in the native transcript: full-bleed prompt band, inline thinking block, collapsed tool groups, rich Markdown, and syntax-highlighted code with Copy.*

## The answer and what changed

A session has one view. While a turn runs you watch the transcript, and the line at its end names the plan step in progress. When the turn finishes, its commands are folded away and the answer stands below the agent's short, dimmed notes. Opening an idle session lands at the answer.

**Changes** stay beside the project and branch in the title bar the whole time: how many files, lines added and removed, and where they stand. The number of files glows for a moment when it goes up, and so does the number of attachments next to it. The counts grow as the agent edits, so you can watch the work build up without leaving the conversation. When the turn ends, the status says whether the changes are uncommitted, merged or in a pull request. With sessions side by side, each has its own next to its name, and [Peek](sessions.md) shows it in the card's header.

Click the **branch** to work with it:

- **Update from main** (or whichever branch yours is based on) fetches it and merges it in. If that conflicts, the merge is undone and you can have the agent do it.
- **Create Pull Request with Agent** has the session push the branch and write the pull request. Once there is one, its number is next to the branch and opens it on GitHub.
- **Switch branch** lists the others when the session runs in the project's own checkout instead of a [worktree](../workspace.md#one-git-worktree-per-session). All sessions there switch together, and uncommitted edits come along.

These wait while a session is working in the same checkout.

Click the **changes** for the details:

- **Changes** shows the session's pull request (`branch → base`, checks, review status, last-checked time, and a **Refresh** button to re-check GitHub without another turn) and a list of changed files that opens in [Files](files.md). Rest the pointer on a file to read its diff beside the list, then move down the list to go through the rest. **Slides** shows the diffs one file at a time over the whole window: swipe sideways with two fingers or press `←` and `→` for the next file, and `Esc` to go back. In either view, click a line, or `⇧`-click for a range, and press `⌘L` to [reference it in your message](files.md#line-references-into-the-composer-l). A file's own buttons start the slides there, or open its diff or the file itself in the side panel. This is what Git and GitHub report, checked while the session is on screen, so a pull request someone merges elsewhere turns **Merged** here without a pull or another turn. Changes are compared with the pull request’s target, or else the branch the worktree was made from. Pull requests need a [trusted folder](../configuration.md).
- **Work** lists the session's [tracked work](../work-types.md): each item's phase, summary, next step, any question for you, and its attachments. This is the agent's own report.

A work item appears under the answer by itself only when it asks you something or one of its checks failed.

**CI** has a line of its own there when the session has pushed work, so you don't have to ask whether it passed. It says whether checks are running, passed or failed, names the ones that failed, and **Open** goes to them on GitHub. While they run, or after a failure, the status in the title bar says so too instead of **Merged**. It keeps itself up to date and goes away with your next message; an old pass isn't shown at all. It needs a trusted folder and `gh` signed in. In a checkout that several sessions share, it only speaks for commits it saw this session make; one made by a script, say, has no line. In its own [worktree](../workspace.md#one-git-worktree-per-session) every commit counts.

Commands don't appear there on their own. One shows only when the agent attached it to a tracked work item as a completion check, and then Pcode adds what it saw that command do: **Passed**, **Failed** with its exit code, **Running**, **Ran, result not captured** when its output was piped or its status discarded (`make lint | tail`), or **Not observed** if that exact command never ran in this session.

Anything waiting on you keeps its usual place: the banner above the transcript, the approval card above the composer, and the Sub-agents list in Activity when one has a question.

If you have scrolled up when a turn finishes, the view stays where you are; **Latest ↓**, next to the model name by the editor, takes you to the end of the answer. With the model controls in the title bar, it is an arrow in the transcript's corner. A long answer opens at its first line, right under its **Worked for** row, and one still being written stops scrolling there once it reaches the top, so you can read it from the start. Side threads and sub-agent transcripts do the same.

## Native rendering, smooth reveal, and layout stability

Visible answer text on screen never jumps upward because a row above it changed height on its own. When a tool call finishes or consecutive rows fold above the prose you are reading, the transcript holds the text in place until it scrolls out of view. Only expanding or collapsing a row yourself moves content below it.

Prose and code render directly through native macOS text layout: **Sans + Mono** by default (Avenir for prose and bundled JetBrains Mono for code and tool rows, or all-**Mono**), with tabular digits, right-aligned numeric table columns, syntax-highlighted code blocks with copy buttons, and horizontal scrolling for wide tables and code blocks. File paths the agent mentions (such as `src/orders.py:42`) resolve against your workspace on hover and open directly to that line in the [Files tab](files.md).

GitHub-style callouts (`> [!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]` and `[!CAUTION]`) show their name in place of the marker, with a bar in a matching color, so a warning stands out from an ordinary quote. **Copy** beside one takes only its text.

Completed Markdown blocks settle before they appear, so streamed replies never flash raw `**bold**` markers or re-wrap mid-word. You can pick **Rows** (default), **Typed**, or **Off** in **Settings > Transcript > Streaming**, optionally layering **Blur and rise** or **Accent tint** edge effects and previewing them live in **Window > Text Reveal Playground**. Scrolling up pauses auto-follow so new output never yanks you back down.

When you open an unread session after the turn finishes, the transcript shows the start of the latest answer. Click the up chevron to return to your previous position, or to where the unread part starts if that position is no longer known.

## Reading a turn

Prompts keep your literal text, style inline `` `code` `` spans, and link workspace file paths. Change how prompts are framed (**Right Soft Pill** by default, **Left Soft Wash**, **Full-Bleed Band**, or **Accent Bar**) via `/prompt-style` or the context menu. Hover any prompt to edit it and start a new branch; when sibling branches exist, an inline `‹ 2/3 ›` switcher lets you flip between them right in place.

Messages from `/btw`, other sessions and Conductor appear in **left-aligned bubbles**. Click the source label to reopen the side thread or go to the sending session. The chevron folds the message without following the link. Older messages may not identify their sender: you may see a choice of side threads or a link to Conductor instead.

Sub-agent messages and questions each take one line. Click anywhere on the line to [open the thread](agents.md#sub-agent-overview) at that exchange, or right-click and choose **Copy Message** for the full text. Clicking the delegation opens the worker’s card instead.

Finished jobs and scheduled follow-ups start compact. A job that exits non-zero looks like any other, with its exit code in the row, because an exit code alone doesn't mean something went wrong. Adjacent routine job results share a summary you can expand to see each one.

What the agent writes is never folded away. Short messages it wrote on the way to something else ("Now the tests") are dimmed, so the answer stands out. Anything longer than a few sentences keeps its full color, and so do messages with code or a table, replies to messages you sent mid-turn, and whatever leads up to a question. Notes aren't dimmed when **Increase contrast** is on in macOS. Turn on **Shorten progress notes** in **Settings > Transcript** to cut notes to two lines and fold them in with the commands instead.

While a turn runs, only the current step shows in full. When the agent writes its next message, the commands and thoughts before it fold into one line, such as `12 tools · 2 edits`, so a long turn stays easy to scan. Click a line to open that step. Steps stay open while something in them is still running and while you're reading further up, and errors always stay in view. To keep every step open, turn off **Fold earlier steps while working** in **Settings > Transcript**.

Once a turn finishes, all its work is folded that way, and the last line says how long the turn took: `5 tools · 26m 16s in total`, or `Worked for 3m 12s · 42 tools · 5 edits` when it is the only one. Click a line to see that part of the turn as it ran, and again to put it away. Work that is still on your screen when the turn ends stays open until you have scrolled past it, so nothing you are reading moves. While you follow a turn, the view scrolls past notes as the agent carries on, and stops at the top of a long answer. Warnings and errors stay in view, and searching **Everything** with Find (⌘F) unfolds it all so it can be searched. To keep finished turns open, turn off **Fold finished work** in **Settings > Transcript**.

When the agent ends on a short last word ("already covered above") after a fuller write-up, the **Answer** heading sits on the write-up, and `/copy` offers both.

The model's reasoning runs on from a label such as `Thought 6s`, in smaller, lighter text than the answer, so you can tell them apart at a glance. It stays open while the commands it led to run, so you can see why they are running. When the next thought starts, the finished step folds into one row above it, such as `3 earlier steps`; click that row to see each thought with its commands, in order. Click the label of a long thought to fold it while commands run. With tool grouping and finished-work folding on, the last step joins the summary before the answer starts. When the turn finishes, `Worked for …` opens directly to the steps. A thought you have selected text in, or scrolled back to read, stays open.

Choose how thinking shows with **Change** in the [**ⓘ** card](sessions.md) or `/show-thinking`:

| Choice | Command | What you see |
|---|---|---|
| **Show** | `/show-thinking on` | Every thought in full, with finished turns left open so you can see them |
| **Auto-collapse** | `/show-thinking auto` | The current thought in full, earlier steps in one row |
| **Hide** (default) | `/show-thinking off` | No thoughts |

`⌃⌘T` and the eye in the title bar switch between Show and whichever of the other two you had before (in Peek, there is a button above the composer). Thoughts recorded while hidden appear immediately. Models on a direct API key (`anthropic:`, `openai:`, some Google) are only asked for readable thoughts while thinking isn't hidden, so there you see them from the next turn on. **Collapse finished thoughts** in **Settings > Transcript** switches between Show and Auto-collapse for every session.

Click the people icon on a session, or in the title bar when the sidebar is hidden, to open [Activity → Sub-agents](activity.md). Expand an agent to inspect its work or choose **Full transcript** to read its stream and reply. Click **Main** to return to your previous reading position. Use `⌥⌘[` and `⌥⌘]`, or tap `⌃` and press `,` or `.`, to cycle through Main and the workers. In the transcript, the line where the work was handed out ticks agents off as they finish; click it to see each one.

## Expandable tool calls, diffs, and hover peek

While a turn runs, one line in the transcript says what the agent is doing and what it has done since its last message, such as `Running command · 30 tools · 7 edits`. Calls in progress show under it with a dot and a right-aligned clock, then fold into its counts. Click the line to see everything it covers. Pick how it animates in **Settings > Transcript > Activity spinner**. Waiting for a running background job updates its original row rather than adding another clock. With tool grouping enabled, a failed delegation followed immediately by a successful retry of the same task is tucked under the replacement agent. Expand it to see the earlier attempt.

A running shell command stays on one line, with what it is doing and how long it has taken, no matter how much it prints. Click it to watch its output live; it stays open until you close it. A background command's row shows new output only while the agent waits on it or you are watching the job. File edits show as one line with the filename and line counts; click one to see its diff. Failed tool calls and commands that exit non-zero stay as compact as any other call: the row carries a failure mark or its exit code, and you click it to read the output. Once two or more consecutive tool or edit calls finish, they fold into a single expandable summary row showing the count, file edits, and the other top categories (such as `18 tools · 4 edits · 11 shells · 3 reads`), plus how many calls failed. A command that ran but exited non-zero (such as a search with no matches) isn't counted as failed; expand the group to see its exit code. Sub-agents keep their own row with a live step ticker, expanding to reveal their report and nested calls. Toggle grouping with `/group-tools` or in **Settings > Transcript**.

In **Settings > Transcript > Auto-expand tool groups**, choose which calls get their own rows instead of folding away. The rest of the group stays folded above them, so a run of eleven shell commands and two edits shows as one folded row for the shells followed by the two edits. All of them are off by default. Turn on **Edits and writes** to keep each edit's filename and line counts in view; short live edits (up to 60 lines) then also open with their diff as they arrive, and stay open until you close them. Expand the folded row to see every call in order; collapse it again to fold the auto-expanded calls back in too.

Background commands and sub-agents are the rows worth following, so each shows how it ended: a checkmark, or a red mark with its exit code beside the clock. A row's job id and output line count appear when you hover it.

A long stretch of work would otherwise alternate between those rows and the summaries of the tools between them. Once a stretch has three such summaries it is organized instead: finished commands under a **Commands** heading, finished sub-agents under **Sub-agents**, file changes under **Edits**, one summary row for the remaining tools and notes, then whatever is still running, in the order it started. A command or sub-agent joins its section when it finishes. Expanding the summary row shows the stretch in order again, with a dim line marking where each command and sub-agent ran.

![Expanded tool group revealing individual plan, file edit, and shell command rows](../assets/screenshots/app/transcript-tools-expanded-light.png#only-light)
![Expanded tool group revealing individual plan, file edit, and shell command rows](../assets/screenshots/app/transcript-tools-expanded-dark.png#only-dark)

*Clicking a folded tool group expands its individual calls (file edits with +/− counts and shell commands) without shifting text above.*

- Click any folded tool group, shell command, or edit row to expand it in place. Opened shell commands show the syntax-highlighted command and a rolling 14-line tail of output beside a quiet rail, with a **Show all** toggle for longer output and live output streaming for running background jobs; click the header to close. Other long cards include a **Collapse** bar at the bottom so you do not have to scroll back up.
- Hover a collapsed edit to read its diff: line numbers, syntax colors and changed words marked, in a card that widens to fit the code and scrolls when it is long. Click a line in it, or `⇧`-click for a range, and the card stays open while you move the pointer away or the agent keeps writing. Press `⌘L` to [reference the lines](files.md#line-references-into-the-composer-l), or `Esc` to let go of them. Lines that later edits moved are referenced where they are now, and ones no longer in the file are quoted instead. Other collapsed rows (commands, tools, groups, and notes) open on click rather than floating a popup over the transcript.
- Hover buttons on tool, edit, and file-read rows jump straight to the diff, file line, or command in [Files](files.md) or [Activity](activity.md).
- Click a sub-agent's row to open its card in a split below the conversation. Click another to put it beside the first, and click an open one again to close it. The rows stay highlighted while their cards are open. See the [Sub-agent Overview](agents.md#sub-agent-overview).

## Pictures, video, sound and documents

Ask the agent to show you a mockup, a chart, a recording or a clip it cut, and it appears in the answer where it was written.

| What | Formats | In the answer |
| --- | --- | --- |
| Images | PNG, JPEG, GIF, WebP, HEIC, AVIF, TIFF, BMP | The picture; animated ones move |
| Drawings | SVG | The drawing, on a plain background if its lines would be hard to see |
| Video | MP4, M4V, MOV | A still with its controls underneath; click it to play it large |
| Sound | MP3, M4A, AAC, WAV, AIFF, FLAC, CAF | A card; click to play it there |
| Documents | PDF | The first page, with the page count |
| Web pages | HTML | A picture of the page; click it to use the page itself |
| Anything else | WebM, spreadsheets and so on | A card that opens in Quick Look |

Files have to be on this Mac. Pictures on the web stay links.

Point at one for its buttons. Charts, drawings and [comparisons](#before-and-after) have the same ones in the same corner:

- **Expand in answer** grows it to the width of the text, and again to shrink it.
- **Open large view** shows it over the dimmed conversation. Clicking a picture, a video or a document does the same. `←` and `→` go to the answer's other files (in a clip they step through its frames). `Esc`, or a click outside it, closes the view.
- **Drag any edge or corner** in the large view to make what it shows bigger or smaller, or press `+` and `-`. `0` goes back to the size it opened at. The conversation behind it doesn't move. A web page grows as a whole until it is as wide as the window, so its lines break where they did; pinch to zoom in further. Comparisons keep the size they open at. In a web page, hold `⌘` with those keys. Double-click a picture to zoom in on that spot.
- A video's controls sit under the picture, never on it: play, the position, and where there is room, speed and sound. To play a video without leaving the text, press play there instead of clicking the picture. While it plays, click the picture or press `Space` to pause, and use `←` and `→` for single frames.
- **More** has Copy, Share and Show in Finder. You can also drag it from the answer into another app.

Pictures the agent looked at while it worked, such as a file it read or a screenshot of its browser, show as small thumbnails on their tool rows. Click one to see what the agent saw. (Not with Antigravity or Grok models, whose own apps run the tools.)

### Point at part of a picture

In the large view, drag a box around the part you mean, or click the dashed rectangle first if you are zoomed in, and choose **Add Area to Message**. That part goes along with your next message, with where it is in the whole picture, so "why is this cut off?" is enough. It works on a paused video too.

Text in a picture can be selected and copied. With some selected, in a picture or a PDF, **Add to Message** quotes the text instead of the file.

### Before and after

When a change is something you can see, ask for a comparison. A block can hold two or more pictures (or options/states), and a header over each says what to notice in it, such as **Discount takes $25 off** over the old one:

- **Side by Side** shows every picture whole, so a changed price or layout stands out at a glance.
- **Slider** (two pictures) puts both in one frame with a draggable divider, suited to wide screenshots and small shifts.
- **Slideshow** (three or more pictures) shows one picture at full width with a thumbnail filmstrip underneath, keeping smaller screens readable.
- **Stacked** places pictures one above another, suited to wide strips like toolbars or banners.

The agent picks the view that suits the change, or else Pcode picks from the count and shape of the pictures. Side by side is skipped when it would make them too small to read. To switch, use the control above the pictures or right-click them. Your choice applies only to that comparison.

Click a comparison for the large view, where pictures zoom and scroll together. Use `←` and `→` (or number keys `1`–`9` for multi-image slideshows) to flip or step between them in one frame, which makes small shifts easy to spot.

When a session includes images, comparisons, drawings, or other attachments, a picture button with their count, next to the session's changes in the title bar, opens all of them in the same slideshow viewer with a filmstrip along the top, auto-play, and a button to jump back to the message where each appeared. Swipe sideways with two fingers to step through them; zoomed in, the same swipe moves around the picture.

When what changed is how something moves, ask for videos instead. Two clips play side by side as one, over and over, with a single set of controls:

- Drag the position and both follow, so you always compare the same moment. If one clip is shorter, it waits on its last frame.
- Click the gauge to slow both down to a quarter or a tenth of the speed.
- Click the picture to open and play them large, or press play under it to play them in the answer. Click again to pause, then use `←` and `→` to step through the frames.

They play without sound. **Open large view** is with the buttons over the picture. Right-click and choose **Add** to send both clips, with the moment you paused at, along with your next message.

### Charts

Numbers with a shape, such as timings before and after a change, can come as a bar or line chart in your theme's colors. Events that explain the numbers, such as a deploy, can be marked on it with a dashed line and a name, also between two of its times or dates. Point at it for exact values, or double-click for a larger one. Right-click to copy the chart, copy its data as CSV, or add it to your message.

Click a column heading in a table to sort by it: smallest first, then largest first, then back to how the agent wrote it. Numbers sort as numbers, with their currency, percent signs and units (`800 KB` comes before `1.5 MB`), and empty cells stay at the end. Sorting only changes what you see: copying the answer or the table copies the written order, while copying selected text copies the rows as they are on screen.

A table of numbers has a small chart button beside its header. Click it, or right-click the table and choose **View as Chart**, to see the same numbers drawn.

Diagrams are drawn in the answer too, in your theme's colors: flows, states, decision trees, message sequences, database schemas, system pictures and mockups. Double-click one for a larger view. In the terminal, a flow or a tree appears as its words and what leads where.

Charts, diagrams and comparisons are text underneath, so copying the answer copies their source, and the terminal shows a chart as a table and a comparison as what each picture shows, with a link to its file.

The iPhone app draws charts, diagrams and callouts too. Tap a bar or a point for its values, and use the **…** button for a larger view or to copy the data. Tables of numbers have a **View as Chart** button. Columns in different units, such as `p95 (ms)` and `Errors (%)`, are never drawn on one scale: the chart takes the unit most of them share.

Tap a project file named in an answer, such as `gateway.py:342`, to read it on your iPhone at that line, with syntax colors and search. Code in answers and diffs is colored too. File steps in a turn's work open too. Select some code, or keep the highlighted lines, and tap **Add to Message** to ask about it. Files are read only, and ones that usually hold secrets, such as `.env`, don't open.

Pictures, videos, sounds, PDFs, comparisons and web pages in an answer show on the iPhone as well, fetched from your Mac as you read:

- Pictures load as you scroll to them. Large ones, and everything else, wait for a tap and say how big they are first.
- Tap a picture, video, sound or PDF to open it, zoom in or share it, or a drawing to zoom in. Then swipe or use the arrows to go through everything else the session showed, in order. The eye button opens a picture in Quick Look, where you can select its text.
- Tap a web page to use it. It has the same limits as on your Mac. Swiping moves the page's own controls, so go on with the arrows.

Only files an answer in that session shows can be fetched, up to 100 MB each, and your Mac has to be awake and connected. What you have already opened stays on the phone for a while. An older pcode on your Mac shows them as text instead, so update it if you see only captions.

### Web pages

Ask for something you can use, such as a report you can filter or a clickable prototype, and the agent can make a web page for it. The answer shows how the page looks; click it and the working page opens in the large view. Something shaped like a phone screen or a dialog can say its size, and then shows at that size in both places.

- A page can load libraries, styles and fonts from jsDelivr, unpkg, cdnjs, Tailwind and Google Fonts. It can't reach any other site, servers on your Mac or your other files, and it keeps nothing once closed. Those hosts do see which files it asks for, so treat a page from someone you don't trust like any other download. A link in it asks before opening in your browser.
- **Open in Browser**, at the top of the large view, opens it without those limits. Use it for a page that has to download a file or load data.
- **View Source** shows its HTML in the side panel. The globe button there switches between the source and the page.
- **Keep open in the side panel** puts the working page beside the conversation. It reloads when the agent changes the file and stays where you had scrolled to, so you can go back and forth without reopening it.

You can answer from a page, in the large view and in the side panel. Nothing goes to the agent until you send your message.

- **Point at a part of it.** Press the pointer button, then click what you mean, or drag a box around it. Write what should change and choose **Add to Message**, or **Add Another** (`⇧Return`) to mark several parts first. The agent gets each note with a picture of that part and where it is in the page. `Esc` lets go of what you marked, then leaves pointing.
- **Send its settings.** Ask for sliders or switches to try out spacing, colors or motion yourself. On such a page, **Add to Message** becomes **Add these settings to message**, and sends the values you settled on.

To choose between designs, ask for two or three options. They show next to each other; click one to open it, and step through the rest with `←` and `→`, or `1` to `9`.

A link to an HTML file opens the page too. If git tracks the file it is part of your project, so its link opens the source instead, as does a link to a line of any file.

### Working on a video with the agent

Drop a clip on the composer to give the agent its path, and ask for an edit. When it shows you the result, play it in the answer, stop where something should change and choose **Add 0:12 to Message** (with your clip's time) from the **More** menu. The clip and the exact moment go along with your next message, so "cut this" is enough.

In the large view, the scissors trim a clip. Pcode asks where to save the shorter copy, leaves the original alone, and puts the new file above the composer for your next message.

## Finding, selecting, and copying

Press `⌘F` (even while focus is in the composer) to search. **Conversation** looks through what you and the agent wrote and leaves finished work folded; **Everything** unfolds it to search commands, output and reasoning too. See [keyboard shortcuts](shortcuts.md) for all transcript shortcuts.

Selection tracks the transcript content rather than individual views, so dragging across mixed prose, code, and expanded rows survives scrolling offscreen and live streaming at the bottom. Focus never gets trapped in the transcript: `⌘C` copies your transcript selection even after focus returns to the composer (as long as the composer has no selection of its own), and typing any character hands focus straight back to the composer. Selecting across a collapsed mid-turn note copies the entire note.

Copied text keeps the line breaks that were written and never adds one where a line merely wrapped. Double-click selects a word, triple-click a line, and dragging from either grows the selection by words or lines. Shift-click moves the end of a selection.

For formatted copies, use the answer copy button (raw Markdown), **Copy** on blockquotes, code blocks, diffs, and tool cards, or `/copy` for a searchable picker of recent responses, quotes, and code blocks.

### Reply to a passage

Select text with the mouse and click **Add to Message**, or right-click the selection. The passage appears above the editor for you to answer, correct or ask about, and your next message takes it along with a note of where it came from ("your reply to …"). In the conversation it shows as a quote with what you wrote. Quote as many passages as you like, and click **×** to drop one. Quotes are part of your message, so the agent still knows which passage you meant after the conversation is compacted. Up to 4,000 characters of quotes go with a message; longer ones are shortened in the middle.

When the agent asks you something in its answer, click the question to quote it. Questions look like the rest of the text until you point at one, which highlights it. With several in one answer, click each one you want to reply to. Dragging and double-clicking still select text.

Click a box in a diagram to ask about it, such as a service in a flow, a participant in a sequence or an entity in a schema. Pointing at one outlines it. The quote names the box, what it says and what it is linked to, so “why does this need a queue?” is enough. Mockups and other drawings made of plain shapes have no boxes to click.

Quotes go with messages and `/btw` questions. Other commands and `!` shell lines leave them above the editor for the next message.

## Edit a prompt

Click the pencil beside any prompt you sent to change it, even while the agent is still working on it. The text goes into the editor, and nothing else changes until you send it: the running turn carries on, and `Esc` or **×** gives up the edit and brings back what you were typing.

Sending the edit stops a turn that is still running, drops messages waiting behind it, and continues from just before that prompt. The earlier version stays as a [branch](#conversation-tree-t) you can switch back to. Changes the agent already made to your files are not undone.

A message that is still waiting has the same pencil. Editing takes it out of the queue, and giving up the edit puts it back at the end. A steering message that has already joined a running turn can't be edited; edit the prompt that started the turn instead. Sessions that were already running when you updated pcode can only be edited while idle until you `/restart` them.

### Getting around a long conversation

A long conversation has a small pill on its right edge, with a dash for each of your prompts and the one you are reading in bold. Point at it for a list of your prompts, with questions, pictures, charts and failures among them, and click one to go there.

Questions the agent asked you show whether they still need you. An open one has a colored **?**, and the pill shows a dash in the same color, so you can tell without opening the list. An answered one is dimmed with a checkmark. One you dismissed or passed over by sending a different message is dimmed with a speech bubble. Questions written in the text of an answer aren't listed.

`⌘[` goes back to where you were reading after a jump, whether you used that list, Find, **Latest ↓** or a link, and `⌘]` goes forward again.

### Links to other sessions

When an answer mentions another session, its title is a link: click it to open that session. If a window already shows it, that window comes forward. Ask something like "which session fixed the login bug?" to get one.

The address is `pcode://session/<session id>`, so you can also put one in your notes or run `open pcode://session/<session id>`. The first 8 or more characters of the ID are enough when no other session starts with them.

## Conversation tree (`⌥⌘T`)

Press `⌥⌘T`, run `/tree`, or choose **Show in Tree** on any turn to open the **Conversation Tree**. It maps every turn, branch, `/btw` side thread, and **Compacted** checkpoint in the session as a visual rail graph, marking **HEAD**, **IN VIEW**, branch origins (`from #2`), tool counts, and failed or cancelled turns. Filter turns by text or toggle inactive branches, `/btw` rows, and compactions.

Selecting any turn (with a full prompt and response preview for inactive branches) offers four actions:

- **Edit prompt** puts its text in the composer; sending it creates a new branch from before that turn (see [Edit a prompt](#edit-a-prompt)).
- **Continue from here** restores context after that turn (including onto an inactive branch) without rolling back workspace files.
- **Jump** scrolls the transcript directly to that turn on the active path.
- **Fork session** launches a separate parallel session starting from that turn.

The first and last also have buttons in the transcript: the pencil beside a prompt edits it, and the fork icon under an answer starts a separate session from there. To continue from an earlier answer without editing the next prompt, choose **Branch from Here** in the answer's **⋯** menu.

You can also click **Start fresh** on **Conversation start** to begin an empty context inside the same session without deleting earlier branches. While a turn is running, branch switching pauses until the turn finishes, while editing, jumping and forking remain available. See [conversation tree navigation](../conversation-tree.md) for branching semantics.

## Relationship to the terminal transcript

Pcode.app shares the same session history and preferences as the terminal `pcode` CLI: `/show-thinking`, `/group-tools`, `/tree`, and `/copy` work in both (`/show-thinking auto` is the app's own; the terminal shows those thoughts in full). Terminal-only scrollback toggles (`/show-edits`, `/show-commands`, `/show-activity`, `/redraw`, and their `Ctrl` keys) are unnecessary in the app because diffs and commands stay folded inline until you open them, and full details appear in [Files](files.md) and [Activity](activity.md). See [the terminal transcript](../transcript.md) for the CLI view.
