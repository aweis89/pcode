# Session display: one view that ends in the result

This is the core design for how Pcode.app shows a single session. New session UI should be judged against it, and existing surfaces that disagree with it are candidates for change, not precedent.

## The problem

A session is read in two different situations:

- **While it runs.** You want to know what is happening right now: what the models are thinking, what they are changing, what each sub-agent is doing, what the session is waiting on.
- **After it ran.** You want to know what came out of it: the answer, what was completed, the PR and its state, and what needs you.

An earlier version of this design answered with two views, Activity and Results, plus a Split layout and a table of rules for which one you landed on. That was two surfaces to learn, a switcher to operate, and a Results page that grew standing sections (verification runs guessed from shell commands, worker outcomes, past PRs, documents, browser pages) until the answer was one card among many.

## Principle

> One scrollback. The answer is the last thing in it.

A session has one view: its transcript, which ends in the final answer. While a turn runs the transcript is a live view of the work. When it ends the work folds into one row, and the answer stands under the prompt as ordinary text. What the session changed stays beside its name throughout. History is a scroll up, not another tab.

## While a turn runs

The live transcript is deliberately verbose. Verbose means the investigation and the decisions are visible, not that every file read gets its own row.

- Model-provided thinking is shown by default, with enough contrast and room to read: in a soft well under `Thinking 4s`, then `Thought 6s`. The well tells it from the answer. A rail with near-full ink came first; it read as a blockquote and weighed as much as the answer, and dimming it enough to step back made it tiring to read.
- A thought stays open while the calls it led to run, since it says what they are for. It used to fold when the first of them started, which was too soon to have read it. It rests once the model moves on: to the next thought, a message or the end of the turn (`foldThoughts`, on by default). Thinking on in another block joins the same row (`TranscriptEventReducer.beginThinking`). `restAwakeThought` folds it before what follows is laid out, so nothing below is pulled up. Folded and open text have the same characters at the same offsets, so Find and selections carry over.
- A step is a written-out thought and its calls. When the next thought starts, the step before it joins one row over it, `3 earlier steps` (`EarlierSteps.swift`), so the end of a running turn is always that row, the open thought, the spinner, and the running calls. Calls still running keep their rows. A message ends the run; the last thought over it folds to two lines, drawn like the calls' rows. A step with text selected or a call opened, or scrolled back to, stays as it is. Opened, the row lists the steps in order, and "Worked for" opens straight to them.
- A thought that is only a title (`ThinkingPayload.caption`; Codex models write one per step) is the heading of the calls under it: label-sized, flush with the prose, close to its first call and apart from the row above. It is told by its text, never by the model. Putting the title on the call's own line was considered and dropped: the command already fills the line, and a second call would have to undo it.
- Two or more titled steps in a row are one line (`ThinkingSteps`): the latest title and `5 earlier steps`, over one group with all their calls. It stands where the first title was and is always one line high, so the next step only changes its words (a lone title can still wrap in a very narrow pane). The titles are taken out before calls are grouped, so grouping, holds and the live heading treat the steps as a single run of calls; running calls, background commands and sub-agents keep their rows. Clicking the line lists every title over its own calls; the group's row lists the calls alone. A written-out thought, a message or a note ends the run and never joins one. With tool grouping off, nothing merges.
- The step in progress shows in full: its progress note is not dimmed or clamped. When the model moves on to the next step, the last one folds into a line with the note's opening words, so a long turn reads as a list of what was done with the current step under it.
- Edits appear as they happen: files touched and line counts. Their diffs stay folded until opened, unless **Edits and writes** auto-expand is on.
- A running command is one line, however long it runs or much it prints: purpose, a breathing dot and clock. Its output is evidence, not narrative, so it shows only in a row the reader opened. Finished calls at the end of the transcript stay visible for 2–3 seconds before folding into their group, unless prose arrives or the turn ends sooner.
- The current operation is always visible: generating, running a command, waiting on CI, waiting on a worker, and for how long.
- A failed turn is conspicuous. A failed tool call is not: most are retried straight away, so it is marked and counted but never opens or keeps a row by itself.
- Understanding what is happening never requires opening the inspector. The inspector adds depth.

Sub-agents are participants, and they travel with the work: while any run, one **agents section** (`AgentsTail.swift`) is the last thing in the transcript, and text streams in above it. Its header (`Meanwhile · 3 agents`) heads one line per agent with its task, what it is doing now, model and clock, in the order they were delegated. Past four, three show and the last line counts the rest; a question takes the place of a healthy row, never hides behind the count, and replaces the agent's activity in orange. The rows stay while text streams: a section that folded at every paragraph would pump the transcript all turn. A finished agent's row leaves and its report lands as a line above. When the lead only waits for its agents, or is done, the header reads `Still running` and has the spinner, and there is no live heading.

The section is laid out in the bottom padding, below the result, so what shrinks or changes in it can never pull answer text; a new agent's row scrolls a pinned view like any new line. It also keeps its place when the live heading or a call or two above it goes (up to `AgentsTailSlot.holdLimit`), since the next text takes that room. Scrolled away from, its header stays at the bottom edge with **Latest** in it, naming the question if there is one, so the editor needs no agent controls. It is an overlay on the scroll view, not a moved row, so it cannot lag behind the scroll. Only the lead's own transcript has a section. Considered and dropped: agents orbiting the spinner (hides what each is doing), lines down the margin (no room in a narrow pane), a pill over the text, and bordered cards side by side (they squeeze, stay large and repeat the split).

Where they were delegated, sub-agents leave one line that never changes height. Several together share one (`Handed out 3 · ✓ Checking CSV quoting · …`, `isAgentReceipt`), which ticks them off and opens to a row each. One alone is its own row: task, model and clock, then the first line of its report (`ToolCardView.agentStatusText`). A report that comes back before anything else is said (thoughts do not count) shows on that row, or on a line under a shared one, which has only the tick; a later one gets a line where it arrived. One that lands in the middle of a reply has that line live but not after a reload, since the journal records the reply after it. Choosing an agent changes the transcript and editor together. The split opens only on request.

What accumulates during a turn shows where it already lives: the plan in the strip's meter and its drawer over the top of the transcript (lined up with the prose, opened and closed only by the reader), the changes in the title bar, attention in the banner above it, approvals and the agent's questions above the composer (the question card is shared with the floating panel, `QuestionPanel.swift`). What the agent is doing now heads the work it belongs to: one **live heading** per turn (`LiveHeading.swift`), the spinner and the turn's clock on a line of their own and, under it, a line with the slowly breathing phase and the counts of the calls folded so far (`Running command · 30 tools · 7 edits`), with the running calls below it. It stands where the step's collapsed row will be, so calls fold into a heading that is already there and nothing below it jumps. It is there from the start of the turn (`Thinking`), moves on after each new piece of text, and steps aside while the answer streams, since arriving text says the same thing; if the text pauses it fades back in. Under a streaming thought only the spinner and the clock show: the thought's own label names the phase. The room for the phase is kept, so its line comes and goes without moving anything. With tool grouping off nothing folds, so it comes last there, after the calls, and stays in view. When a step ends, its line stays as that step's collapsed row. Only the heading spins: a running call has a breathing dot and its own clock. Hovering a heading that has work in it shows the chevron at the end of its line. The phase shows its own time from 10 seconds unless a call below has a clock or the phase is as old as the turn, and when the host calls the turn quiet (`src/pcode/quiet_watch.py`), `No updates for 1m 30s` takes that clock's place; it is never a warning colour, since silence isn't a fault. The turn's time, the one its "Worked for" row will give, runs beside the spinner and in the Stop button and never restarts when the phase changes. The heading's spinner and its text both start on the prose's left edge; the calls running under it are a step in, joined to it by the same line as an open group's (`NestingGuides.swift`), so opening the heading doesn't move them sideways. Scrolling away, during a turn or after it, offers Latest in the editor's row of controls, so it takes no lines from the scrollback; when that row is not showing it is a small arrow in the transcript's bottom corner. Stop stays in that row independently of the draft and dictation.

The heading scrolls away, and there is none while text or a thought streams, so the provider's logo in the model pill (`LiveProviderLogo`) moves for the whole turn. The heading says what the agent is doing; the logo says that it is working. Only one is loud: the logo keeps to its calmest pace while the heading is in view, and picks up with the phase while it isn't. Both turn amber for a retry, a wait on the reader or a failed host, and for the last two the logo also stops.

The native editor grows with its text, not focus or turn state. Model and effort controls default to the row above it. Settings → Editor can move them into the selected session’s title bar. Panes without their own title controls keep them with the editor. The composer style (`ComposerStyle`, also in Settings → Editor) decides whether that row shares the editor's card, floats above it, or sits under the text.

### The side panel is run from the title bar

Files, Activity, Apps and Browser are one switcher in the title bar (`PanelSwitcher.swift`), and the panel has no tab row of its own. Before, an open browser lit three controls: its own title-bar icon, the inspector's and the panel's tab.

- **A click opens a tab, and a click on the lit one closes the panel.** Closing never quits the browser or an app.
- **Each tab says what is happening in it while it is closed**: changed files, running workers and jobs, the agent at work in the browser or an app, and an orange dot when one needs you. Dots take no width, and ordinary commands don't count, so the title bar doesn't twitch during a turn.
- **Apps is there only while the agent has apps open.** The others always are, so Browser can start one.
- **The panel has one row on top**, the tab's own toolbar, with Expand and Close lying over its end (`PanelControls`).
- **Side lives above the editor**: it starts a conversation rather than showing the session's work. With the model in the title bar that row comes and goes, so Side goes up with it.
- **What a session runs with is one button, ⓘ, plus the rows the reader pins** (`SessionTitleControls.swift`). Access, thinking and MCP were each a button up here, then all only in the card, which put the ones people use often two clicks away. Thinking is pinned by default. The pins fold back into ⓘ together before the title gives up its minimum, and ⓘ takes over the color of any alert whose button isn't showing.
- There is no layout menu. It repeated what a tab's and a pane's own right-click menus have, and was empty without an extension added.

## The result

The result is what came out of the session, and nothing else. It should be readable in a few seconds. Three places show it:

1. **The final answer**, in the transcript: the model's own text, drawn like any other. A finished turn is its prompt, a "Worked for" row and the answer, so the answer needs no heading, recap or tint; an earlier version had all three and repeated what was already on screen. Only when finished work is left open (**Settings > Transcript**) does a plain grey line mark where the answer starts.
2. **The changes**, beside the session's name (below).
3. **Follow-ups**, under the answer, and usually nothing: a tracked work item that asks a question, or whose named check failed, and what CI says of the work just pushed (below).

An answer is mostly a short report that points at files, commits and pull requests, so those are where the app adds to the Markdown (`ReferenceLink`, `LinkPeek.swift`). A reference looks like prose until the pointer is on it: a faint underline once it is known to be real, never a pill or a card in the text. The underline is drawn over text already laid out, so its arrival moves nothing.

Peek has the changes in its header too, and its card holds the question, the answer and the tracked work ([work-types.md](work-types.md)).

The plan is not part of the result. It is how the work was done, it is the model's claim, and the strip's meter keeps it one click away.

### The fork family hangs from the session's name

A session with fork relatives has a button beside its name that opens the whole family as a tree (`ForkTreeCard.swift`, `ForkFamily.swift`). It is about the session, so it can't depend on the sidebar's view, filter or folds: it reads every saved session, archived ones included.

- **It stays open while you switch sessions with it**, and in one place, since the title's button moves with the length of the name. That is why one presenter per window owns it and not the button.
- **Resting on a session peeks at it**, beside the tree and not in the sidebar's drawer, which the tree would cover (`PeekClearing.swift`). Moving on to that card keeps it when the tree closes.
- **The sidebar's Peek has it on its right**, where there is room. Left of Peek was considered: Peek would shift between rows with and without forks, and the tree would lie on the way to it.
- **Typing goes to the session** and closes it. Arrows and Return stay in the tree.
- **The number is the size of the family** and doesn't change with status. A dot over the corner says a relative is running or needs you, and takes no width.

A strip above the transcript (costs height, shows no siblings), a side panel tab (displaces Files for what is mostly a pair) and `/tree` (turns within one session) were considered and dropped.

### Changes sit with the session's name

The line counts, then the pull request's or merge's status, are one item in the title bar right after the project and its branch: that is the branch they are about. The group starts at the content card's left edge, so it doesn't drift as the title changes; in a window too narrow for that it moves toward the arrows before the names are shortened. Next to the panel tabs was considered and dropped: it reads as part of the Files control, and that end is already full. They build up while the session works and stay in the same spot when it ends. Two earlier places were dropped: under the answer, which can't be seen during the work, and the transcript's left margin, which repeated the title bar's counts and had no room in narrow panes.

- **Nothing shows until there is something**: a session that only answered a question has no item.
- **The totals say what they count**: "22 files", and "3 attachments" on the item beside it. The attachments say theirs only while the panel's tabs have room for their names too; tighter still, the files drop theirs, then the status, leaving symbols and numbers. The files' symbol is the Files tab's document; a plus and minus read as a count of lines.
- **Only the status has colour of its own.** Green is merged or passing, orange needs a commit or a push, red is failing. Uncommitted edits come before the pull request, however well that is doing.
- **During a turn** the only merge state shown is "Merged", for a session that has made commits, and the next edit takes it away (a merged pull request's status too). The others are left out, since the files are still changing. The pull request stays and is followed, so one opened midway appears.
- **The branch's pull request** is a `#123` link between the branch and the changes, and opens on GitHub. The changes then leave the number out. In the project's own checkout the pull request is the branch's, not the session's work, so it is only a link there, with its status as the icon.
- **The branch opens a card** (`BranchSwitcher.swift`): update from the base, create a pull request, copy the name. Updating fetches and merges, never rebases, since the branch may be pushed; a merge that conflicts is undone and offered to the agent (`src/pcode/branch_update.py`). The agent also creates the pull request: it knows what the work was, and one click is then enough. That is only offered once GitHub has said there is none.
- **In the project's own checkout** the card also lists the other branches to switch to. Every session in that checkout switches with it, so it says how many share it. Git carries uncommitted edits along, which it also says. It doesn't mention that `/worktree merge` lands on whichever branch is out there: a note about that was nearly always showing and meant nothing to a reader. Branches out in another worktree can't be picked.
- **Nothing in the card changes the branch while a session is working in that checkout**, and nothing is stashed, forced or reset. The stash is shared by all worktrees, so a stash here could be popped by another session.
- **Clicking it** opens the details: the pull request, changed files, tracked work, Review, Refresh and Open PR.
- **Pull requests the session created** add a grey pull request mark, with a count for several, whatever the status is about; the details list them, in any repository. pcode finds them in its finished shell commands (`src/pcode/session_prs.py`), not by asking GitHub, so a new one appears within seconds. A link in the output proves nothing by itself: the command must be one that creates a pull request. `2>&1 | tail -1` can hide that the branch already had one, so such a link is dropped if GitHub says it is older than the command. GitHub is asked from the session's own trusted project, never from a checkout of the other repository; otherwise the link shows without a status. They never feed the merge state: one merged elsewhere says nothing about these changes.
- **It has a chevron and an outline**, since a flat grey capsule read as a status badge and hid that the details open from it.
- **Its head is the number of files**, and the attachments' is theirs (`OutputCounter.swift`). It lifts and glows once when the agent's work raises it, then is still. More lines in the same files, opening a session and reconnecting to one don't light it, or it would stop meaning anything. The glow stays on the number: tinting or sweeping the whole pill drew the eye away from what changed, and was dropped.
- **The attachments sit right after it** in the same shape (`SessionOutputPill`): both are what came out of the session, while its name is only a name. They stay two buttons because they open different things: a card, and the full-window slideshow. The icon is a picture, not a paperclip, because most of them are the agent's own screenshots and drawings.
- **In a session split** each column's name carries its own.
- **In Peek** it leads the header, so the card doesn't list changes again. A closed session shows its pull requests, its tracked work and the changes pcode recorded, but not its edit events, which aren't loaded.
- **Where it is tight** the names before it shorten first, then the files and the status drop their words, so the project and branch don't vanish for them. The counts, the mark and the attachments stay. A split's columns and Peek do the same below a set width.

What a work type adds to the result is what its agent reports on the work item. A `WORK.md` is prose and declares no schema, so "work type specifics" are the item's phase, summary, next step and attachments, written as that brief asks.

### No commands, except named checks

A result shows **zero commands** unless one is a completion criterion. The agent names a criterion by attaching it to a work item as an artifact of kind `check` whose value is the command (`work_attach`). The result then shows that command with what the app observed it do: passed, failed with its exit code, running, ran without its own exit status (piped onward, or followed by `||` or `;`), or not observed in this session.

The agent names the criterion; the app supplies the outcome. A check is never upgraded from a claim to a fact by the agent saying so, and a command the agent did not attach never appears, however test-like it looks. The app does not classify shell commands.

### What the result leaves out

- **Needs you.** One view means the attention banner, the approval card and the worker-question badge are already on screen. The result does not repeat them.
- **Earlier answers.** They are in the scrollback where they were written (and in Peek, which has no scrollback, behind their questions). Only the latest turn has a result. The model does not mark answers as superseded: a missed call would leave a stale answer looking current, and a wrong one would hide an answer the reader wanted.
- **Worker outcomes, past PRs, documents, browser pages.** They are reachable in the Inspector and the Inbox. One shows in a result only if the agent attached it to a work item.

### Claims and verified state

A completed plan step and a work item marked done are claims. A merged PR and a check's exit code are facts. The result labels which is which and never upgrades one to the other. The answer is a historical record; PR status is live and stays current without another agent turn.

### CI on pushed work

An answer that ends "CI is still running" is soon wrong, and nothing corrects it. So one line under the answer, and the status by the session's name, say what GitHub's checks say now (`app/shared/CI/CommitCI.swift`, `app/macos/Sources/CommitCIs.swift`, `src/pcode/commit_ci.py`). Both are filled in by pcode; the model has no part in them.

- **Which commit.** The session's record (`changes.json`) names its commits. CI runs on the commit that was pushed, often a merge made after the session's last one, so `candidates` looks from that commit forward along the default branch and takes the first that has checks. Work pushed to a branch of its own is newer, so it comes first.
- **Whose commit, in a shared checkout.** Its HEAD log has everyone's commits, so `src/pcode/session_commits.py` looks at it when one of the session's shell commands ends, and saves a commit to `commits.jsonl` only if it was made while that command ran and the command shows that it made it: the log has the random action only that command was given (`change_events`), or the command runs `git commit` (or a cherry-pick or revert) and printed `[main 1a2b3c4] …`, or it gives `git commit` a message with exactly that subject. The last is needed: agents mostly commit with `-q` or through `| tail`, and print nothing. Any other commit is left out and shows nothing: one a script or the user made, a subject under 10 characters ("wip"), a message from a file in a longer command, two commits with one subject while the command ran, or a command killed without saying when. What can still go wrong: a commit command that fails while another session commits the very same subject in the same checkout, or one that commits and also prints another session's `[main …]` line. A command that goes on after its commit, such as to watch CI, is only looked at when it ends. `candidates` then looks forward from the commit, along the default branch or the one it was made on, so it can name a later push that has it in. One rebased before its push (`git pull --rebase`) is found by its author, time and subject. A push is saved too, only so that the answer is asked for again.
- **When it shows.** While checks run, for 30 minutes after they pass, and for a day after they fail: later, a fix has likely gone out elsewhere. Once there it stays until the next turn, always one line high, because a line that left by itself would move the answer being read. It is followed during a turn too, so that it is there when the answer lands.
- **A cancelled check** is neither a pass nor a failure. Here it usually means a newer push.
- **By the name**, "CI running" and "CI failed" replace "Merged", which would read as finished. A pull request's own status already says it, and is left alone.
- **On the iPhone** the line is beside the buttons under the last answer, in the height they already have, so it never moves the answer. The wording and the rules above are one file for both apps. `mobile_changes.CommitChecks` asks as often as `CommitCIs` does, only about the open session, and sends what `commit_ci` prints as `ci` in the `changes` message.
- **No answer is saved.** A reopened session says nothing until GitHub has answered.

## Three independent states

| Dimension | Examples |
|---|---|
| Execution | Running, idle, paused, failed |
| Work | In progress, waiting for CI, ready for review, merged |
| Attention | Nothing needed, question, approval, blocker |

The agent finishing is not the work finishing. A turn can end while checks run; an idle session can need you; a worker can need input while its parent keeps going. No surface may collapse these three into one status.

## Editing a sent prompt

While a sent prompt is in the composer, the rows below it are folded into one chip (`EditFold`, `TranscriptEditFold.swift`), which puts the prompt right above the composer: the two are one place, and what sending leaves behind is out of the way.

- **It is the reader's own fold**, so it may move the answer. It never starts while a turn runs, and a turn that starts by itself opens it with the prompt staying where it is.
- **Sent, the rows stay away** until the new branch replaces them, so the old answer doesn't flash back.
- **The rows move as one sheet**, glued under the prompt on the same curve. Shrinking each row by itself was tried: their text piled up on the way.

## Where the reader lands

| Event | Behaviour |
|---|---|
| Turn ends while you are following live | The answer stays where it is. Follow-ups, if any, appear below it and the view follows them, stopping with their top near the top of the window if they don't fit |
| Turn ends with an answer taller than the window | The answer's first line stays on screen, with the "Worked for" row above it; follow-ups are below it |
| Turn ends while you are reading earlier | Nothing moves; Latest leads to the end of the answer |
| Open an idle session | Where you left it, or the unread mark; otherwise the end of the transcript, on the latest answer |
| Open a review notification | The end of the transcript |
| Open a worker question | That worker's stream and its question |
| Next turn starts | Follow-ups go away and the changes stay by the session's name |

Never steal the reader's position. Follow-ups live below the last row, so they can never move answer text by changing on its own: it grows and shrinks into space below everything the reader is on. This extends the rule that answer text on screen never moves up on its own.

## Everything said about one request

A request often gets more than one reply: the model stops to wait for a reviewer, answers a message sent mid-turn, or a job reports after the write-up. `SessionResults.answers(in:)` groups them by the turn the user started, across turns the session continued by itself (a finished job, provider background work).

- The newest reply always leads. It can be a correction, so nothing decides that it doesn't matter.
- If an earlier reply is much longer (`fuller(than:in:)`), it shows in full below, because the newest is often "nothing else to change". Length only decides what is open, never what is listed.
- The rest are listed under **earlier replies**, a reply to a mid-turn message by that message. Don't lead with the first reply instead: most early stops are "waiting for the review".
- Requests after the latest answer that ended without one are named (`unanswered`). A job reporting after a request failed doesn't answer it: the report stands on its own and the request still counts as failed.
- Reply boundaries come from `ResponseEnd` and `steering` records ([response-boundaries.md](response-boundaries.md)), so older journals miss the stops within a turn. A steering message followed by a tool call got no reply of its own. Job turns are known by `source: "job"`, recorded since December 2026.

## Peek

Peek is for a glance, so it shows the result instead of the session. A finished session's Peek card holds the question, the final answer and tracked work, with **Show transcript** to read everything and the usual composer to reply. A closed session's card is built from disk without constructing transcript rows. A session that is still running peeks at its live transcript, because there is no result yet.

The last question often means nothing alone ("do #1"), so Peek lists the **earlier questions** above it: the newest three, with the rest behind **Show N more**. Opening one shows it in full with its answer. This is the one place earlier answers appear in a result, and only when asked for.

The card opens with a **status line** (`SessionResults.statusFacts`): how the last turn ended and what waits on the user. The header has the changes, where an open pull request not checked lately says how old that look is.

There is no generated summary of the session. An on-device model was tried on 14 real sessions in December 2026 and got facts wrong (an open pull request "merged", a comparison reversed). `AGENT_INSTRUCTIONS` asks the agent to open its final reply with the outcome instead. Try again only with a stronger model, written from the original messages rather than an earlier summary.

Peek has to be instant, so each part loads no sooner than it is needed:

- `PeekDigest` reads only the turn boundaries, the plan (for the composer's meter) and the latest answer's messages, skipping the tool calls and output that are most of a journal. For a request the session went on with by itself it reads back to the turn the user started. The card shows from that alone. The whole journal loads after it, for **Show transcript**.
- Earlier answers are read when one is opened (`PeekDigestCache.loadFullTree`).
- Digests are cached against the journal's file stat, so going back to a session draws in the same frame.
- A running session's transcript stays connected for a while after it leaves the screen (`LiveTranscriptController.isWarm`, a few at a time in `ParkedTranscripts`), so returning to it replays nothing. Its rows are updated but not mounted.

## Ownership

```text
                    Session
       ┌───────────────┼────────────────┐
   Execution         Outcomes        History
   agent events      final answer    full journal
   thinking          tracked work    all messages
   tool calls        changes, PR     tool details
   live edits
   workers           named checks
       │               │                │
   live rows         RESULT          scrollback
       └────────── one transcript ──────┘
```

The session is the authoritative place to understand that session. The Inbox is the cross-session aggregation of attention, and the Board the cross-session aggregation of work. All of them read the same work, review and attention state; a new surface must not grow its own PR tracking or attention model.

## Later

- A persistent side column for the result would be an Inspector tab fed by `SessionResults`, not a second pane layout.
- Live work-item progress during a turn has no surface of its own yet beyond the Board and Inbox.

## Out of scope

- The terminal `pcode` transcript. It keeps its own scrollback toggles.
- Replacing the Inbox or the Board. They stay as cross-session views.

## Implementation notes

The result is in `app/macos/Sources`:

- `SessionResults.swift`: `SessionResults`, the value model, with `build(tree:isRunning:review:reviewCheckedAt:reviewable:changes:commands:trackedWork:)`. It reads the existing stores and keeps no state. `checks(for:commands:)` turns `check` artifacts into `Check` values and matches each against the most recently started shell call in which that exact command was one step (`shellSteps`: `make lint` matches `cd app && make lint 2>&1`, never `make lint-all`, `make lint FIX=1` or `echo make lint`). A step whose status the line's exit code does not carry is `.ran`, never passed. `commands` is nil for a closed session, where a check is shown as reported with nothing said about whether it ran.
- `ResultCard.swift`: `ResultCard`, the card itself, drawn from a `SessionResults` value and a `ResultCardActions` of optional closures (a control is left out where its action is nil). Its `scope` says how much: all of it (Peek), the work (the status's details) or the follow-ups (under the transcript). `PaneResultView` builds the value from an open pane's stores. `TranscriptResultFooter` hosts it under the transcript. `PeekResultView` and `ClosedPeekResultView` are Peek's cards. `SessionResultPlacement` and `PeekResultPlacement` decide which panes show which.
- `ConversationTurnNode.finalAnswer` (`ConversationTree.swift`) is the answer source. It applies the transcript's rule for the row that gets the copy button: the last top-level message of a completed turn with no tool call or edit after it.
- `WorkStatus.swift`: `WorkGlance` is the status as a value. Each pane has one `WorkWatch` with what Git and GitHub say, kept current by `WorkWatcher` while the pane is on screen, and read by the title and the details. `WorkTitleStatus` draws it for an open session and `ClosedWorkStatus` for a closed one; both are a `WorkStatusButton`.
- **Where the counts come from.** Edit events miss files changed by shell commands, so a session in its own worktree is counted from Git. `src/pcode/session_changes.py` writes `changes.json` in the session's directory every 20 seconds of a turn and within 2 of a commit, however the turn ends, when the session is reopened, and before its worktree is removed. Nothing waits for that last write. It adds up the commits the worktree's own HEAD log says were made there, plus what is uncommitted: comparing with the base branch shows nothing after a merge, and comparing with the starting commit claims what a merge brought in. `RecordedChanges` reads it. Inside the worktree it replaces the edit events, edits elsewhere are added, and a session in a shared checkout has only its edit events. The Files tab's Session list follows the same record (`SessionChangesStore.setRecordedChanges`), and `GitDiffProvider.recordedPatches` reads the patches of those commits when it is shown. Once the worktree is gone, `mergeState(of:)` asks the main checkout whether the commits landed.
- **Worktrees the session makes itself** (`git worktree add` in a shell command, usually from the main checkout) each get a record of the same shape under `worktrees` in that file, saved as each command finishes too. `own_worktrees.py` takes one for the session's when Git registered it during a command that names it. It keeps that worktree's HEAD log open from then on, because one command often commits, rebases, merges and removes: Git deletes the log with the worktree, but an open file can still be read. A worktree that is `gone` gets one last record, of its commits only, and is never looked at again. If pcode restarted meanwhile, merges of its branch in the base branch's log stand in for it. Still missed: a worktree made and removed before anything looks, and removal after a restart with nothing merged locally by name. `RecordedChanges` adds up what removed worktrees did to one file, and says merged only if Git can speak for all of them.
- The line above an answer whose work is left open (`answerRule`) is drawn in the gap the rows already have, so it takes no part in the layout.
- **The footer is not a row.** `TranscriptDocumentView.installResultFooter` adds the hosting view as a subview and `setResultFooterHeight` reserves room for it in the layout engine's bottom padding (`TranscriptLayoutEngine.setBottomPadding`). Every pin, answer-hold and height rule therefore sees it as content below the last row. A reader following the bottom follows it, short of the answer hold, and stops at the result's top edge when the result is taller than the room left (`holdAtResultTopIfNeeded`, once per result; `scrollToBottomAndPin` goes to its end); anyone else stays put. When it shrinks, the existing bottom slack keeps the origin, so on-screen text does not drop.
- The footer shows only when no turn is in flight and there are follow-ups (`SessionResults.followUps`).
- `LiveTranscriptRepresentable.syncResultFooter` installs the footer for the session's own pane and removes it elsewhere (a Peek of the pane takes the footer down; returning rebuilds it).
- Local changes carry a merge state (`MergeState`: uncommitted, not merged, merged, merged but not pushed) against the repo's default branch (`origin/HEAD`, else `main`, else `master`). `GitDiffProvider.mergeState(in:absolutePaths:)` groups the session's changed files by their own repository (a session in the main checkout often edits a worktree under `.worktrees/`), runs `git status` and `git ls-files` on them there, then checks `merge-base --is-ancestor HEAD`, falling back to `diff --quiet <base> HEAD -- <files>` for squash merges, against the local and `origin/` branch. The state furthest from merged wins across repositories. Never count `git status --ignored` entries per file: Git reports an ignored folder or nested repo as one entry. `WorkWatch` rechecks when the files or turn state change, when the session's branch or its base moves, and every minute. `RepoBranches` looks for moves every 3 seconds (9 in the background) with one `git for-each-ref` shared by all of a repository's sessions; a move only starts a check, it never proves a merge. It never fetches, so a merge made on GitHub shows once something fetches, or through the pull request: a PR GitHub reports `MERGED` overrides "not merged", never "uncommitted". Files Git doesn't track give no state, and a closed session has one only for recorded changes.
- `PaneResultView` calls `pane.flushDeferredInspectorEvents()` on appear and on `deferredInspectorEventsBuffered`, so changed files and the command history populate for idle sessions with the Inspector closed.
- In Peek, `NativeSessionPaneContent` (`ComposerView.swift`) lays `PeekResultView` over the still-mounted transcript; `ClosedSessionPeekCard` (`Peek.swift`) shows `ClosedPeekResultView`, which reads the conversation tree from disk off the main thread, the journal's plan, tracked work and the review item, and falls back to the transcript when the session has no finished answer.
- `SessionPane.openForReview()` scrolls to the end of the transcript, or marks a pane not yet on screen to land there when its transcript mounts (`takeLandsAtResultOnMount`); `openForWorkerQuestion(agentID:)` selects that worker in `activeAgentsUI`.
- The session's own pane draws the attention banner in `NativeSessionPaneContent`, with the transcript. Other panes keep it in `SessionPaneView`.
- Tests: `app/macos/Tests/SessionResultsTests.swift` (`SessionResultPlacementTests`, `SessionResultsTests`), and `resultFooterNeverMovesTextTheReaderIsOn` in `AnswerStabilityTests.swift`.

The live transcript (formerly "Phase 2, live Activity") is in `app/macos/Sources`:

- **Progress notes full size by default:** `TranscriptPreferences.demoteNotes` (`ToolGrouping.swift`) now defaults to `false` under a new key (`PCodeTranscriptDimNotes`). The legacy `PCodeTranscriptDemoteNotes` key is dropped on load because a stored `true` cannot be distinguished from the old default. **Settings > Transcript** (`TranscriptSettingsPane.swift`) keeps an opt-in **Dim progress notes** toggle. 
- **Thinking visible and readable:** `src/pcode/preferences.py` already defaults `show_thinking` to `"scrollback"`, and `ThinkingVisibility.loadDefaultFromPreferences()` returns `true` unless set to `"off"`, so both the host and the app show thinking by default without changing the CLI or overriding users who turned it off. `ThinkingCardView` (`TranscriptCards.swift`) uses `thinkingTheme(_:)` (`foregroundAlpha = 0.84`, `bodyScale = 0.94`, a well; captions have their own look) instead of `mutedTheme` (`0.68`, `0.9`), which remains for opt-in dimmed notes (`NarrationRowView.swift`).
- **Live edits, command output, and failures:**
  - `TranscriptDocumentView.opensLiveEdit(depth:lineCount:)` (`TranscriptView.swift`, called from `TranscriptEventReducer` in `HostClient.swift`) opens live top-level edit previews and short completed edits (`<= 60` lines) with their diff showing when `autoExpand` contains `.edits` (off by default, so edits arrive folded). History replay keeps diffs folded, and an open live edit stays open until the reader closes it so nothing above later prose shrinks on its own.
  - A running call's row (`ToolCardView`) never shows output until opened, foreground or background. Once it has had its running look (`minimumRunningLookSeconds`), a settled call waits only `foldQuietSeconds` (at most `minimumLiveCardSeconds`) so calls finishing together fold in one motion.
  - Rows never pop (`Motion.swift`, `ActivityMotionTests`). A closed call's row waits hidden for its turn, then rises 6 pt and fades in whole; a curtain down one line reads as a pop. When it finishes only what changed moves: the text dims, the result wipes in after the name, the picture and clock fade in. An applied edit swaps only the words after its path, `(preview)` leaving before the counts come. A call folding by itself fades out in 100 ms while the gap takes 300 ms to close with a slow start (`Motion.Glide.liveFold`), so text doesn't slide through text; a fold the reader asked for answers at once (`.fold`). A row that arrives during a fold joins the slide of the row above it (`followGlides`), and its rise is on its contents (`sublayerTransform`), so the two never fight over one property.
  - Failed calls, non-zero exits and failed diffs fold like any other call (`ToolGrouper.isGroupable`) and never show output until opened. The row's glyph and exit tag mark them, in the failure tint only when the call failed to run: a non-zero exit is grey, in the background too, and a stopped job shows a stop mark with no exit code. A group's summary counts failed calls, and a job's event card is neutral whatever its exit code: the code shows in the compact row, and a rolled-up group counts the non-zero ones.
- **Worker switcher and transcript:** `AgentsTailController` (one per `TranscriptScrollView`) feeds the agents section and its stuck header from `InspectorAgentsStore`; a row calls `showActiveAgent`, the header opens `AgentOverviewSplit`, which occupies no space when closed. `AgentSwitcher` uses `ActiveAgents` to present the team above the editor while a worker is selected.
  - The switcher lists active and current-turn workers. Opening a historical worker explicitly from Activity or Threads includes that worker too. A question links directly to the worker.
  - When a session attaches mid-turn with the Inspector closed, `SessionPane.latestOpenTurnHasSubAgents` applies the history to `agentsStore` right away if the latest main turn is still open with workers (settled histories stay deferred).
  - `ActiveAgentsPaneLayer` keeps Main mounted under the selected stream. `WorkerComposer` occupies the usual editor slot and shares `overview.input(for:)` with Cards and Threads. Main keeps its own storage and undo stack. `submitWorkerDraft` checks the current selection and live status before sending; nested messages are appended to Main for review.
- **Waiting workers in the status strip:** while the reader is on another worker's stream, `ActivityStripDetail` (`ActiveAgents.swift`), rendered by `ActivityStripDetailView` in `NativeActivityStrip.swift`, shows a clickable orange `"N need your answer"` badge (jumping straight to that worker). Over Main the agents section says it. The strip deliberately does not repeat the running tool's command or file: the live heading and the row under it already show it.
- **Tests:** `app/macos/Tests/LiveActivityTests.swift`, `app/macos/Tests/ActiveAgentsTests.swift`, and additional cases in `app/macos/Tests/AnswerStabilityTests.swift`.

Deferred / not built yet:

- **"All agents" interleaved, attributed stream** (Phase 2): `InspectorAgentsStore.streamLogs` stores per-worker `[HostEvent]` without cross-agent sequence numbers or timestamps, and Main's transcript lives in `TranscriptDocumentView.rawItems`. Building a truthful chronological merge requires host-level event ordering/attribution across Main and workers rather than guessing arrival order in the UI.
