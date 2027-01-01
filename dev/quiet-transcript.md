# Quiet transcript in Pcode.app

This note documents the transcript's compaction and stability machinery: optional mid-turn note dimming, quiet settled tool pills, one-line sub-agents, and in-place background shell jobs.

Since Activity became the view for watching live work ([session-display.md](session-display.md)), clamping mid-turn notes (`demoteNotes`) is **off by default** (opt-in under **Settings > Transcript > Shorten progress notes**, stored in `PCodeTranscriptDimNotes`), thinking renders with higher contrast, running commands stay on one line until opened, and short live edits open inline when **Edits and writes** auto-expand is on (off by default). The structural projection, grouping, sectioning, and height-stability invariants below remain in place.

## Why the app does not read `ResponseEnd`

[dev/response-boundaries.md](response-boundaries.md) describes the journal-only `ResponseEnd` record (`src/pcode/response_boundary.py`). Pcode.app deliberately does not consume it:

- `ResponseEnd` is journal-only and not sent over the host socket, keeping the wire protocol backward-compatible with older clients.
- Older saved sessions have no `ResponseEnd` records at all.
- During a live turn, the app already has the full ordered list of raw transcript rows (`rawItems`).

Instead, the app uses a pure structural projection (`Narration.project`): an assistant message is intermediary if a tool-like row follows it before the turn ends, unless it is the reply to a mid-turn steering message (below). That behaves identically across live streaming, disk replay, and pre-boundary journals.

## Projection pipeline and file map

Every display update runs from canonical `rawItems` through a fixed pipeline:

1. Filter `.thinking` rows when `showThinking == false`.
2. `Narration.project` (when `demoteNotes == true`) collapses intermediary messages into `.narration` rows and builds `narrationIDByRawItemID`.
3. `ToolGrouper.project` (when `groupTools == true`) folds consecutive standalone settled tool/edit runs into `.toolGroup` rows, rolls each sub-agent's nested calls into an inline `DelegateNestedSummary` on the sub-agent's own row, emits nested groups for non-delegate parents (such as workflows), and builds `groupIDByRawItemID`.
4. `ToolGrouper.foldWorkBlocks` (when `groupTools == true && demoteNotes == true`) folds each contiguous settled top-level stretch containing at least one `.narration` and one settled tool/edit/group into a single expandable work-group `.toolGroup` (`work-group-<anchor>`, `noteCount > 0`), leaving pure tool runs, lone notes without settled tools, active/held-open tools, sub-agents, background shell jobs, and non-delegate nested parents outside.
5. `foldingWork` (when `foldFinishedWork == true`, the default) folds each stretch of work between two messages into one row. See "Folded work".
6. `TranscriptDocumentView.normalizeStackedToolSpacings` removes gaps between adjacent stackable tool/diff/card-group rows at the same depth.

Key files:

- `app/macos/Sources/Narration.swift`: `NarrationPayload`, `Narration.project`, `isToolLike`, `isTurnBoundary`, and stand-in excerpt / full-Markdown builders.
- `app/macos/Sources/NarrationRowView.swift`: collapsed 2-line dimmed row with trailing fade mask, and expanded `"Show less"` header.
- `app/macos/Sources/Peek.swift`: `DelegateNestedSummary` and `PeekToolCall` (`isJobFinished`, `nestedSummary`, `canExpand`).
- `app/macos/Sources/ToolGrouping.swift`: `TranscriptPreferences` (`groupTools`, `demoteNotes`), `ToolGroupPayload`, and `ToolGrouper.project`.
- `app/macos/Sources/ToolCardView.swift`: `ToolCardView` (one-line sub-agent + quiet settled background job rendering) and `ToolGroupCardView` (`isQuiet`, `usesQuietHeight`, `iconSpec`).
- `app/macos/Sources/HostClient.swift`: `HostEventDecoder` (`JobFinished`) and `TranscriptEventReducer` (in-place background shell job tracking and settlement).
- `app/macos/Sources/InspectorCommands.swift`, `app/macos/Sources/ComposerView.swift` and `app/macos/Sources/NativeActivityStrip.swift`: post-turn failed background job tracking (`postTurnFailedJobIDs`) and `JobsStripPill` in the status strip.
- `app/macos/Sources/TranscriptView.swift`: `TranscriptDocumentView` projection wiring, fast-path guards, delegate expansion, `revealItem`, scroll anchoring, unread boundary lookup, copy, and live preference subscription.
- `app/macos/Sources/TranscriptFolding.swift`: what the reader opened and closed, and which turns, sections and `Commands` lists wait before they fold. `CardHolds.swift` times how long a settled call keeps its running look and its own row. Both decide on a `FoldContext` the document builds, so they can be tested without a view.
- `app/macos/Sources/TranscriptFindAndAccessibility.swift` and `app/macos/Sources/TranscriptSelection.swift`: Find highlight clipping, accessibility proxies, and plain-text vs. Markdown selection/copy.
- `app/macos/Sources/BtwDrawerView.swift`: opts `/btw` side transcripts out of note demotion.
- `app/macos/Sources/TranscriptSettingsPane.swift`: live **Shorten progress notes** toggle (off by default, stored under `PCodeTranscriptDimNotes`).
- `app/macos/Tests/QuietTranscriptTests.swift`: unit and document-level tests for demotion, one-line sub-agents, in-place background jobs, quiet pills, and edge cases.

## Folded work

**What the model wrote is never folded.** Folding everything but a turn's last message hid real answers again and again: models answer, then check on CI or tick off a step, and end on "already covered above". Each fix added an exception (a write-up under a short last word, a reply the user wrote back to) and the next case slipped through. No signal says which message is the answer: only OpenAI labels its text, `ResponseEnd` says a message led into a call but not that it wasn't an answer, and `antigravity:` records neither. So the guess now only decides how bright a message is.

`foldingWork` (`TurnWork.swift`) folds each stretch of commands and thoughts between two messages into a `.toolGroup` whose payload has `turnWork` set.

- **IDs.** A stretch is named after the first row of the message above it (`work-section-<row>`), or `turn-work-<turn>` before the first message, with `#2` and so on when something splits the work under one message. It is the same row while the turn runs and after, so a turn's end changes no row but the last one's text.
- **A finished turn** folds all its stretches. It is finished once its answer carries the copy action, which only `finishStreamingTurn` adds. Failed and stopped turns only keep the folds they had while running. Side questions, and turns with anything still running, stay itemized. The turn's time goes on the last stretch, or opens the row as "Worked for" when there is only one.
- **A running turn** folds a stretch just before the next message's first row lands (`settleRowsAbove` → `closeWorkSection`). It is then the last thing in the transcript, so it shrinks where it stands. Folding any later would have to move text the reader can see: don't trigger it from a tool start or in the sync that appends one. Off with **Shorten progress notes**, without **Group tool calls** or **Fold finished work**, and while Find is up.
- **One row already.** A lone call stays as it is, and a lone group of calls keeps its own row and ID and only gets the label (`ToolGroupPayload.standing`).
- **What splits a stretch:** warnings, errors, questions, and messages the user sent (`staysOutOfFolds`).
- **Expanded**, the row is followed by its rows exactly as the earlier passes left them, at their own depth.
- **Never under the reader.** `TranscriptFolding` keeps a live turn itemized (`itemizedTurnRows`), and single stretches too (`heldSectionRows`), while any row the fold would take is on screen, open or selected. Only a sync with `turnFolds: .clearOfReader` lets go of one (at turn end, or from `scheduleSectionFoldCheck`), because then nothing else changes and the scroll origin can make up for the lost height exactly. A message stays below a held stretch now, so it folds once it is off screen and not with the next message.
- **The row above a held answer.** The answer hold and Peek's opening position leave `TurnWork.room` above an answer that `Narration.followsWork`: exactly the folded row's height and gap.
- **Following** stops at the top of a long message, and goes on once a call shows it was said on the way (`resumeFromHeldAnswer`; `TranscriptItem.goesOn` on the phone).
- **Elapsed time** is measured live, and comes from the journal's record times on replay (`JournalTurnClock`, `.turnElapsed`).

`fullerReply` still places the line above an answer whose work is left open and Peek's opening scroll position (`leadingAnswerStart`). It uses Results' size rule (`SessionResults.isFuller`), which `pcode.copy_ui.fuller_block` repeats for the terminal's `/copy`.

## Muted notes

`Narration.isNote` (`MutedNotes.swift`) picks the messages drawn in the secondary ink: under `noteLimit`, prose only, with a call or another message after it. Not one sent with `message_user`, a reply to what the user said mid-turn, one the user replied to, or one that leads up to a question. The turn's last message has nothing after it, so it is never muted; a call alone only counts while the turn runs, as it can be stopped there.

Only the ink differs. The text is built with `ThinkingCardView.mutedTheme`, so its height is the same and nothing moves when a message turns out to be a note. Increase Contrast turns it off.

The phone gets `muted` on the row from `mobile_transcript`. `tests/data/muted_notes.json` holds both to the same cases, and `dev/answer_audit.py` replays every saved session to check that no message goes missing.

## Rules and exceptions

### What demotes prose

- Only top-level (`depth == 0`) assistant Markdown rows (`.prose`, `.codeBlock`, `.table`, `.answerActions`) participate. Rows belonging to one message share an ID prefix before the last `-` (`turn-<t>-md-<block>-<n>` on replay, `<msg>-b<n>` while streaming).
- `Narration.project` scans `rawItems` backward to compute `toolAfter[i]`. A `.prompt` (including mid-turn steering) or `.continuation` resets the scan.
- Messages with `toolAfter == true` collapse to one `.narration` row (`narration-<messageID>`, suffixed `#2` etc. if a late delta split the message). Messages with `toolAfter == false` (final answers, tool-less turns, and streaming messages before a tool starts) pass through untouched.
- **Replies to steering are answers.** The first message after a steering prompt (a non-side `.prompt` with `isMainTurnPrompt == false`) passes through untouched even when tools follow it, as long as no top-level tool row sits between the prompt and the message. The user asked something mid-turn and this is the reply; the model going back to work afterwards doesn't make it a note. If the model's first move after the steering was a tool call, later text is a note as usual.
- A collapsed note shows up to two lines of the opening prose dimmed like thinking, with a trailing fade mask when clamped; if the message opens with code or a table, it renders a one-line stand-in (`lang: \`first line\`` or `Col A · Col B`). Clicking expands it in place as a `"Show less"` header above the message's original rows.
- When both `groupTools` and `demoteNotes` are on, contiguous settled stretches mixing demoted notes and settled tools/edits fold into one quiet `.toolGroup` row (`work-group-<anchor>`) prioritizing file edits/writes and naming the note count (e.g. `46 tools · 7 edits · 18 shells · 7 notes`). Hovering peeks the chronological arc of note excerpts and tool bursts; clicking expands level-1 to the indented timeline of notes and per-step tool groups, and clicking an inner group or note expands level-2. If a user already expanded an inner note, tool group, or tool before the outer work group forms live, `syncProjectedItems` auto-opens the new work group so nothing collapses out from under them.

### Sectioned stretches

Background jobs and sub-agents never join a group (`ToolGrouper.isGroupable`), so each one splits the tools around it into a separate pill and a long stretch reads as stripes. `ToolGrouper.sectionStretches` is the last projection pass (it runs whenever `groupTools` is on, with or without `demoteNotes`) and reorganizes such a stretch.

- A stretch is a run of top-level work rows (tools, edits, pills, work groups, demoted notes, jobs, sub-agents) bounded by anything else: prose, a prompt, a thinking row, a system note. Rows never move across that boundary.
- It is sectioned once it holds `sectionChunkFloor` (3) runs of steps separated by jobs or sub-agents. Below that the rows stay in order.
- Output order: a `Commands` heading and the settled jobs, a `Sub-agents` heading and the settled sub-agents, one rollup (`work-group-digest-<anchor>`, `ToolGroupPayload.isDigest`) holding every step's entries and notes, then everything still running or held open, in start order.
- The rollup's ID extends `workGroupIDPrefix`, so auto-open, live settle and reveal treat it as a collapsed work group. `groupIDByRawItemID` points every hidden row at it.
- Expanded, the rollup shows the original pills in order one level deeper, with a `.note(tone: .timelineMarker)` row (`marker-<id>`) where each listed job or sub-agent ran. The sections stay where they are.
- A heading is a `.note` drawn as a header line (`ToolRowHeader.sectionHeadingText`): row height, text on the rows' column, title in medium weight, no icon. `sectionGap` separates one section's last row from the next heading.
- A `Commands` section lists at most `sectionListLimit` (3) jobs. Past that the heading becomes a `.toolGroup` row (`work-group-commands-<anchor>`, `ToolGroupPayload.isCommandSection`) with the same text, holding every job; it opens like any group, with the jobs one level deeper. Sub-agents are always listed.
- Height: running rows stack flush under the rollup (`stacksFlush` in `TranscriptView`), so a row leaving that tail for a listed section leaves the stretch as tall as it was. Adding a section's first heading or a marker inside an expanded rollup only grows the stretch downward; nothing shrinks above visible prose.
- Folding a section, or a job joining a folded one, does shorten the stretch. The projection folds by default (history, catch-up); `TranscriptFolding` vetoes it. Its `projectHoldingCommandSections` runs on every `syncProjectedItems` and decides afresh from the unhindered projection: jobs on display that would be newly hidden wait while `foldWouldMoveVisibleAnswer` is true or one of them is expanded or selected. A listed section about to fold stays a list (`listedSectionIDs`, passed to the projection); a job about to join an already folded section keeps its row in the tail (`tailHeldCommandIDs`, passed as `heldOpenIDs`). `scheduleSectionFoldCheck` re-projects after an idle layout pass once a hold can go (scrolling re-projects nothing), and `syncProjectedItems` passes off-screen pinned height shifts through `pinnedShiftAbove` so an off-screen fold never pulls visible answer text upward. Collapsing an opened section is the reader's own and is never vetoed.

### Rows that do not count as tool calls

`Narration.isToolLike` returns `false` for two non-invocation `.tool` rows so they never demote the answer above them:

- **Synthetic `/btw` status rows** (`btw-*-status`): emitted by `/btw` threads while running or on error.
- **Asynchronous `JobFinished` notices** (`call.isJobFinished`): defense-in-depth guard alongside in-place job updates (below) so a `JobFinished` row can never dim an answer above it even if constructed directly.

When the model actually invokes `shell(..., background=true)`, `start_command`, or `delegate_task(run_in_background=true)`, the event carries a real `call_id` (`isJobFinished == false`), so it does demote prose written before it and stays consistent across `ToolStarted` and `ToolSummary`.

### One-line sub-agents

- A sub-agent (`call.isDelegate`) is always its own single line and never merges into an anonymous tool pill (foreground or background, running or settled).
- Its nested calls do not mount a separate nested group row. Instead, `ToolGrouper.project` computes a `DelegateNestedSummary` on the sub-agent row itself:
  - While active (`call.isRunning` or any nested child running): spinner, accent rail and fill, and the active/latest nested call as a trailing ticker (`Sub-agent · <purpose> · read Narration.swift`).
  - Once settled: quiet weight matching collapsed tool pills (no fill at rest, hidden rail, muted outline checkmark, label kept) with the nested count inline (`Sub-agent · <purpose> · 42 tools`, plus red `N failed` if any) and duration in the right-aligned column.
- Clicking the sub-agent opens its card in the split below (`SessionPane.toggleAgentCard`, `AgentOverviewState.picked`). A row expands in place, with its nested calls underneath at `depth + 1`, only for a worker the Inspector store doesn't know, or for a search match inside it. From Peek a click brings the session up first.

### In-place background shell jobs

- In Pcode.app, a shell launch that returns a still-running job (`[jN · running · ...]`) stays running in place (`isRunning == true`, `isBackgroundJob == true`, strictly one line; `streamsOutput` only decides whether hovering shows its line count), even across `turnEnded`.
- When `JobFinished` arrives, `TranscriptEventReducer` matches the launching row by job ID (or running command fallback) and flips it from running to its settled exit status (`exit 0`, `exit N`, or failed) and quiet weight in place. Nothing is appended beneath the final answer (including for orphan `JobFinished` notices).
- If a background job exits failed or non-zero after the turn ended, `InspectorCommandsStore.postTurnFailedJobIDs` surfaces it in the status strip's `JobsStripPill` (`1 job failed`) until clicked (which opens the command in Activity) or the next turn begins.
- Terminal sessions still append the `JobFinished` line as before because scrollback there cannot be rewritten in place.

### Quiet vs. card tool pills

- `ToolGroupCardView.isQuiet(payload)` is true when `!isExpanded && runningCount == 0 && windowEntries.isEmpty`. That covers both settled top-level pills and settled nested tool groups under non-delegate parents (e.g. `run_workflow`).
- Quiet pills draw with no card fill at rest (hover still lights them up), a muted outline icon (`checkmark.circle`, or `xmark.circle` when every entry failed), and lighter regular text. `N failed` always keeps `toolFailureForeground`.
- `ToolGroupCardView.usesQuietHeight(payload)` is `isQuiet(payload) && !payload.isNestedGroup`. Top-level quiet pills use `quietRowHeight` (22pt); settled nested groups keep `rowHeight` (28pt) so card-to-quiet restyling never changes their single-line height.
- Quiet pills, delegates, and background jobs return `false` from `isStackableTool`, keeping normal gaps instead of fusing flush against adjacent cards (so settling a background job in place never shifts spacing).

## Invariants

### Height stability rule

> A row's height may change only while it's the last thing in the transcript, or when you click it.

Removing or shrinking a row that already has content below it pulls later scrollback upward and breaks reading flow. Tool runs absorbing into a pill at the tail are fine; async completions finishing behind later output must never move scrollback.

What enforces this:

- Sub-agents stay a single fixed-height row from launch through every nested call through completion, and never fold into adjacent pills.
- Background shell jobs stay a single fixed-height row from launch through `JobFinished` in place, and nothing ever appends beneath the final answer.
- Settled nested tool groups (under workflows) keep `rowHeight` (28pt) when switching from card to quiet styling.
- **Messages sent with `message_user` are never notes.** Their message ID contains `Narration.toUserMarker`, so they stay in full and out of every fold wherever the turn goes next.
- Mid-turn steering inserts a `.prompt` boundary, so later tools cannot collapse messages from before the steering prompt.

Known minor remaining cases to keep in mind:

- In a parallel batch of foreground tools, earlier finished calls can still fold into a group above a sibling that is still running.
- Non-delegate nested groups (workflows) still collapse their 1-row live window when the workflow settles.
- If a `Thinking` or `Note` row lands between a message and the following tool call, demoting that message shrinks a row above the `Thinking`/`Note` row.

### Other invariants not to break

- **Copy:** Selecting a collapsed `.narration` row copies the full message as rendered plain text (no Markdown code fences); Copy as Markdown copies `payload.markdown`. Selecting a collapsed work-group row copies its summary line (matching pure collapsed `.toolGroup` rows).
- **Find highlights:** `TextKit2BlockView` clips match rects to its bounds so hits on clamped lines never paint a sliver outside the 2-line clip.
- **Unread boundary (not drawn; sets where an unread session opens):** Resolves raw row IDs through `narrationIDByRawItemID` and `groupIDByRawItemID` (which maps nested sub-agent calls to their parent sub-agent ID) so the boundary stays anchored.
- **Scroll anchoring on toggle:** `syncProjectedItems` maps between raw row IDs and collapsed narration IDs (`narrationIDByRawItemID` and `oldNarrationMap`) so toggling `demoteNotes` or expanding/collapsing a note keeps the viewport anchored.
- **Accessibility and links:** Single-line notes that are neither clamped nor `hasMore` are non-expandable; toggling updates accessibility proxy labels/roles; hovering links inside a collapsed note shows the pointing-hand cursor.
- **`/btw` isolation:** `BtwTranscriptHostView` passes `allowsNoteDemotion: false` to `TranscriptScrollView`, which sets `demoteNotes = false` and skips the live preference subscription so side-question threads never dim or collapse their answers.
