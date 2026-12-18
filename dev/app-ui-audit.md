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

Consolidated from the per-area files once each area is done.

## Early observations (to be confirmed by the area passes)

- Opening a copied session starts a host in the session's real workspace and
  can raise "Trust this repository?", which moves it to "Needs You".
- With Thinking on, a long tool-heavy turn renders every thinking title as its
  own bulleted row, so the transcript reads as a long list of gerunds.
- The project picker and sidebar show a conductor profile directory by its raw
  UUID as the project name.
