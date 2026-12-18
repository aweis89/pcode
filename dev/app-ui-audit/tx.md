# Main window audit (instance `tx`): transcript and composer

Test app: Debug build, 1200x800, window in the background (never key), 108 replayed
session copies. Timings are from the debug socket (`dump` round-trip time = how long the
main thread was blocked), so they are upper bounds for a Release build.

## Findings

### Switching back to an already-open large session freezes the UI for ~5 s  [severity: high] [fixed 43417c99]
- Where: sessions 33bc883d (35 MB, "Benchmarking pcode app resource usage") and a4eb0b04
  (32 MB, "Redesigning /browser and attachment workflows"). Open both once, then click
  one sidebar row, then the other, back and forth.
- Seen: the click itself returns in 0.7-0.9 s and the transcript shows, then 1.5-3 s later
  the main thread blocks for 4.5-5.4 s (5 of 5 switches: 4.61, 4.74, 5.35, 4.54, 5.12 s).
  Nothing visible changes when it ends. The first cold open of the same sessions was
  cheaper (0.6-2.6 s stall) than every later warm switch.
- Expected: a warm switch to a transcript that is already drawn should not block at all.
- Evidence: tmp/ui-audit/shots/tx-1.png, `sample` call graph in tmp/ui-audit/shots/tx-1-sample.txt
  (1390 of 1406 main-thread samples in one frame).
- Likely source: `PCodeHostEvent.history(_:covers:)` (PCodeHostClient.swift:221), called on
  the main queue from the host welcome handler in
  `PCodeLiveTranscriptController.connectToHost` (PCodeLiveTranscriptPane.swift:628). It
  compares every event of the shown history with the welcome history element by element
  (`__derived_enum_equals` -> `_stringCompareSlow`), i.e. megabytes of string compares per
  reattach, just to conclude "nothing changed".

### "Jump to bottom" pill sits on top of answer text  [severity: low] [confirmed]
- Where: any long session scrolled up (33bc883d, a4eb0b04).
- Seen: the pill floats over the last visible lines and hides the words under it
  ("expecting you t[Jump to bottom]mands"); table rows under it are unreadable too.
- Expected: the pill clear of the text (bottom inset / fade), or lighter-weight.
- Evidence: tmp/ui-audit/shots/tx-2.png
- Likely source: `PCodeTranscriptScrollView.layoutJumpToBottomButton`

### Session interrupted mid-turn shows as "Running" with a ticking timer and no interrupted marker  [severity: medium] [fixed 5cf4697f]
- Where: f9922b86 ("PR status and approvals in pcode", `status: running` in session.json, host
  gone). Open it; seen on two separate opens.
- Seen: the sidebar files it under "Running 1" with "3m elapsed" counting up from the moment
  it was opened, while its host reports `state: idle`. The transcript just stops after the
  last tool row ("read /tmp/…/pr-sheet-c.png"): no "interrupted"/"turn did not finish" row,
  no spinner, and the composer looks idle with the plan strip still at "Plan 7/9".
- Expected: a turn whose host died is shown as interrupted (row in the transcript, sidebar
  state not "Running"), with the elapsed time not restarting on open.
- Evidence: tmp/ui-audit/shots/tx-3.png
- Likely source: sidebar status from session.json `status` rather than the live host state.

### One open of f9922b86 stalled the debug socket for ~3 minutes  [severity: high] [unverified]
- Where: first open of f9922b86 by clicking its sidebar row right after viewing a3def877.
- Seen: `opn.py` (click + 10 dumps) then `pos`, `dump`, `snap`, click, `snap` took 3m00s in
  total instead of ~10 s; the app was responsive again afterwards. Two later opens of the
  same session blocked for at most 3.8 s. Not reproduced, cause unknown (could be host
  startup in the real workspace).

### Scrolling up from the bottom snaps back to the bottom when rows above re-measure  [severity: medium] [fixed 283f5e9d]
- Where: freshly opened long sessions, at the bottom (1d190f1d, 0e2b07ea, 9e2a35e8, 6d74fdfe).
  Scroll to the bottom, wait 2 s, send one large wheel-up (`g scroll 700 350 --dy 700`).
- Seen: the view moves up ~7000 pt (doc origin -45580 -> -38467), then within 0.5 s it is
  back at the bottom (-45217 with height 45879) as the document height is corrected
  (46242 -> 45910 -> 45879). The second wheel-up sticks. In the sweeps the same thing showed
  as two identical consecutive frames (9e2a35e8, 6d74fdfe) or a 325 pt move for a 7000 pt
  scroll (0e2b07ea). Once the rows above are measured it no longer happens (trials 2, 3).
- Expected: a user scroll leaves "pinned to bottom" for good; later height corrections
  above the viewport keep the visible content anchored.
- Caveat: the harness sends one phase-less line-wheel event; a trackpad gesture sends many,
  so the real-world symptom may be a short tug back rather than a full snap.
- Evidence: positions above; tmp/ui-audit/shots/tx-4.png (top-left frame is the related
  blank frame below).
- Likely source: `stickyBottom.mode == .pinnedToBottom` handling in
  PCodeTranscriptView.swift (~4352, 5135, 5183) / `PCodeTranscriptLayout.swift` Mode.

### Transcript drew fully blank after the first scroll up in a just-opened session  [severity: medium] [unverified]
- Where: 5d5089af ("Record macOS coding harness showcase"), ~8 s after opening: at bottom,
  one wheel-up of 551 lines, snapshot 0.7 s later.
- Seen: the whole transcript area was empty (only the trust banner drew); the next scroll
  step rendered normally. Not reproduced on the warm session or in 8 later sessions
  (checked each sweep frame's pixel std-dev).
- Evidence: tmp/ui-audit/shots/tx-4.png (top-left frame)

### Estimated document height is 3-10% too tall, so the scroller drifts while scrolling  [severity: low] [confirmed]
- Where: every long session. Height at open vs after one pass to the top: 6b640bf7
  221249 -> 211783, 33bc883d 103545 -> 95719, 356ed111 47924 -> 43434, dfebed66 49831 -> 45652.
- Seen: the document shrinks by hundreds of points per screenful as rows are measured, so
  the scroller thumb position and "how far up am I" keep shifting; estimates are always
  too tall, never too short.
- Expected: estimates centred on the real heights (or measured off the main thread).
- Likely source: row height estimation in PCodeTranscriptLayout.swift.

### Thinking toggle toast is drawn on top of the "Jump to bottom" pill  [severity: low] [confirmed]
- Where: any session scrolled up; click "Thinking" above the composer (feeb4cc5).
- Seen: the "Thinking: off." / "Thinking: on." toast appears in the same spot as the pill and
  the two overlap, both half unreadable (both toggles).
- Expected: one of them moves or hides while the other shows.
- Evidence: tmp/ui-audit/shots/tx-5.png (frames 2 and 3)

### Thinking on hides the assistant's interim notes that Thinking off shows  [severity: medium] [fixed 283f5e9d]
- Where: feeb4cc5 ("Designing Native Swift Tree View"), ~1500 pt above the bottom.
- Seen: with Thinking on, the stretch reads thinking paragraph, "6 shells · 3 notes",
  thinking paragraph, "update steps". With Thinking off the same stretch shows "4 shells",
  then the prose notes "Merged into master (be11c706) and pushed…", "make app succeeded…",
  "CI run 45911905450 … still in progress", then "2 tools · 1 shell · 1 update steps". So
  turning thinking ON folds real assistant messages into a "3 notes" group and replaces them
  with the model's thinking summaries; the toggle changes more than thinking visibility.
  Toggling back restores the first layout (frame 3 == frame 1).
- Expected: notes visible in both modes (or a toggle name that says what it does).
- Evidence: tmp/ui-audit/shots/tx-5.png
- Likely source: grouping in `commitSettledBlocks` / `showThinking` handling, PCodeTranscriptView.swift.

### Group label wording: "1 update steps", bare "update steps", "1 plan update"  [severity: low] [confirmed]
- Where: feeb4cc5 (same shot), 6adfc04c/969e6e60 summaries.
- Seen: the same event is labelled "1 update steps" (wrong plural), "update steps" as a bare
  row with no chevron or count, and "1 plan update" / "2 plan updates" in other sessions.
- Evidence: tmp/ui-audit/shots/tx-5.png, tmp/ui-audit/shots/tx-7.png

### Expanded edit diff is wider than its tool group, expanded shell output is not  [severity: low] [confirmed]
- Where: 1d190f1d, expand "2 tools · 1 edit · 1 shell", then both rows.
- Seen: the group header and the shell block end at x=1100; the diff block runs on to
  x=1165, past the group's frame. Long diff lines are cut at the right edge with no
  scroller or fade to show there is more (horizontal scroll not drivable here). The shell
  block's footer says "Collapse (2 lines)" while 5 lines are shown, the diff's says
  "Collapse (14 lines)" for 14 shown.
- Evidence: tmp/ui-audit/shots/tx-6.png

### Code font ligatures rewrite operators in diffs and code (`!=` drawn as `≠`)  [severity: low] [confirmed]
- Where: same diff (two lines: `current.get(k) != v`, `current.get(k) != {…`).
- Seen: `!=` renders as a single `≠` glyph in the default config.
- Expected: no programming ligatures in diffs by default (the glyph is not what is in the file).
- Evidence: tmp/ui-audit/shots/tx-6.png

### Inline code in table cells has no pill background  [severity: low] [confirmed]
- Where: f4392518 final answer table (`current`, `previous`, `<commit>-<recipe>`), vs the
  paragraphs above/below where inline code has a filled pill.
- Evidence: tmp/ui-audit/shots/tx-7.png

### API error rows truncate the URL they tell you to visit  [severity: low] [confirmed]
- Where: 2b477faf (status failed), three "HTTP 403 … Enable it by visiting
  console.developers.google.com/apis/api/a… then retry" rows.
- Seen: the link text is elided mid-path in an otherwise fully wrapped message, although
  there is room; the error text is also a size smaller than body text.
- Evidence: tmp/ui-audit/shots/tx-8.png (left frame)

### Inspector overlay covers the composer's controls and the trust banner buttons when the detail area is narrow  [severity: medium] [fixed 283f5e9d]
- Where: feeb4cc5, sidebar widened to 500 (`g raw '{"cmd":"sidebar","width":520}'`) at a
  1200 pt window, inspector open (toolbar button at 1122,16). Same as a ~950 pt window with
  the default sidebar.
- Seen: the inspector stops being a split column and floats over the right half of the
  pane. It hides the composer's "Full access", "steering" and send button, the Side and
  Thinking toggles, the "Trust" / "Not now" buttons of the trust banner, the right half of
  the "Jump to bottom" pill, and the right half of every transcript line (the transcript
  does not reflow under it). With the sidebar at 250 it is a proper column and the
  transcript reflows cleanly to 538 pt.
- Expected: the overlay stops above the composer/banner (or the composer stays on top), so
  the session can still be answered while the inspector is open.
- Evidence: tmp/ui-audit/shots/tx-9.png
- Likely source: inspector overlay layout in PCodeWorkspaceView (overlay vs split threshold).

### "Waiting for trust" timer in the status line does not tick  [severity: low] [confirmed, background window]
- Where: feeb4cc5 with the trust banner showing.
- Seen: "Waiting for trust 9m 31s" in four snapshots taken over ~3 minutes, including two
  20 s apart, while the sidebar row for the same session kept counting ("9m elapsed" and up).
- Caveat: the test window is never key/frontmost; a timer that pauses for covered windows
  would look the same. `snap` wakes drawing, and the sidebar label did advance.
- Evidence: tmp/ui-audit/shots/tx-10.png (two captures 20 s apart)

### Sending a tall multi-line prompt lags composer shrink, blanks the transcript, and leaves "Jump to bottom" stuck on a 1-turn view  [severity: medium] [fixed 283f5e9d]
- Where: fresh new session in `/tmp/pcode-audit/tx/proj` (reproduced twice in two separate new sessions). Enter 16-17 lines with Shift+Enter so the composer hits max height (273.5 pt), then press Enter while recording (`g record --seconds 3`).
- Seen: (1) After Enter clears the draft, the empty composer stays at max height (273.5 pt) for ~0.5-1.0 s until after the reply arrives. (2) During that window the transcript area goes completely blank for 1-2 frames with `↓ Jump to bottom` floating in empty space. (3) Once the composer finally shrinks back to 44 pt, the entire 1-turn conversation fits inside the viewport with ~120 pt of spare space (`PCodeTranscriptDocumentView` height 630 == scroll view height 630, zero overflow), yet `↓ Jump to bottom` remains stuck visible indefinitely.
- Expected: the composer collapses immediately on submit, the transcript never goes blank, and `Jump to bottom` hides whenever `distanceFromBottom <= 0` (content fits in the viewport).
- Evidence: tmp/ui-audit/shots/tx-11.png (8-frame recording sheet), tmp/ui-audit/shots/tx-12.png (settled view with stuck pill)
- Likely source: `PCodeStickyBottomState.showsJumpToBottom` (PCodeTranscriptLayout.swift:462) returns `true` whenever `hasUnread && showsJumpToBottomWhenUnread` without checking `distanceFromBottom > 0`; composer height update on submit in `PCodeComposerSession` / `PCodeComposerEditorView`.

### Scrolled multi-line composer clips text flush against the top focus ring  [severity: low] [confirmed]
- Where: composer in `proj` once the draft exceeds max height (~13+ lines, `PCodeComposerEditorView` height 273.5 pt, scrolled down to the cursor). Reproduced in both tall-prompt sessions.
- Seen: the top visible line sits flush against the blue focus border with near-zero top inset, and descenders of the scrolled-off line above peek through right below the border (unlike short drafts, which have 12 pt top padding).
- Expected: a fixed top inset on the scroll view/container so scrolled text keeps breathing room below the border and never shows clipped descenders from the line above.
- Evidence: tmp/ui-audit/shots/tx-13.png
- Likely source: `PCodeComposerEditorView.init` (PCodeComposerTextView.swift:536) puts `verticalInset = 12` on `textView.textContainerInset` (which scrolls out of view) instead of the enclosing container/scroll insets.

### `@` file completion popup tail-truncates long paths in a narrow box  [severity: low] [confirmed]
- Where: composer in `proj` with `src/deep/a_very_long_file_name_for_completion_popup_width_testing_purposes.txt`. Type `@` or `@deep` (reproduced with both unfiltered and filtered list).
- Seen: the popup stays ~360 pt wide even though >700 pt is free to the right, and tail-truncates the path to `src/deep/a_very_long_file_name_for_completion_popup...`, hiding the filename suffix/extension that distinguishes sibling files. `/` command descriptions similarly clip with `...` on `/team` and `/trust`.
- Expected: wider popup up to composer width and/or middle-truncation on file paths so the filename and extension stay readable.
- Evidence: tmp/ui-audit/shots/tx-14.png
- Likely source: `PCodeComposerView.swift` completion card width/truncation (~1395-1483).

### Local UI preview copy recommends terminal-only commands and CLI flags in Pcode.app  [severity: low] [confirmed]
- Where: throwaway `proj` session with no model configured; send any prompt, then run `/theme-preview`, `/theme`, and `/status`.
- Seen: every preview reply tells the user `Try /theme-preview for a sample coding response, /theme light to change the palette`, yet running either `/theme-preview` or `/theme` is rejected by a toast saying `Pcode.app follows macOS appearance and its Ghostty theme; /theme-preview styles the terminal editor only.` Neither command appears in `/` completion. `/status` likewise says `Start with -m PROVIDER:MODEL for a real agent.` instead of mentioning `/model` or `⌘L`, and the `/status` sheet sits at a fixed 640x480 with ~350 pt of empty space below 4 rows.
- Expected: app-appropriate preview copy (e.g. pointing to `/model` or `⌘L`) and no recommendations for commands the app explicitly blocks.
- Evidence: tmp/ui-audit/shots/tx-15.png
- Likely source: `src/pcode/runtime.py:297`, `src/pcode/controller.py:5695`, and `PCodeNativeCommands.swift:220-221`.

### Command Palette duplicates worktree names in session subtitles  [severity: low] [confirmed]
- Where: `View > Command Palette…` (also confirmed after filtering by `inspector`).
- Seen: every worktree session's subtitle repeats the worktree directory name twice and drops the relative time (`pcode-d2a8557e · pcode-d2a8557e`, `pcode-7243366d · pcode-7243366d`), whereas non-worktree sessions show `project · age` (`pcode · 1h`, `async-coder · 4h`).
- Expected: show `project · worktree` (without duplicating when equal) or `worktree · relativeTime`.
- Evidence: tmp/ui-audit/shots/tx-16.png
- Likely source: `PCodeCommandPalette.swift:483` (`detail: info.worktreeName ?? Self.relativeTime(...)`) joined with `session.project` at `PCodeCommandPalette.swift:756`, where `session.project` is already the worktree basename.

### Plan Usage popover wraps "Expand bar" onto two lines and ignores Escape  [severity: low] [confirmed]
- Where: click the `Session 100% used · 4m left` chip in the top-right title bar (`995, 16`), then press Escape.
- Seen: the bottom-right `Expand bar` pill button wraps awkwardly onto two lines (`Expand` / `bar`) next to `⇧⌘U`. Pressing Escape does not dismiss the Plan Usage overlay (clicking its `×` button does).
- Expected: `Expand bar` stays on a single line (`fixedSize`) and Escape closes the overlay.
- Evidence: tmp/ui-audit/shots/tx-17.png
- Likely source: `PCodeUsagePopover.swift:635`.

### Adjacent empty-session pills above the composer use mismatched chevrons and weights  [severity: low] [confirmed]
- Where: empty new session in `proj` (before first prompt).
- Seen: `proj v` (dim secondary text, downward chevron) sits immediately next to `Project Default ^` (brighter bold text, upward chevron).
- Expected: consistent text weight, tone, and chevron direction for sibling pills in the same bar.

### Window sizes
- Narrow transcript (538 pt, inspector as a column) and wide (1184 pt, sidebar auto-hidden):
  text reflows, the column stays centred with a max width, tool rows elide with "…", no
  clipping or overlap seen. The window itself could not be resized (see Not driven).

## Covered
- **Replayed real sessions (20+ opened across every requested category):**
  - Three largest: `6b640bf7` (45 MB), `33bc883d` (35 MB), `a4eb0b04` (32 MB) — cold open timings, warm switch timings + `sample` profile, full top-to-bottom scroll sweeps, disclosure expand/collapse.
  - Workers: `a3def877` ("Improve browser extensions…"), `Pcode Project Queues product review`.
  - Turn & session states: `turn_failed`, `turn_cancelled`, `tree_selected`, `compaction_checkpoint`/`auto_compacted`, `steering` (`5d5089af`), `side_kept`, `PlanUpdated` (`f9922b86` with "Plan 7/9" strip + stale `status: running`), `EditCompleted` diffs (`1d190f1d`), `JobFinished` (`0e2b07ea`), `images`, `tables` (`f4392518`, `Analyze high-churn PRs`), `binary` (`1d190f1d`), plus `status: failed` (`2b477faf`), `status: cancelled`, and `status: new`.
  - Transcript elements checked: headings, nested lists, wide tables, code blocks, inline code, links, long user prompts, error/failure rows, grouped tool/read/shell/edit disclosures, plan strip, status line, title-bar chips, and Side / Thinking toggles.
- **Window & layout variants:** inspector split column (538 pt transcript), inspector overlay over narrow detail area (sidebar widened to 500 pt), wide transcript (1184 pt with sidebar auto-hidden), and combined inspector + bottom terminal drawer.
- **Composer & editor (fresh throwaway `/tmp/pcode-audit/tx/proj`):**
  - Empty state, placeholder hide/restore, long single-line wrap, Shift+Enter multi-line growth and max height (273.5 pt), Up/Down history recall (restored full 17-line draft and cleanly cleared back to 44 pt on Down).
  - `/` slash completion (open, filter, Down highlight, Escape) and commands `/help`, `/status`, `/model`, `/theme`, `/theme-preview`, `/tree` — sheets captured via `-w 0` and focus verified returning to `PCodeComposerTextView` on Escape.
  - `@` file completion (unfiltered, filtered `@deep`, Tab-without-Down completion of `./notes.md`, long filename insertion).
  - `⌘L` model picker sheet (search field focus, Escape returns focus to composer).
  - `proj` project picker pill, `Full access` floating panel (`Sandbox this session` / `Default for new sessions`), `steering` -> `queue (once)` -> `interrupt (once)` -> `steering` cycle, `Side` pane open/focus (`PCodeBtwInputTextView`)/Escape back to composer.
  - Streaming preview replies (`g record` on both tall and normal prompts — no flicker/upward answer jump on normal single-line prompts; 3+ consecutive prompts sent).
- **Main-pane chrome & focus:** title bar chips and all 4 top-right toolbar buttons (Plan Usage overlay, terminal drawer toggle + focus restore on close, inspector toggle, notifications popover), `View > Command Palette…` (open, filter, Down navigation, Escape focus restore).

## Not driven
- **Window resizing:** `Window > Zoom` returned `ok: false` and the debug socket has no window resize command; narrow/wide widths were tested by changing sidebar width (`500` / auto-hidden) and opening the inspector column instead.
- **AppKit tracking-loop controls:** `Project Default ^` (`SwiftUIPopupButton`), the split-pane toolbar button (`SwiftUIPopupButton`), right-click context menus, horizontal diff scrolling, and clicking `PCodeJumpToBottomButton` (synthetic clicks do not run AppKit tracking loops).
- **Mid-turn queueing and Escape cancellation on a live slow turn:** canned local preview replies finish in ~200-300 ms, so Escape sent 350 ms after Enter landed after turn completion; `queue (once)` / `interrupt (once)` toggle UI was exercised, and queued second prompts ran sequentially, but an in-flight cancel banner/interrupt mid-stream was not triggered in preview mode.
- **Smooth-glide animation & background-window timers:** the test window is never key/frontmost (`covered(not drawing)`), so `CADisplayLink`-driven smooth glide does not tick between snapshots (and `Edit > Select All` is disabled on non-key windows). Any timing/scroll caveat tied to the covered window is called out inline.
- **Clicking `NSPopover`/outside dismissal & `NSTextView` clicks:** synthetic clicks on `NSTextView` hang the app (per brief), and clicking outside a `PCodeFloatingPanel` in a background window does not trigger `windowDidResignKey`.
