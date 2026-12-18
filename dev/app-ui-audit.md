# Pcode.app UI audit (Swift workspace)

Running log of an exploratory pass over the Swift app: transcript, composer,
sidebar, browser, board, terminal and settings, driven through the debug socket
(`scripts/gdbg.py`) on an isolated test build with copies of real sessions.

Status legend: `open` (seen, not fixed), `fixed <sha>`, `wontfix`, `unverified`
(seen once or only in a snapshot, needs a second look).

## Method

- Build: `app/scripts/build.sh --out <tmp>/PcodeAudit.app` with its own bundle
  ID, socket and XDG/PCODE state dirs (see `.agents/skills/ui-loop/SKILL.md`).
- Sessions: about 100 real session directories copied into the throwaway
  `PCODE_SESSION_DIR`, chosen for size (up to 45 MB transcripts), worker count
  (up to 43), failed/cancelled turns, tree switches, compaction, steering,
  images, tables, every status, and several projects. Copies only; the real
  session store is never opened by the test app.
- No model configured in the throwaway config, so new prompts get the preview
  model's canned reply and cost nothing.

- One instance per area (`tx` transcript and composer, `sb` sidebar, `bt`
  browser, board, terminal and settings), each with its own bundle ID, socket
  and state dir, so areas don't disturb each other. Per-area notes are written
  as the work goes, in `dev/app-ui-audit/<area>.md`; this file is the
  consolidated list. Evidence snapshots are in `tmp/ui-audit/shots/`
  (untracked, in the main checkout's `tmp`).

## Harness

- `fixed bd6e6e4f` Debug-socket clicks did nothing on SwiftUI content (sidebar
  rows, buttons) while the test app was in the background: the harness called
  `mouseDown` on the hit view, which skips SwiftUI's gesture handling. They now
  go through `NSWindow.sendEvent`. AppKit tracking-loop controls (segmented
  pickers, pop-ups, context menus) still can't be driven.
- `open` The GUI Sandbox (`gui_launch` and friends) would give real clicks on a
  virtual display, but it is off in Settings > Agents > GUI Sandbox, and it
  can't pass environment variables, so an isolated launch needs a wrapper
  script as the executable.
- `open` Session hosts outlive a killed test app, including the `--spare` one.
  Clean up by the worktree's `.venv` python path, never a broad pattern.

## Findings

55 in total. All are fixed or closed except the two `unverified` items (#5,
#20), which never reproduced. Full detail (steps, evidence file, likely source) is in
the per-area file named in brackets. Timings come from a Debug build.

### High

1. `fixed 43417c99` [tx] Switching back to an already-open 32-35 MB session blocks the main
   thread for about 5 s, 5 of 5 tries. `PCodeHostEvent.history(_:covers:)`
   (`PCodeHostClient.swift:212`) compares the whole shown history with the
   host's welcome history on the main queue.
2. `fixed 08b4ab21` [bt] A navigation that fails before loading (unknown host) shows no error
   page, wipes the typed URL and returns to the blank "Where to?" screen
   (`PCodeBrowserTab+NavigationDelegate.swift`, `didFailProvisionalNavigation`).
3. `fixed 08b4ab21` [bt] Every plain `http://` site other than localhost is blocked by App
   Transport Security (no `NSAppTransportSecurity` entry in `Info.plist`) and
   fails the same silent way.
4. `fixed 22e8f32b` [bt] A board task whose session host dies at start stays in Running with a
   spinner, while the sidebar shows the same session red under Needs You.
5. [tx] `unverified` One open of a session stalled the debug socket for about
   3 minutes; later opens took under 4 s.

### Medium

6. `fixed 283f5e9d` [tx] Scrolling up from the bottom of a freshly opened long session snaps
   back to the bottom within about 0.5 s as rows above re-measure.
7. `fixed 283f5e9d` [tx] Sending a tall multi-line prompt leaves the empty composer tall for up
   to 1 s, blanks the transcript for a frame or two, and leaves "Jump to
   bottom" stuck on a one-turn session with nothing to scroll.
8. `fixed 283f5e9d` [tx] The inspector covers the composer's right-hand controls, the Side and
   Thinking toggles and the trust banner buttons when the detail pane is narrow.
9. `fixed 5cf4697f` [tx, sb] A session interrupted mid-turn (saved as `running`, host gone)
   shows as Running with a ticking timer and no interrupted row.
10. `fixed 283f5e9d` [tx] Turning Thinking on folds the assistant's interim notes into an
    "N notes" group, so it hides text that Thinking off shows.
11. `fixed 5cf4697f` [sb] Opening an old session and answering "Not now" to the trust banner
    marks it Unread and resets its age to "now", so it sorts above sessions
    that really are recent. Open rows read "now" for as long as they stay open.
12. `fixed 5cf4697f` [sb] Failed sessions are flagged inconsistently: one sits in Needs You with
    a red dot, three look the same as completed ones in Idle. Possibly an
    intended rule (age, zero turns) with no visual cue.
13. `fixed 5cf4697f` [sb] Truncated row titles have no tooltip (source only; snapshots don't
    render tooltips). About half the rows are cut at the default width.
14. `fixed 5cf4697f` [sb] Conductor-profile sessions show a raw UUID as the project, in the
    row, the Projects group header and the project picker.
15. `fixed 08b4ab21` [bt] The browser sidebar's `+` leaves focus on the window, not the address
    bar. File > New Browser Window does focus it.
16. `fixed 08b4ab21` [bt] The PDF toolbar's Find placeholder is nearly invisible over a white
    page (`PCodeBrowserPDF.swift`).
17. `fixed 22e8f32b` [bt] The New Task model pill is capped at 150pt and shows "Default mo..."
    beside empty space (`PCodeTaskSheets.swift:128`).
18. `fixed dd8d5601` [bt] The bottom-docked terminal drawer has no header: no directory, close
    or undock control.
19. `fixed dd8d5601` [bt] The side-split terminal has no close button, View > Split with
    Terminal disables itself once open, and View > Show Terminal does nothing.
20. [tx] `unverified` A transcript drew fully blank after the first scroll up
    in a just-opened session.

### Low

All Low items below are `fixed` unless marked otherwise.

Transcript and composer [tx] (`fixed 44b137f0`, `711327dc`, `560598fa`,
`8471a72b`): "Jump to bottom" sits on answer text and under
the Thinking toast; estimated document height runs 3-10% tall so the scroller
drifts; an expanded diff is wider than its tool group; code ligatures draw `!=`
as `≠`; "1 update steps"; inline code in table cells has no pill; API error
rows truncate the URL they point to; the "Waiting for trust" timer doesn't
tick in a background window; a scrolled composer clips text against the focus
ring; `@` completion tail-truncates long paths in a narrow box; the preview
reply recommends terminal-only commands and CLI flags; the command palette
repeats the worktree name in session subtitles; the Plan Usage popover wraps
"Expand bar" and ignores Escape; the two pills above an empty composer use
different chevrons and weights.

Sidebar [sb] (`fixed d30c6e98`, `7a07f11f`): runs of identical "Untitled session" rows, and same-title rows
that can't be told apart; scroll offset survives a group-mode switch so the
selected row ends up off screen; "Sort Sessions by Status" is disabled outside
Projects grouping with no hint; the notification card names a session by
worktree and id, not title; the search panel cuts transcript lines mid-word
and hides the composer's controls (the overlay is intended when there's no room
to push the session; only its dimming was strengthened, and snippets already
break at words). `unverified`, closed as by design: Conductor's unread count
counts unread rows in every section (it matches Unread Only); a 0-turn open
session has no age because it never answered.

Browser [bt] (`fixed 154f1b94`, `49d61e15`): dark favicons vanish in the dark sidebar and History; PDF tabs
are titled by host, not file name; the standalone and main browser toolbars
differ in Reload placement.

Board [bt] (`fixed 154f1b94`, `49d61e15`; the Task Detail pill in
`560598fa`): inline code pill clipped on the right in Task Detail; card
previews show raw Markdown; filtered-out empty columns show the empty-lane
hint.

Terminal [bt] (`fixed 154f1b94`, `49d61e15`): no left or bottom padding, and
the drag handle overlaps row 0; `top` fails with "Error opening terminal:
xterm-ghostty" (setuid drops the bundle's `TERMINFO`; macOS setuid binaries
read only `/usr/share/terminfo`, so Ghostty patch 0013 wraps `top` in the shell
integration with `TERM=xterm-256color`).

Settings [bt] (`fixed 154f1b94`, `49d61e15`): reset sections differ in wording and layout between tabs;
Agents and Profiles repeat the section header on their first row; combo-box
chevrons sit outside the border; disabled toggles look enabled.

## Not covered

The test app runs in the background so the user keeps focus, which rules out
anything gated on a key window or an AppKit tracking loop:

- Segmented pickers, pop-up and context menus, Settings toggles and pickers
  (so live-apply and persistence of settings were not checked), sheet buttons
  in Task Detail.
- Search keyboard navigation and the This Project / All Projects switch,
  sidebar auto-hide reveal, Mark as Unread.
- Font size and Terminal Read-only menu items, ⌘F, ⌘L, zoom.
- True window resize, tab and card drag reordering, `window.open` popups,
  mid-turn cancel (the preview reply finishes too fast), real model turns.

A second pass with the GUI Sandbox on (real clicks on a virtual display), or
with the test app allowed in front, would reach most of these.
