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

Defaults do the work, and an explicit choice always wins.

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

Not built yet: opening a review notification at its work item, opening a worker question at that worker, branch and fork actions on an answer, several work items per session, worker outcomes and verification under "Completed and remaining".
