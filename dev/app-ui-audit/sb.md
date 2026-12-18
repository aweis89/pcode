# Sessions sidebar audit (instance `sb`)

Driven on an isolated test build in the background (window never key). 18 findings; evidence in tmp/ui-audit/shots/sb-*.png.

### Scroll offset survives a group-mode switch, so the selected row ends up off screen  [severity: low] [confirmed]
- Where: sidebar, Projects grouping scrolled down ~40 lines, then switch to Status grouping (`{"cmd":"sidebar","group_mode":"flat"}`).
- Seen: the new list keeps the old pixel offset: the section header and the selected "New session" row are scrolled off the top; nothing reveals the selection.
- Expected: reveal the selected row (or reset to top) when the list is rebuilt in another grouping.
- Evidence: tmp/ui-audit/shots/sb-1.png (left column = after the switch, middle = after scrolling back up)
- Likely source: PCodeSidebarView.swift (list ScrollView), PCodeWorkspace.setSidebarGroupMode

### Conductor-profile sessions show a raw UUID as the project  [severity: medium] [confirmed]
- Where: row "Find agent-triage planning flow…" (a541c8fa), Status and Projects grouping, and the project picker.
- Seen: project label is `be58f95c-f70a-48fc-b857-823…` (basename of `~/.local/state/pcode/conductor/profiles/<uuid>`); in Projects grouping it is a whole folder header `be58f95c-f70a-48fc-b857-…`; the picker lists it as a project too.
- Expected: a readable label (the conductor profile's name, or "conductor").
- Evidence: tmp/ui-audit/shots/sb-2.png
- Likely source: PCodeProjectGroup.swift (project label from path basename)

### Untitled sessions are indistinguishable  [severity: low] [confirmed]
- Where: bottom of the Idle list (12 rows) and the Archived sheet (2 rows).
- Seen: a run of identical "Untitled session / <project> / 10w" rows; projects are bare basenames `c`, `ws`, `tmp`. Nothing (first prompt, id, date) tells them apart.
- Expected: fall back to the first user prompt or a date, as search results do.
- Evidence: tmp/ui-audit/shots/sb-3.png
- Likely source: PCodeSidebarRowProps.swift / PCodeSessionInfo.label

### Failed sessions are marked inconsistently  [severity: medium] [confirmed]
- Where: Status grouping. c3939f3d (status failed, 0 turns, 9d old, untitled) vs 2b477faf "Neon status in gcloud…" (failed, 1 turn, 2w), 356ed111 and 1d190f1d (failed).
- Seen: c3939f3d sits in "Needs You" with a red dot; the other failed sessions sit in Idle with no mark at all, identical to completed ones. Cancelled sessions (8151e202, 969e6e60, 26037181) are also unmarked, which may be intended.
- Expected: one rule. `PCodeSidebarStatus.diskActivity` maps every `failed` to `.failed`, so either all should be flagged or old failures should visibly age out.
- Evidence: tmp/ui-audit/shots/sb-15.png (right column, Needs You), sb-16.png (Neon row plain), sb-3.png
- Likely source: PCodeHostWatcher.swift:373 `diskActivity` / `resolveActivity`, PCodeSidebarGrouping.swift:298 (sticky rows)

### A session saved as "running" shows as Running (spinner, elapsed timer) while open, though its host is idle  [severity: medium] [confirmed]
- Where: open f9922b86 "PR status and approvals in pcode" (session.json `status: running`, copied mid-turn).
- Seen: the row moves into a "Running 1" section ("8m elapsed" counter ticking) and the title bar shows a spinner; the host file says `state: idle`, `turns: 0`, and the transcript is not growing. It stayed Running for 15+ minutes while its pane was open. Later, after other sessions were opened, it flipped to "Needs You" with a red dot ("Session ended mid-turn"), which is the right answer, just late.
- Expected: a reattached session with no live turn is idle (or "interrupted"), not Running.
- Evidence: tmp/ui-audit/shots/sb-10.png
- Likely source: PCodeSessionPane.swift (activity from the restored transcript's last RunStatus "Waiting for model…"), PCodeSidebarGrouping.swift section `.running`

### Opening an old session and answering "Not now" marks it Unread and resets its age to "now"  [severity: medium] [confirmed]
- Where: d2a8557e (last updated 19m before) and 9cb35f94 (3h25m before); open, click "Not now" on the trust banner, select another session.
- Seen: while open, the row's age reads "now"; after leaving, both sit in "Unread 2" with a blue dot and ages counting from the moment they were opened (3m), ahead of every really recent session. No new response arrived.
- Expected: reading an old transcript does not make it unread or newer.
- Evidence: tmp/ui-audit/shots/sb-6.png, sb-7.png, sb-10.png
- Likely source: PCodeUnread.swift, PCodeHostWatcher.swift (host `started`/`updated` used as activity time)

### Notification card names the session by worktree and id, not its title  [severity: low] [confirmed]
- Where: bell at the top right while d2a8557e waits on the trust banner.
- Seen: card header "pcode-d2a8557e · d2a8557e", body "Waiting for your input."; the session title ("Investigate rainbow spinner in large sessions") is absent, and the trust question is described only as input. The bell badge and the "Needs You 1" header agreed (1), and both cleared after "Not now".
- Expected: the session title, and "Trust this repository?" as the reason.
- Evidence: tmp/ui-audit/shots/sb-4.png

### Search panel covers the left of the transcript and the composer  [severity: low] [confirmed]
- Where: File > Find Session… with any session open.
- Seen: the panel widens to 480pt over the main pane; transcript lines are cut mid-word at its edge and the composer's placeholder and model picker are hidden. The pane behind is dimmed but still shows "Jump to bottom".
- Expected: fine as an overlay, but the pane could shift or the scrim could be stronger; noted as a rough edge.
- Evidence: tmp/ui-audit/shots/sb-8.png

### Truncated row titles have no tooltip  [severity: medium] [confirmed in source; tooltips are not visible to the harness]
- Where: any long title at the default 250pt width ("Investigate rainbow spinner in l…", "qe-pw-automation onboarding a…"). Roughly half the rows are cut.
- Seen: the row is a `Button` with an accessibility label but no `.help(title)`; hovering only adds the hover fill and trailing action icons. The only ways to read a title are widening the sidebar (max 500pt, which fits most) or opening the session and reading the window title.
- Expected: a tooltip with the full title (and full project path) on hover.
- Evidence: tmp/ui-audit/shots/sb-18.png, sb-13.png (widths 200 / 400 / 500)
- Likely source: PCodeSidebarRows.swift:644 (row Button; `.help` exists only on the trailing controls)

### Rows with the same title and project cannot be told apart  [severity: low] [confirmed]
- Where: two adjacent "Record macOS coding harness…" rows (pcode, 4d); also the run of "Untitled session" rows above.
- Seen: identical title, project and age.
- Expected: tooltip or secondary detail (first prompt, short id, branch).
- Evidence: tmp/ui-audit/shots/sb-18.png

### "Sort Sessions by Status" is disabled outside Projects grouping, with no hint why  [severity: low] [confirmed]
- Where: View > Sort Sessions by Status with grouping Status (`flat`) or Recent (`none`).
- Seen: the item is disabled ("menu item … is disabled", twice). In Projects (`folders`) it works and flips sort_mode status -> classic. The title says "Sessions", not "within projects".
- Expected: a title that says what it scopes to ("Sort Within Projects by Status"), or hide it.
- Likely source: PCodeSidebarGrouping.swift:1372 `PCodeSidebarSortMenu.validateMenuItem`

### Open rows read "now" for as long as they stay open  [severity: low] [confirmed]
- Where: d2a8557e and 9cb35f94 in "Unread 2".
- Seen: age label still "now" 15+ minutes after they were opened and left (no activity in either), next to rows with real ages. Related to the unread/age finding above.
- Evidence: tmp/ui-audit/shots/sb-15.png, sb-17.png

### Conductor summary counts disagree with the sidebar headers  [severity: low] [unverified: one snapshot]
- Where: Conductor entry in the sidebar (opens a panel on the right of the pane).
- Seen: Conductor header "3 unread · 1 running · 1 needs you" and "Mark all 3 unread as read", while the sidebar showed Needs You 1, Running 1, Unread 2.
- Expected: the same number, or a visible reason (it may count the Needs You row as unread).
- Evidence: tmp/ui-audit/shots/sb-17.png

### A row with no age label  [severity: low] [unverified: one snapshot]
- Where: 8151e202 "PR status and reviews in pcode" (cancelled, 0 turns), after it had been opened by double-click.
- Seen: the age slot is empty while every neighbour shows one.
- Evidence: tmp/ui-audit/shots/sb-14.png (left column, top row)

### Right-click on a row left the app unresponsive for minutes  [severity: low] [unverified: harness artefact likely]
- Where: `g click --right` on a sidebar row, then `escape`, then `g move`.
- Seen: no menu window appeared in `dump`; the following `move`/`snap` call took 2m50s before the app answered again. Probably the synthetic right-click parked AppKit in a menu tracking loop, so this is a harness limit, but a real-mouse check is worth a minute.

## Notes (worked, or by design)
- Widths: `width` clamps to 200 minimum and 500 maximum; `reset` returns 250. At 200 the four top tabs (Sessions/Browser/Board/Terminal) still fit and ages do not collide with titles; at 500 most titles are whole. No overlap seen at 200/250/400/500.
- Group modes `flat` (Status), `folders` (Projects), `none` (Recent) and sort modes `status`/`classic` all switch instantly; Recent order matched `session.json` `updated` descending for the rows checked (top ~20 and the 4d-2w range).
- Section headers: counts matched the rows (Needs You 1-2, Running 1, Unread 2, Idle 100, Archived 1-2) and updated as rows moved. Idle collapse/expand worked.
- Scrolling ~107 rows top to bottom: no blank regions or jumps in any snapshot.
- Opening three sessions in quick succession: the last click won; window title, selected row and transcript agreed, no stale transcript after settle (~3s per cold open, one host per opened session).
- Trust banner: session moved to Needs You, bell badge 1; "Not now" cleared both.
- Next Unread / Previous Unread cycle through unread rows and open them.
- Search: title and content words return grouped results with highlighted snippets; no-match and 1-character queries behave; the clear (x) button works; reopening restores the last query; clicking a result opens it at the matching turn.
- Peek (`{"cmd":"peek"}`) shows a preview of the most recent unopened session and `dismiss` closes it without changing selection.
- Double-click on a row just opens it (no rename).
- New Conversation opens a blank "New session" row straight in the selected session's project, no picker; the project chip in the composer opens the picker, which filters as you type and completes paths with Tab.
- Archived sheet lists archived sessions with Restore; Restore moved one back and the footer count dropped 2 -> 1.
- Toolbar sidebar toggle switches auto-hide on (sidebar slides away, pane takes the full width).

## Covered
- Row layout, hover, selection, truncation, UUID project label, untitled rows, "New session" row, section headers and counts, full-list scroll.
- Group modes x sort modes via `sidebar` raw command and View > Sort Sessions by Status; ordering vs session.json.
- Search: title/content/no-match/1-char, clear, reopen memory, open result, panel overlay.
- Widths (min, 200, 250, 400, max), reset, auto_hide on/off, toolbar toggle.
- Open, rapid multi-open, double-click, peek, Next/Previous Unread, Archived sheet and Restore, New Conversation, project picker filter and Tab completion, Conductor entry.
- Trust banner -> Needs You -> Not now; bell popover.

## Not driven
- Tooltips (not rendered in snapshots), so truncation tooltips are judged from source.
- Search keyboard navigation (up/down/enter/escape, ctrl+n): handled by an `NSEvent` local monitor that synthetic `window.sendEvent` keys bypass in a background app; arrows and enter had no effect.
- "This Project / All Projects" segmented control in search.
- Auto-hide reveal: `revealed:true` is reset at once because the window is not key (`windowDidResignKey`), so the revealed overlay was never seen. Whether the toolbar toggle turns auto-hide back off from the same spot is unclear (a second click at the same point did not; a click further right did).
- Window > Mark as Unread / Mark as Read: disabled unless the window is key.
- Right-click row menu, the sort/filter pop-up menu next to "Sessions" (Unread Only toggle), and "Done" in the Archived sheet (SwiftUI button; `press` could not find it, escape closed the sheet).
- Archiving a row (hover archive button) and pinning: not clicked, to avoid changing copied real sessions beyond the one Restore.
- Project picker Pin and Browse… (opens an NSOpenPanel).
- Sidebar divider drag, folder reordering in Projects grouping, fork tree rows.
