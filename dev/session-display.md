# Session display: Activity and Results

This is the core design for how Pcode.app shows a single session. New session UI should be judged against it, and existing surfaces that disagree with it are candidates for change, not precedent.

## The problem

A session is read in two different situations:

- **While it runs.** You want to know what is happening right now: what the models are thinking, what they are changing, what each sub-agent is doing, what the session is waiting on.
- **After it ran.** You want to know what came out of it: the answer, the PR and its state, what was completed, and what needs you.

The transcript has been serving both. Dimming and clamping progress notes, muting thinking, collapsing tool groups and settling rows ([quiet-transcript.md](quiet-transcript.md), [mid-turn-text-visibility.md](mid-turn-text-visibility.md)) make a finished turn easier to read and a running one harder to watch. Outcome state lives somewhere else again: the Inbox, the Board, Files, the inspector and the composer status strip ([review-inbox.md](review-inbox.md), [inspector-and-diffs-plan.md](inspector-and-diffs-plan.md)). To understand one session you assemble it from several surfaces.

## Principle

> Activity should make it easy to trust the process. Results should make it unnecessary to read the process.

A session has two primary views, **Activity** and **Results**. They are two projections of the same session, not two kinds of session, and the full transcript stays reachable as the audit trail. Each view is optimized for its own question and makes no compromises for the other.

| | Activity | Results |
|---|---|---|
| Question | What is happening right now? | What came out of this? |
| Organized | Chronologically, by agent | By outcome and artifact |
| Thinking | Prominent | Hidden |
| Tool calls | Detailed | Only as evidence |
| File changes | Live, incremental | Consolidated, reviewable |
| Sub-agents | Each one's live activity | Their contributions and findings |
| Progress notes | Full size | Omitted |
| Final answer | Streams in place | First-class, rendered in full |
| Attention | Interruptions and questions | Outstanding decisions |
| Movement | Follows execution | Stable reading surface |

## Activity

Activity is deliberately verbose. Verbose means the investigation and the decisions are visible, not that every file read gets its own row.

- Model-provided thinking is shown by default, with enough contrast and room to read.
- Progress notes are not dimmed or clamped. While you are watching, they are the most useful thing the model writes.
- Edits appear as they happen: files touched, inline diffs, meaningful command output.
- The current operation is always visible: generating, running a command, waiting on CI, waiting on a worker, and for how long.
- Failures and their recovery are conspicuous. They belong here and usually not in Results.
- Understanding what is happening never requires opening the inspector. The inspector adds depth.

Sub-agents are participants, not something behind a status indicator. You are watching a team, and the parent is one member of it. A compact list of active agents stays visible with each agent's current operation, elapsed time and state. The stream can be read as all agents interleaved with attribution, the parent alone, or one worker alone. A worker's question can be answered from here.

## Results

Results is not a shortened transcript. It is a different organization of the same session, and it should let you understand the outcome within a few seconds of opening it. Top to bottom:

1. **Needs you.** Present only when something is actionable: an unanswered question, an approval, work ready for review, a failed check that needs intervention, an unresolved finding, a blocker, a choice between options. Each item carries its action. Unread and needs-you stay separate: reading an answer does not resolve a decision.
2. **Current work.** Driven by the work actually associated with the session, never by what the final message happens to mention. A session may have several work items or none.
3. **Answer.** The final answer, in full Markdown, with no thinking or tool calls interleaved, and with copy, branch, fork and jump-to-transcript actions. It is the model's own text. Results never substitutes a generated summary for it.
4. **Completed and remaining.** What was accomplished, with the plan, worker outcomes and verification as expandable evidence.

Sections above the answer stay compact so the answer is reachable without scrolling past a wall of cards.

Work types and what Results shows for each:

| Work type | Shown |
|---|---|
| Pull request | State, checks, reviews, mergeability, actions |
| Local changes | Consolidated diff, files, branch, commits |
| Investigation | Findings, conclusions, references |
| Code review | Findings by severity and resolution |
| Implementation | Changes, verification, remaining work |
| Generated document | Preview, open, copy, export |
| Browser task | Outcome, pages, captured artifacts |
| Planning | Proposed plan, decisions, open questions |

A research question does not get an empty PR panel. A session that opened three PRs makes all three easy to find.

### Answers across turns

Results is not the last turn. The last answer of a long session may be "Yes, that was intentional", and that must not become the whole of Results. Session-level work (PRs, changes, attention) is kept apart from turn-level answers. Answers are listed latest first, each identified by the prompt that produced it rather than a turn number, with the latest expanded.

### Claims and verified state

A completed plan step is a claim. A merged PR is a fact reported by GitHub. Results shows verified state where it exists and never upgrades a claim to a fact. The answer is a historical record; artifact status is live and stays current without another agent turn.

## Three independent states

| Dimension | Examples |
|---|---|
| Execution | Running, idle, paused, failed |
| Work | In progress, waiting for CI, ready for review, merged |
| Attention | Nothing needed, question, approval, blocker |

The agent finishing is not the work finishing. A turn can end while checks run; an idle session can need you; a worker can need input while its parent keeps going. No surface may collapse these three into one status.

## Switching

Split is a manual layout for viewing both projections together. Activity stays mounted above the sub-agent tray slot, which shows a live grid of work and evidence cards plus the latest completed answer. Its height preference is independent of the worker grid. Keep Split across turns and follow-ups until the reader switches views or docks the worker grid. Do not auto-open it.

Outside Split, the defaults are:

| Event | Behaviour |
|---|---|
| Start a prompt, or submit a follow-up | Activity |
| Open a running session | Activity |
| Open an idle session | Results |
| Open a review notification | Results, at the relevant work item |
| Open a worker question | That worker and its question |
| Turn ends while you are following live | Results |
| Turn ends while you are reading earlier activity | Stay; offer "View results" |
| You switch views by hand | Your choice is kept for that session |

Never steal the reader's position. Each view keeps its own scroll position, selection, expanded sections and filters. This extends the existing rule that answer text on screen never moves up on its own.

## Ownership

```text
                    Session
       ┌───────────────┼────────────────┐
   Execution         Outcomes        History
   agent events      artifacts       full journal
   thinking          answers         all messages
   tool calls        attention       tool details
   live edits        work status
   workers           verification
       │               │                │
   ACTIVITY          RESULTS         TRANSCRIPT
```

The session is the authoritative place to understand that session. The Inbox is the cross-session aggregation of attention, and the Board the cross-session aggregation of work. All of them read the same work, review and attention state; a new surface must not grow its own PR tracking or attention model.

## Build order

1. **Results view.** The view switcher, the latest answer in full, previous answers by prompt, existing session work, PR status and attention items, links into the existing review and diff UI, idle sessions default to Results.
2. **Live Activity.** Drop the historical-reading compromises from the live presentation, raise thinking and note visibility, attribute and filter by agent, keep the current operation visible.
3. **Artifact-native Results.** Consistent presentation per work type, artifacts tied to turns and workers, completed work and verification consolidated, multiple and past PRs, externally changing status kept current.
4. **Simplify.** Revisit every transcript setting, status indicator, inspector section and duplicated work surface. Some exist only because one view was serving two purposes.

## Out of scope

- The terminal `pcode` transcript. It keeps its own scrollback toggles.
- Replacing the Inbox or the Board. They stay as cross-session views.

## Implementation notes

Phase 1 (build order step 1) is in `app/macos/PCode`:

- `PCodeSessionViewMode.swift`: `PCodeSessionViewMode` (`activity`, `results`); `PCodeSessionViewModePolicy`, the pure reducer for the Switching table; `PCodeSessionViewModeStore`, manual choices by session ID in `UserDefaults`; `PCodeSessionViewModeState`, the per-pane observable (`pane.viewMode`). Phase 2 should observe `pane.viewMode.$mode`.
- `PCodeSessionResults.swift`: `PCodeSessionResults`, the value model, with `build(tree:plan:isRunning:review:reviewable:attention:approval:agents:changes:)`. It reads the existing stores and keeps no state.
- `PCodeSessionResultsView.swift`: `PCodeSessionViewSwitcher`, `PCodeSessionViewSwitcherPlacement` (which panes switch views), `PCodeSessionResultsView`, and `PCodeSessionResultsUIState` (`pane.resultsUI`: expanded answers and scroll offset).
- `PCodeConversationTurnNode.finalAnswer` (`PCodeConversationTree.swift`) is the answer source. It applies the transcript's rule for the row that gets the copy button: the last top-level message of a completed turn with no tool call or edit after it (`toolAfterResponse`). `endedAt` carries the journal time.
- `PCodeSessionPane` feeds the state: `noteTurnEventForViewMode` reports model turns from the host's `turnStarted`/`turnEnded` events (not from `activity`, which also reads as running for a `!command`, a slash command or host startup), `composer.userSubmits` reports prompts, `noteOpenedForViewMode()` is called from `PCodeWorkspace.select`, and `showActivityForReveal()` brings Activity forward for a search hit or an inspector jump.
- A turn that starts by itself (a continuation, a scheduled prompt) leaves a reader in Results where they are; only their own prompt switches to Activity.
- `PCodeNativeSessionPaneContent` (`PCodeComposerView.swift`) mounts the switcher and lays Results over the transcript, which stays mounted at zero opacity. Results itself is mounted only while shown.
- In a pane that switches views, the attention banner is drawn by `PCodeNativeSessionPaneContent` under the switcher, in the same hidden layer as the transcript, so switching views never resizes the transcript. Results shows the same banner under "Needs you". Other panes keep it in `PCodeSessionPaneView`.
- A host starting up reads as `running` but is not a turn: `PCodeSessionPane.isTurnInFlight` leaves it out, so a session reopened after a relaunch still lands on Results.
- Tests: `app/macos/Tests/PCodeSessionResultsTests.swift` (`PCodeSessionViewModePolicyTests`, `PCodeSessionResultsTests`).

Phase 2 (build order step 2, live Activity) is in `app/macos/PCode`:

- **Progress notes full size by default:** `PCodeTranscriptPreferences.demoteNotes` (`PCodeToolGrouping.swift`) now defaults to `false` under a new key (`PCodeTranscriptDimNotes`). The legacy `PCodeTranscriptDemoteNotes` key is dropped on load because a stored `true` cannot be distinguished from the old default. **Settings > Transcript** (`PCodeTranscriptSettingsPane.swift`) keeps an opt-in **Dim progress notes** toggle. Switching between Activity and Results never re-projects the transcript.
- **Thinking visible and readable:** `src/pcode/preferences.py` already defaults `show_thinking` to `"scrollback"`, and `PCodeThinkingVisibility.loadDefaultFromPreferences()` returns `true` unless set to `"off"`, so both the host and the app show thinking by default without changing the CLI or overriding users who turned it off. `PCodeThinkingCardView` (`PCodeTranscriptCards.swift`) uses `thinkingTheme(_:)` (`foregroundAlpha = 0.84`, `bodyScale = 0.94`, stronger left rail) instead of `mutedTheme` (`0.68`, `0.9`), which remains for opt-in dimmed notes (`PCodeNarrationRowView.swift`).
- **Live edits, command output, and conspicuous failures:**
  - `PCodeTranscriptDocumentView.opensLiveEdit(depth:lineCount:)` (`PCodeTranscriptView.swift`, called from `PCodeTranscriptEventReducer` in `PCodeHostClient.swift`) opens live top-level edit previews and short completed edits (`<= 60` lines) with their diff showing when `autoExpand` contains `.edits`. History replay keeps diffs folded, and an open live edit stays open until the reader closes it so nothing above later prose shrinks on its own.
  - `PCodeToolCardView.latestOutputLines` (`PCodeToolCardView.swift`) streams up to 5 newest lines (`liveOutputLineLimit`) beneath a running foreground command while keeping background jobs at 1 line.
  - `PCodePeekToolCall.isConspicuousFailure` (`PCodePeek.swift`) identifies failed calls and non-zero shell exits with output; `PCodeToolGrouper.isGroupable` excludes them (and failed diffs) so they keep their own top-level row with up to 3 closing lines in failure colour (`PCodeToolCardView.failureOutputLines`).
- **Active agents strip and worker stream overlay:** `PCodeActiveAgents.swift` (`PCodeActiveAgents`, `PCodeActiveAgentsUIState`) and `PCodeActiveAgentsView.swift` (`PCodeActiveAgentsPaneLayer`, `PCodeActiveAgentsStrip`, `PCodeActiveAgentStreamOverlay`), mounted inside `PCodeNativeSessionPaneContent` (`PCodeComposerView.swift`).
  - Hidden when the current turn has no workers. When visible, a fixed-height (`36pt`) horizontal chip strip stays below the switcher and never resizes the transcript when workers finish and collapse into a count (`N done` / `N done · M failed`), or when the turn finishes; starting the next turn clears it and resets selection to Main. The strip and overlay observe `agentsStore` and composer status in their own subviews so worker tool calls do not re-render the transcript host; `PCodeTranscriptScrollView` holds scrolled-up text in place when top chrome (the strip or attention banner) appears or disappears.
  - When a session attaches mid-turn with the Inspector closed, `PCodeSessionPane.latestOpenTurnHasSubAgents` applies the history to `agentsStore` right away if the latest main turn is still open with workers (settled histories stay deferred), and `PCodeSessionViewModeState.attachedMidTurn` switches a relaunch-attached session to Activity if its history shows an open turn and the reader has not chosen a view since.
  - Selecting a worker layers `PCodeActiveAgentStreamOverlay` (`PCodeEventTranscriptView` backed by `agentsStore.streamFeed(for:)`) over the still-mounted main transcript. Pending questions show prominently with inline reply controls reusing `pane.manageWorker` (moved onto `PCodeSessionPane` from `PCodeInspectorSplit`).
- **Current operation in the status strip:** `PCodeHostClientState.phaseTarget` (`PCodeHostRPCClient.swift`) and `PCodeActivityStripDetail` (`PCodeActiveAgents.swift`), rendered by `PCodeActivityStripDetailView` in `PCodeNativeActivityStrip.swift`. Shows what the running tool is working on (command, file, or search, parsed from the host's `status` after `" · "`) whenever the strip displays the host's own phase, and a clickable orange `"N need your answer"` badge when waiting workers need input (jumping straight to that worker in Activity).
- **Tests:** `app/macos/Tests/PCodeLiveActivityTests.swift`, `app/macos/Tests/PCodeActiveAgentsTests.swift`, and additional cases in `app/macos/Tests/PCodeAnswerStabilityTests.swift` and `app/macos/Tests/PCodeSessionResultsTests.swift`.

Phase 3 (build order step 3, artifact-native Results) is in `app/macos/PCode`:

- **Hydrating Results on appear:** `PCodeSessionResultsBody.onAppear` and `.onReceive(pane.deferredInspectorEventsBuffered)` call `pane.flushDeferredInspectorEvents()` so `agentsStore.agents`, `commandsStore.commands`, and `filesStore` populate for idle sessions and late `.history`/reconnect replays even when the Inspector stays closed. `applyOrDeferClosedInspectorEvent` still defers for unselected and background panes without firing `pane.objectWillChange`.
- **Current work and live PR refresh (with a clean slot for `PCodeTrackedWorkList`):**
  - `PCodeSessionResults.PullRequest` carries `branch`, `base` (`branch → base`), checks and review labels, and `checkedAt`. The live PR card in `PCodeSessionResultsView.swift` renders these alongside a lightweight **Refresh** button wired to `workspace.refreshReview(item)`, so externally merged or updated PRs refresh without another agent turn.
  - `PCodeSessionResults.LocalChanges` carries the changed files list (`ChangedFile`), shown as a compact summary with an expandable per-file list that jumps straight to that file's diff in Inspector Files (`openChanges(filePath:scope:.session)`).
  - `currentWorkSection` stays modular and focused on git, PR, and session artifacts so session `98948e4f`'s Markdown `WORK.md` / `PCodeTrackedWorkList` can slot cleanly beside it once merged.
- **Secondary and historical artifacts below the Answer:** Kept below the latest and previous answers so the Answer is never pushed down behind a wall of cards.
  - **Past pull requests:** `PCodePRHistory.scan(session:)` (`PCodePRHistory.swift`) looks up a single session's PR receipts without evicting other sessions from the shared actor cache, and `PCodePRHistory.check` fetches live GitHub status (`Open`, `Draft`, `Merged`, `Closed`). `PCodeSessionResults.pastPullRequests` deduplicates against the live PR via `PCodePastPR.liveID(_:)`.
  - **Observed verification:** `PCodeSessionResults.verifications(from:)` classifies shell runs from `commandsStore.commands` (`pytest`, `xcodebuild`, `make test`/`lint`/`app-test`/`docs`, `cargo`, `go`, `npm`/`pnpm`/`yarn`/`bun`, `vitest`, `jest`, `ruff`, `mypy`, `pyright`, `tsc`, `swift`, etc.) with observed pass/fail/exit-code state, elapsed time, turn attribution, and an expandable output tail. Results shows one outcome per kind by default. Only the most recently started run of each identical command per worker or main session counts, so a focused test cannot hide a different suite's failure. Expand the summary for the full run history, separate from model-reported plan steps.
  - **Worker outcomes:** `PCodeSessionResults.workerOutcomes(from:)` summarizes finished sub-agents from `agentsStore.agents` with status, turn title attribution, review verdict, expandable Markdown report preview via `PCodeSessionResultsMarkdown`, and an Inspector jump.
  - **Documents and Browser artifacts:** `PCodeSessionResults.documentArtifacts(from:)` surfaces newly added document files (`.md`, `.txt`, `.html`, `.pdf`, `.svg`, `.png`, etc.) with Open in Inspector and Copy path actions. `PCodeSessionResults.browserSnapshot(from:)` lists non-blank tabs and downloads started by that session's tabs (`PCodeBrowserDownloads.recordedTransferIDs`), selecting the tab and opening Inspector Browser on click.
- **Answer actions and switching/notification routing:**
  - Each answer in Results offers **Branch** (when not head and not synthetic live, reusing `PCodeHostControlRPC.navigateTree`) and **Fork** (reusing `workspace.forkTarget` and `workspace.presentForkSheet`) alongside Copy and Show in transcript.
  - `PCodeSessionViewModePolicy` adds `.openedForReview` (lands on Results) and `.openedForWorkerQuestion` (lands on Activity), exposed via `PCodeSessionViewModeState.openForReview`/`openForWorkerQuestion` and `PCodeSessionPane.openForReview`/`openForWorkerQuestion(agentID:)`.
  - Clicking **Answer** on a worker question in Results routes directly to Activity with that worker selected in `activeAgentsUI`, so the reader replies inline without opening the Inspector. Notification opens (`openSessionFromNotification`), review sheet "Open Session" (`openSessionForReview`), and Inbox past-PR row opens apply the same routing.
- **Tests:** Expanded `PCodeSessionViewModePolicyTests` and `PCodeSessionResultsTests` in `app/macos/Tests/PCodeSessionResultsTests.swift`.

Phase 4 (build order step 4, simplify surfaces and docs) is in `app/macos/PCode`:

- **Single source for plan, approval, thinking, and worker status:**
  - `PCodePlanPlacement.showsFloatingCard(..., showingResults:)` (`PCodePlanCard.swift`, wired in `PCodeComposerView.swift`) suppresses the pinned gutter plan card while Results is showing (Results already shows Plan steps inline; the status strip's Plan popover remains reachable on click).
  - `PCodeSessionResultsView.needsYouSection` reuses `PCodeApprovalCard` directly when `session.pendingApproval` is live (preserving MCP Cancel, server identity, and scrollable selectable details), and `PCodeNativeSessionPaneContent.cards(verticalPadding:showingResults:)` suppresses the duplicate approval card above the composer while Results is showing.
  - `PCodeNativeActivityStrip` hides `PCodeThinkingToggle` when viewing Results (`showsThinkingToggle: interactive && !showsResults`), since Results never shows thinking.
  - `PCodeActivityStripDetail.showsWorkerSummary` (`PCodeActiveAgents.swift`, rendered inside `PCodeActivityStripDetailView` in `PCodeNativeActivityStrip.swift`) suppresses the composer strip's inline `workerActivity` summary while Activity's top Active Agents strip is visible for the current turn, keeping it visible in Results, Conductor, and Peek.
- **Command palette & settings clarity:**
  - `PCodeCommandPalette.Command` adds `.showActivity` ("Show Session Activity") and `.showResults` ("Show Session Results") for switching panes.
  - `PCodeTranscriptSettingsPane.swift` and `PCodeSettingsSearch.swift` clarify that **Dim progress notes** applies to Activity (Results always omits notes) and update the stale **Auto-expand tool groups** footer to match live inline edit previews.
  - Updated `docs/app/index.md`, `docs/app/composer.md`, and `docs/app/transcript.md` to match the two-view display.
- **Tests:** Added coverage in `PCodeInspectorPlanAndWrapTests.swift`, `PCodeActiveAgentsTests.swift`, and `PCodeCommandPaletteTests.swift`.

Tracked work items appear below the latest answer and in the Results tray, including items hidden from Board and Inbox. They are agent reports, not verification evidence.

Deferred / not built yet:

- **"All agents" interleaved, attributed stream** (Phase 2): `PCodeInspectorAgentsStore.streamLogs` stores per-worker `[PCodeHostEvent]` without cross-agent sequence numbers or timestamps, and Main's transcript lives in `PCodeTranscriptDocumentView.rawItems`. Building a truthful chronological merge requires host-level event ordering/attribution across Main and workers rather than guessing arrival order in the UI.
