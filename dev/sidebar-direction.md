# Sidebar direction: stable workspace, predictable queues

Accepted product direction for Pcode.app. This is a rollout plan, not a description of everything already shipped. See [the user guide](../docs/app/sessions.md#sidebar-views) for current behavior.

The test: leave ten agents working across five projects. A minute later you should be able to reach for a particular conversation without searching again, and tell at a glance who needs you.

## Interaction contract

- Show state immediately (counts, dots, spinners, errors, approval requests). Position is a separate decision. Selecting, reading, renaming, streaming, tool progress, hydrating history or reconnecting a host must not by themselves promote a session or a project.
- One session, one address. Explicit pin, archive, drag, create and view changes can change the layout. A selected session in a queue may retain a temporary place after its state changes; release it on navigation. Never let this suppress a new blocker.
- Keep project expansion, manual order and sort choices across restarts. Don't reveal a selection on every refresh. Preserve the viewport when changes occur above it. Protect a pressed row, open menu or drag first, a visible selection second, otherwise the first fully visible row. Don't freeze live updates indefinitely under a parked pointer.
- Explain moves locally: immediate indicator changes, short insert/remove transitions, roughly 180–220 ms for intentional moves, coalesce bursts, crossfade view changes. Respect Reduce Motion.

## Views

**Projects is a workspace.** One draggable folder list, not an automatic active/inactive split. New folders append. Preserve existing order on migration. Keep collapsed folders closed, show compact attention/running/unread counts, offer Hide inactive projects rather than automatic reshuffling.

- **Stable** is the new default within Projects. Respect an explicit existing sort. Pins first, new conversations just below, forks under their parent. Keep relative positions through every state change. Support manual ordering, including pins. Keep a draft's identity when it becomes a saved session.
- **Status** is an opt-in local queue. Use the same vocabulary as global Status, with compact separators where useful, keeping pins and fork families together.
- **Recent** should use the same conversational clock as global Recent, scoped to a project.
- Separate Earlier sessions from Backlog. Prefer explicit put-away; if adding cleanup later, only on launch and never for unread, active, blocked, pinned, selected or draft rows.

**Status is the queue of who needs you, filed by reading.** It shares To Do's look (no headings, thin lines, a folded tray at the bottom) but nothing has to be checked off. Pinned, Unread and Running fold from their own line, which names them only while folded (`SidebarSectionEdge`); what needs the user never folds. Top to bottom: Pinned, Needs You (blocking requests first, then failures and reviews, longest waiting first within a reason), Drafts, Unread (newest reply first), Running (oldest start first), and a Read tray. Running sits below Unread, in the same anchored tray as in To Do, so runs starting and ending never move what the user can act on. The row icons name the groups, so each one needs its own: pin, attention mark, spinner, unread dot, pencil. Drafts stay out of Read because a new session must not open inside a folded tray. The folded tray still shows the open session, which would otherwise be nowhere in the sidebar after a relaunch. New arrivals append to queues, except Unread, which reads like an inbox: replies block nothing, and the latest is the one most likely wanted. Never hide urgent work just to keep a pin still.

**To Do is a worklist.** It also lists whatever needs the user first (below the pins), and answers what is left. Status is the global default. A Space that recorded To Do while that was only the default opens in Status, with a one-time note (`SidebarStore.restoredGroupMode`). It is a view over the same sessions: Pinned, To Do and Running, with Done folded in a footer where the other views have Archived. Done is a lighter put-away than Archive and is undone by the next turn. The rules live in `SessionDone.swift`. A mark is compared by turn count, never by `updated`, so renames and background saves can't reopen a session. A blocker that comes up after a manual mark brings the session back. A delivery marks a session done only if the user turned that on (`HistoryStore.doneWhenDeliveredKey`): agents often merge their own work before the user has read the answer, and the check runs as the app is activated, so by default it looked like reading had filed the session. It acts once per change, and never against a later decision by the user. The selected row moves with its state like any other: a worklist that shows a finished session under Running, or a delivered one under To Do, because it happens to be open is wrong about what is left. Unread is a separate state and never decides whether a session is done, or opening one would make its row vanish; the Done header carries the unread mark instead. The first time the view is shown, sessions already read get done marks (`SessionDone.starting`), so it doesn't open on a backlog; after that, reading marks nothing done unless the user turned that on, and then only once they leave the session (`Workspace.settleReadSessions`). The other views ignore Done entirely.

**Fork families travel together within a section, never across.** In To Do and Status a fork is listed under its parent, and the family stands where its first member would, which is the one exception to each section's own order. A section says what state a session is in, so a running fork doesn't pull its finished parent out of Done; the two rows link to each other instead. Following a link may scroll the sidebar and open Done, since the user asked where the session is. Recent and Unread Only are ordered by time and only link. The rules live in `SidebarForkFamilies.swift`.

**Recent is a timeline.** Order by creation, message submission or a new response, not opening, reading, background saves or host state. **Unread Only** is a temporary newest-first filter; retain the opened item until navigating away. Keep keyboard navigation in visible order.

## Delivery and verification

1. Remove project promotion. Protect selected rows on automatic read, completion and resolution, except in To Do. Avoid selection reveal on unrelated changes.
2. Ship Stable and migrate preferences. Follow with persistent manual session order, pin order and Earlier sessions.
3. Align queue order and recency clocks. Add a fixed activity summary above the list if needed for discoverability; it should navigate or filter and restore the previous viewport. Only then retire pin promotion for urgent work.
4. Protect pointer targets and viewport anchors during bursts, refine motion, and test with dozens of sessions. Exercise menu clicks during completions, keyboard triage, last unread in a section, new approvals, collapsed folders, draft saves, forks, app restart and Reduce Motion. Verify both logical order and on-screen coordinates in an isolated app.

## Rollout ledger

- First slice: one remembered folder list, migration from both legacy lists, temporary Hide Inactive Projects, Stable by default for unset project preferences, draft creation dates, parent-anchored forks and creation-based paging. An explicitly chosen Status or Recent sort is retained. Recent within projects now uses the global activity clock, while still grouping drafts, pins and forks.
- Queue slice: ordered unread in both status sorts (first oldest-first, now newest-first), no read-time boost in Idle, and temporary placement with live counts for selected replies, running work and resolved attention. New blockers can still promote a selection. Scroll-to-selection is already limited to explicit view changes.
- Next: manual ordering of session families and pins, Earlier sessions, and compact local status headings. Extra surfaced history in Stable currently lasts for the workspace lifetime. Legacy undated sessions fall back to ID order.
- Then: attention navigation before permanent pin placement, input and scroll anchoring, burst coalescing and motion checks. Keep global Status pins eligible for Running and Needs You until attention is discoverable without promotion. Don't treat an ordering unit test as verification of pointer or viewport stability.
