# Performance Issues Log

Ongoing log of measured `pcode` and `Pcode.app` performance bottlenecks. Move items from **Ongoing** to **Fixed** as they land on `master`, recording the commit SHA and before/after notes.

## Baseline Snapshot (2026-12-18)

Measured on macOS arm64 (36 GB RAM, 11 logical CPUs) during active multi-session use:

- **`Pcode.app` (PID 71245, 32m uptime):** 1.24 GB RSS (476–514 MB physical footprint, 780 MB peak), 3m24s CPU (~10% avg), 1.67M live heap objects (315 MB dirty `DefaultMallocZone`, 33% fragmentation), 24.4 MB SwiftUI `AttributeGraph` (291k allocs), 85 MB `owned unmapped (graphics)`, plus a 333 MB RSS `com.apple.WebKit.WebContent` helper spawned at launch.
- **`pcode.host` (4 Python processes):** 932 MB RSS total (`cb4e5499` grew 373 -> 468 MB RSS / 433 MB dirty with 1m05s main-thread CPU in 48m; two other hosts at 231–277 MB vs 25 MB spare).
- **Provider subprocesses:** 3 concurrent bundled `claude` processes under `cb4e5499` totaling 1.18 GB RSS (480 + 373 + 324 MB), plus `agy` at 253 MB.
- **Background build bursts:** A single agent `make app-test` job (`xcodebuild -jobs 4`, 4x `swift-frontend` at 92–98% CPU + 768 MB `SWBBuildService`) pushed load 3.3 -> 7.4, disk writes to 247 MB/s, compressor 3.5 -> 5.0 GB, and swap 0 -> 992 MB.
- **State directory:** `~/.local/state/pcode` at 11 GB (10 GB across 12,257 entries under `sessions/`, including a 152 MB history index and several 50–154 MB `steps.sqlite3` files).
- **Other processes during baseline:** `colorsync.displayservices` + `colorsyncd` burning ~100% of one core (18h+ CPU time); Microsoft Edge at 6.6 GB RSS / 126m CPU across 33 processes.

---

## Ongoing

- [ ] **Trace ColorSync CPU after sandbox use (#11).** `colorsync.displayservices` and `colorsyncd` together used about one core initially and still used ~99.5% of one core after the sandbox display expired. The count of historical Pcode GUI Sandbox ICC profiles stayed at 398. Neither the display nor the profiles are a proven cause.
- [ ] **Paced host CPU (#5–6), remainder.** A watched session still handles every delta: pcode's own code is under 10% of a host's profile, and most of the rest is Pydantic AI's stream layers, anyio cancel scopes and locks, and asyncio hops (~7 loop iterations per chunk). Unwatched sessions merge deltas (#18). Further gains need upstream changes.
- [ ] **Reduce steady-state host memory (#9–10).** Five warmed native hosts still occupied about 690 MiB with or without extra saved sessions. Profile retained objects after a turn separately from import and replay peaks. Don't switch the sidebar back to lazy stacks without checking sizing and scroll restoration.
- [ ] **Measure actual discharge.** Repeat the same workload unplugged with fixed brightness, monitor configuration and provider activity. The [five-session benchmarks](profiling.md#native-composer-offline-macos) measure processes, not battery life.

---

## Fixed

- [x] **#19 Cut the app's background helpers**
  - **Problem:** With many settled sessions, most of Pcode's own CPU was in processes that live too briefly for `ps` or `top` to show. One `--session-work` probe of 12 sessions ran 988 `git` processes, two per session commit, and any session with an unverified or blocked result was probed again every minute. Endpoint security scans each launch on top. `--usage-json claude` made the Claude CLI reread a week of transcripts for a breakdown pcode discards.
  - **Fix:** Verify all of a session's commits with one `cat-file --batch-check` and one `diff-tree --stdin`, and share facts about a checkout across a probe. Back off unchanged unverified or blocked local results from 1 to 5 minutes; a new turn, a policy change or opening the review checks at once, and reviews and pull requests keep minute checks. Ask the CLI for limits with a `get_usage` control request that skips the scan, falling back to `/usage`.
  - **Measurement:** Same 12 real sessions: 14.8 -> 3.1 CPU seconds, 21 -> 3.7 s elapsed, 988 -> 160 `git` launches. The old probe also hit its own 15 s limit on a session with hundreds of commits and reported it blocked. Claude usage poll: about 7.7 -> 1.4 CPU seconds.
  - **Finding it again:** sum user and system time of the helper itself (`/usr/bin/time -p`), which includes its children.

- [x] **#18 Merge streamed deltas while nobody watches a session** (`fced9906`, `ed2ec49c`; app `5b0e1193`)
  - **Fix:** Pcode.app tells each host whether any view of its session is on screen (`viewing`). While none is, or no terminal is attached, the host joins adjacent text and thinking deltas of one part and passes them on at most every 0.5 s (`pcode/stream_coalesce.py`), below every agent layer, so the translator, journal and app all see fewer events. Terminals that never report count as watching. Also shares copy-button symbol images, which a visible profile showed new rows looking up per button.
  - **Scope:** Order and content are unchanged; anything other than a mergeable delta flushes what is held. A stream that pauses mid-part shows its last 0.5 s when the model sends more. Text held when a turn is cancelled is in the saved response but not the live transcript until reload.
  - **Measurement:** Native five hosts, offline benchmark, 12 s, interleaved with the same host code and an app build without `viewing`. Occluded Results, all reasoning: hosts 6.27/7.48/6.26% → 3.30/3.24/2.81%, app 0.40–0.73% → 0.07%; kernel energy estimate for the hosts 143–174 → 56–69 mW. Occluded, all writing (no paired baseline): hosts 3.10–3.36%, app 0.63–0.68%. Visible Results with only the selected session writing was unchanged (combined ~3.4% for both builds), so a watched stream is unaffected. One host, no app, 300 paced chunks: 0.20 → 0.13 CPU-s and 500 → 330 mJ per turn. Absolute host CPU varied between hours (the same old build measured 16–20% earlier), so compare only interleaved runs.
  - **Visible, one session watched:** interleaved, 15 s, Results on the sandbox screen. All five writing: hosts 12.1/19.9% → 6.1/9.4/6.3%, app 2.8–4.6% → 2.6–4.2%; a later run measured hosts 4.0–5.5% with the app at 1.7–2.6%. Per-host `ps` showed only the selected host unmerged (~2% of a core against ~0.75% for each of the others), which now mostly comes from the scripted model's own 30 wakeups/s. Five waiting: hosts ~0.1%, app 1.7–2.1% (old) vs 0.9–2.7% (new), ~1.9% combined median for both. In the app profile, main-thread work was ~1% of samples, led by the watched transcript's delta handling. New rows' `NSButton` creation and the spinner were each under 0.15% of a core, so they're left alone. The <5% goal for visible all-streaming is still missed. In this benchmark the hosts alone set a floor of ~5% (four merged at ~0.75% plus the watched one at ~2%), most of it the scripted model's pacing, so the miss is limited by the harness, not a regression. Checking it against real providers would be a separate item.
  - **Verification:** `tests/test_stream_coalesce.py`, `tests/test_session_host.py`, `ComposerTests`, `TranscriptTests/actionButtonsShareSymbolImages()`.

- [x] **#17 Cut per-chunk host work while streaming** (`bd2f5065`)
  - **Fix:** Check the journal's identity by name in the open session directory: `os.stat(name, dir_fd=)` costs ~1 µs on this Mac versus ~20 µs for a full path. Skip upstream's pass-through capability generators in `CombinedCapability.wrap_run_event_stream`, which re-yielded every event ~44 times (`pcode/upstream_patches.py`, guarded by `tests/test_upstream_patches.py`). Poll the host's selector at most once per millisecond while callbacks keep the loop busy, since a `kevent` call costs ~12 µs here (`pcode/event_loop.py`).
  - **Scope:** Each journal record is still written and flushed, a replaced journal is still followed, and every real stream wrapper still runs. While busy, the loop may notice I/O up to 1 ms later; idle wakeups are unchanged.
  - **Measurement:** `dev/host_work_bench.py reasoning 3000` (one real host, unpaced, three runs): 185 → 132 µs CPU per chunk. `session_bench.py stream --sessions 5 --deltas 2000`: 0.65 → 0.30 CPU-s (three runs each). Native five-host occluded Results with the same app build, 12 s, three runs each: reasoning hosts 19.97 → 16.09% (median), writing 23.57 → 18.28%. Paced percentages vary a lot between runs because light bursty work lands on slower cores; per-chunk work is the stable comparison.

- [x] **#5 Reduce host streaming and catch-up work** (`fef7436f`, `b7fb5817`, `f5ecc924`)
  - **Fix:** Announce thinking once per part. Join adjacent delta fragments at a boundary or on late attach, not on every append. Broadcast one encoding to peers receiving the same call. Reuse the journal writer, checking file identity and the actual last byte even after same-size rewrites.
  - **Scope:** Live deltas still go out immediately; each journal record still flushes.
  - **Measurement:** `dev/session_bench.py stream --sessions 5 --deltas 2000`, `5598c272` -> `d9feb8b4`, three-run median: 2.528 -> 0.656 CPU seconds, 20,010 -> 15 catch-up calls, 3,520,590 -> 2,340,590 journal bytes. Interleaved host pipeline, not native rendering or an isolated timing of this fix.

- [x] **#6 Reuse request work across tool steps** (`1cf503ad`, `f5ecc924`)
  - **Fix:** Reuse validated retry checkpoint copies, Claude message lineage and cache fingerprints. Use the CLI adapter's resolved tools for diagnostics and cache schema token counts.
  - **Scope:** Validation still walks history. Changed or unsupported payloads take the copy path; recovery and request resets prevent stale reuse.
  - **Measurement:** `5598c272` → `22d436fe`, three-run median for 100 successive synthetic requests appending one tool call and 2 KiB result each, with 25 unchanged ten-field schemas. Checkpoint, CLI lineage, diagnostics and schema counting together used 182 → 69 ms CPU. Excludes provider, mapping and tool execution time.

- [x] **#7 Skip unchanged watcher and review work** (`c1d2613f`, `0fbedee6`)
  - **Fix:** Share ledger and WAL checks per profile instead of querying SQLite per folder. Check notification directory changes, reuse unchanged host records in app and terminal watchers, and back off review probes when there's no delivery evidence.
  - **Scope:** Collapsed folders and the background Inbox still update. Fallback polls and liveness checks remain.
  - **Measurement:** Same revisions as #5, five idle terminal PTYs, median of three 30 s runs: hosts and clients combined used 1.56% -> 1.09% of one core. Noisy; not a native app or battery discharge measurement.
  - **Board follow-up** (`9cb37d22`): A live app sample caught `refreshSessionWork` formatting every card's Markdown preview during a background check. Only Backlog display and search need those previews. Compile the rules once and stop at the first readable line. In an isolated `swiftc -O` benchmark of `buildColumns` with 100 synthetic Backlog tasks (~1.8 KiB of notes each), background projection took 23.9 → 5.4 ms CPU, or 23.7 → 6.1 ms including access to all previews. Medians of three runs of 20 projections, `2644bf37` → `9cb37d22`. This excludes SwiftUI rendering, disk I/O and the review probe itself.

- [x] **#8 Settle streaming Markdown from the unfinished source** (`4c44e3e0`, `97f7cd8d`, `f2f9c783`; row diff `edcf9cc5`, see #14)
  - **Fix:** Parse complete lines from the unsettled window, keeping the last block open. Space out parses for large open blocks but check new lines for closing fences, including mixed line endings.
  - **Scope:** Reference definitions can keep the whole window open. The final parse still reconciles the full message.

- [x] **#9 Narrow sidebar updates and share session snapshots** (`2c49cc64`, `bbb946f3`)
  - **Fix:** Isolate divider drags and board filtering from workspace-wide updates. Reuse project groups across run-loop turns when inputs match. Share immutable session snapshots across history, sidebar groups and indexes.
  - **Index follow-up** (`347b0d42`): Reuse the immutable snapshot instead of retaining another summary per entry. Build paths only on cache misses. Old and new readers both reused each other's v8 index without re-parsing the session files. In an isolated optimized cache benchmark with 4,096 valid files and one malformed file, a warm scan used 11.8 → 9.8 ms CPU and a one-file change including index rewrite used 35.5 → 29.2 ms. Medians of three runs per revision, 20 warm scans per run, against `9291bb5a`. Path normalization and date parsing were stubbed, so this isn't a cold startup benchmark.
  - **Memory:** Five idle native hosts, occluded Results, flat Status sidebar, three launches per case. Adding 4,096 synthetic saved sessions in one project (metadata only) increased median app footprint from 66.9 to 99.4 MiB (`3302420b`), 66.1 to 85.3 MiB (`9291bb5a`), and 65.9 to 80.1 MiB (`347b0d42`). These are whole builds, not savings attributable to one change. With 4,101 indexed sessions, `heap` showed 17 sidebar rows and a cache dictionary of 5.58 → 3.08 → 0.52 MiB. Both newer builds held exactly 4,101 session objects.
  - **Scope:** Not a full workspace split or a lazy sidebar rewrite. Collection slots still hold references.

- [x] **#10 Keep the editor out of headless hosts and stream observer replay** (`244bda7b`)
  - **Fix:** Separate shared activity state from terminal rendering and completion. Read journal lines up to the settled byte offset instead of loading and splitting the entire file.
  - **Scope:** Replay still collects the selected records in memory. This removes a temporary whole-file allocation, not the cost of the history itself.
  - **Measurement:** `5598c272` → `22d436fe`, three fresh Python processes per revision. Median peak RSS after `import pcode.host` was 82.6 → 49.5 MiB; after replaying 64 MiB of synthetic `TextDelta` lines with 1,024 retained messages, 230 → 51 MiB. These are isolated import and replay peaks, not steady-state savings in a running session.

- [x] **#11 Stop hot-plugging a virtual display per test run and GUI sandbox session** (`397e28e7`, `b47bd6bf` — 2026-12-18)
  - **Impact:** The likely trigger of a machine-wide UI lockup that needed a power-button reset (2026-12-18 22:04). Each `CGVirtualDisplay` create or destroy made ~68 GUI processes time out on `kCGSDisplayDidReconfigure2`; 49 Pcode displays were created between noon and the lockup, and ColorSync's display-info request rate ratcheted up with every cycle (237/min at 20:00, ~750/min by 21:10, 24/min after reboot; `colorsync.displayservices` flagged at 62% CPU).
  - **Where:** `app/macos/Sources/VirtualDisplay.swift`, `app/macos/Tests/TestDisplay.swift`, `AppHooksImpl.swift`; design in `dev/gui-sandbox.md`.
  - **Root cause:** The test bundle made, placed and destroyed its own display in every test process (three reconfigures per run, serial = PID, so a new monitor to macOS each time); the GUI sandbox destroyed its display as soon as the last session left.
  - **Fix:** One display per login with a fixed identity; any process adopts the one online; creation serialised by a bounded `flock`; owned display lingers 30 min; test processes ask the installed Pcode.app (distributed notification) to own it.
  - **Follow-up** (`312a85cb`, `1271280b`): Test discovery and headless tests don't acquire a display. The first screen request or window order does; hidden windows can cancel pending orders. Sandbox launches hold the display while starting. Closing a pane or pruning the last exited app releases its holder without releasing a reopened pane's display. The 30-minute linger still applies; quitting the owner destroys the display immediately.
  - **Original verification:** `make app-test` `GUISandboxLifecycleTests`, `TestDisplayTests`, `ComposerTests`: 139/139. See `dev/gui-sandbox.md` for the cross-process handoff check.

- [x] **#12 Drop synchronous `NSScreen.main` lookups from view attach, layout and offscreen measuring** (`6f2a43c1` — 2026-12-18)
  - **Impact:** A 7.1 s hang (21:56) had ~half its main-thread samples in `RunningSpinnerView.viewDidMoveToWindow → updateBackingScale → NSScreen.main → SLSWindowServerClientSpaceCopyOwners` while the transcript unmounted rows.
  - **Fix:** `DisplayScale` caches the fallback scale, refreshed on `didChangeScreenParameters`; 11 call sites.

- [x] **#13 Send Pcode.app's composer connection only the view calls it handles** (`69c910e7`, `b47bd6bf` — 2026-12-18)
  - **Impact:** Every streamed transcript delta was encoded and sent to both the composer and transcript connections, and the composer hopped each one to the main queue only to ignore it.
  - **Fix:** `hello` carries `notifications`; the host skips the rest (live and in the attach replay), and the client filters on its reader thread for older hosts.
  - **Verification:** `tests/test_session_host.py -k only_the_view_calls`, `ComposerTests`.

- [x] **#14 Re-project only the live turn on grouped transcript updates** (`e5f80d1a` — 2026-12-18)
  - **Impact:** `RealSessionReplayBenchmark` on a 35 MB session (9,256 events, 3,029 raw rows): live-streaming the biggest turn 73.2 s -> 19.0 s main-thread, worst event 90.3 -> 34.2 ms; coalesced catch-up 979 -> 582 ms. 864/865 projections in the last turn were incremental.
  - **Where:** new `app/macos/Sources/IncrementalProjection.swift`, `TranscriptView.swift`.
  - **Fix:** Cache the projection before the latest main-turn prompt (a wall for every grouping pass); announced `rawItems` mutations; full projection on any doubt. `PCODE_VERIFY_INCREMENTAL_PROJECTION=1` checks every result in debug builds.
  - **Follow-up** (`edcf9cc5`): `syncProjectedItems` skips leading display rows known to match, rechecking the spacing boundary and held tickers. The suffix scan and display-index rebuild can still span history. A command-section hold on the previous turn can briefly force full projections.
  - **Replay check:** A different 5.3 MB session had 1,092 projections, 932 incremental, zero mismatches. Not a timing comparison with the 35 MB session.
  - **Verification:** 417 tests (`IncrementalProjectionTests`, `TranscriptTests` incl. answer-stability and command-fold extensions, `InProgressSectionTests`, `HistoryLoadPerfTests`) with verification on.

- [x] **#15 Stop laying out an invisible reasoning stream on every token** (`fbb66aa4`, `115a1754`, `f089e3d9`)
  - **Fix:** Behind Results or in an occluded window, keep transcript data and search current without continually measuring the growing thought in TextKit. Stop hidden pulses, elapsed timers and speculative measurements. Catch up before resuming scroll, and settle a thought before appending the answer. Publish the visible turn after layout, including on return from a parked transcript.
  - **Verification:** `TranscriptTests` (including answer stability and interleaved watched-job output), `ConversationTreeTests`, `ParkedTranscriptTests`. See the native measurements below.

- [x] **#16 Batch reasoning layout in visible background windows** (`22d436fe`)
  - **Fix:** Coalesce subsequent live thought paints for 100 ms from the first pending delta, not from the most recent delta. First paint, activation and settlement are immediate. Focused windows retain the original cadence. No history events are delayed.
  - **Verification:** `TranscriptTests/inactiveWindowBatchesOnlyStreamingThoughtLayout()` checks model updates, a quiet stream, focus changes and settlement before the answer.

- [x] **#1 Cap and reap parked/worker `claude` subprocesses** (`e9c1b4b4`, `111f68df` — 2026-12-18)
  - **Where:** `src/pcode/claude_sdk/{session_pool,session,model,workspace}.py`, `src/pcode/memory_pressure.py`, `src/pcode/agent.py`, `src/pcode/aside_guard.py`, `src/pcode/compaction.py`, `src/pcode/extensions/workflows.py`.
  - **Fix:** Bounded parked sessions (`MAX_PARKED_SESSIONS = 4`, evicting `keep_warm=False` workers before parents; `PARKED_SECONDS = 600`), added run-scoped reaping on run end/cancel and supersession dropping without touching concurrent runs, bound `run_id`/`keep_warm` via `ContextVar` + `_KeepWarmModel` so workers, `/btw` asides, compaction summaries, workflow workers, and mixed `FailoverModel` chains drop their CLI on finish without leaking settings or breaking tool-round reuse/fork indexing, and added zero-subprocess macOS kernel VM pressure detection (`kern.memorystatus_vm_pressure_level >= 2`).
  - **Verification:** `make lint` clean; 237 focused tests passing across `test_claude_sdk.py`, `test_memory_pressure.py`, `test_aside.py`, `test_session_naming.py`, `test_advisor.py`, `test_compaction.py`, `test_workflows.py`, `test_stream_timeout.py` (plus `test_worker_channel.py` and `test_isolated_delegation.py`).

- [x] **#2 Defer WebKit hydration at `Pcode.app` launch and allow unloading off-screen browser tabs** (`6d728a06`, `b8edb214` — 2026-12-18)
  - **Where:** `app/macos/Sources/BrowserRegistry.swift`, `app/macos/Sources/BrowserTab.swift`, `app/macos/Sources/BrowserSplit.swift`, `app/macos/Sources/BrowserSplitView.swift`, `app/macos/Sources/Workspace.swift`.
  - **Fix:** Deferred `global.activeTab.hydrate()` and `BrowserContentBlocker.shared.prepareIfNeeded()` at launch when the global Browser is hidden, made `BrowserTab.contentBlocker` lazy, allowed idle and memory-pressure unloading of `global.activeTab` while Browser is hidden (stamping `lastActive` on leave/enter and preserving `autoUnload == .never`, session-owned tab protection, and `webView.window == nil` guards), prevented Browser split transitions from hydrating unrelated unloaded tabs, and warmed content blocking on cold-launch direct opens.
  - **Verification:** `make app-test` across `BrowserUnloadTests`, `BrowserRegistryTests`, `GlobalBrowserTests`, `BrowserContentBlockingTests`, `BrowserSpacesTests`, `BrowserSplitTests`: 99/99 passed.

- [x] **#3 Release parked transcripts and trim app caches under memory pressure** (`a4edb940`, `7f96a417` — 2026-12-18)
  - **Where:** `app/macos/Sources/TranscriptView.swift`, `LiveTranscriptPane.swift`, new `MemoryPressure.swift`, `JournalCache.swift`, `SyntaxHighlighter.swift`, `FileIndex.swift`, `BrowserRegistry.swift`, `Peek.swift`, `WorkspaceController.swift`.
  - **Fix:** Parking drops mounted row views, spare/measuring views and off-screen parsed text, and remounts the same rows in place on return (held shrinks stay held). Reuse pools are capped at 24 per kind. One shared `MemoryPressure` listener (started at window show; the browser registry registers with it) trims the journal cache, syntax highlighter, unused file indexes and parked transcripts. Removed the dead `TranscriptLoader` cache.
  - **Not changed:** `JournalCache` still keeps both `events` and `prepared` per entry; several readers (resume check, inspector preload, Peek reload) need `events`. Heap cost unmeasured; covered by pressure trimming.
  - **Verification:** `make app-test` across `TranscriptTests`, `ParkedTranscriptTests`, `InspectorHistoryReplayTests`, `FileIndexTests`, `BrowserUnloadTests`, `SyntaxPaletteTests`: 470/470.

- [x] **#4 Keep finished worker, aside and compaction-checkpoint histories on disk** (`6b46cbc4`, `7f96a417` — 2026-12-18)
  - **Where:** `src/pcode/worker_channel.py`, `isolated_delegation.py`, `background_delegation.py`, `aside.py`, `live.py`, `controller.py`, `conversation_tree.py`, `sessions.py`.
  - **Fix:** Saved workers drop `messages` and read them back on `continue_worker`; `/btw` replies release their history after journaling and restore it for follow-ups and summaries; journaled trees no longer deserialize compaction checkpoints, and `history_at` reads the one it needs off the event loop.
  - **Not changed:** `SessionHost.buffer` (audit was wrong: it resets every `turn_began` and holds unjournaled notes needed for late attach).
  - **Verification:** `make lint`; focused pytest across worker, aside, session, compaction and tree suites (350+ passed).

## Native five-session measurements (2026-12-19)

[Offline native benchmark](profiling.md#native-composer-offline-macos), ReleaseLocal, five hosts with a scripted model at 30 chunks/s per active stream. CPU as a percentage of **one core**. Windows were inactive throughout; the visible ones were on an existing sandbox screen. No terminal clients, provider processes or builds in the measured groups.

The comparisons below are medians of three runs per build. Totals are medians of each run's sum.

| Workload | App | Five hosts | Combined |
|---|---:|---:|---:|
| Results, occluded, reasoning (12 s) | 33.48 → 1.03 | 10.62 → 24.20 | 44.24 → 25.23 |
| Results, occluded, writing (12 s) | 2.87 → 2.99 | 24.89 → 23.57 | 27.76 → 26.79 |
| Results, visible, reasoning (10 s) | 29.42 → 2.92 | 21.00 → 21.36 | 50.64 → 24.28 |
| Activity, visible, reasoning (10 s) | 22.25 → 13.61 | 24.77 → 23.59 | 47.02 → 37.20 |

Results compares `f2f9c783` → `fbb66aa4` (#15). That change did not help visible Activity (app 20.64 → 23.05), so the Activity row uses a separate interleaved comparison of `fbb66aa4` → `22d436fe` (#16). Host CPU varied considerably even with the same host code; don't attribute a host improvement or a writing improvement to these app changes. Five hosts still occupied about 690 MiB of physical memory. These are short process samples on AC, not measured battery savings.

With `22d436fe` and Results visible, combined app and host CPU over 15 s was 0.28% idle (median of three), 2.62–2.76% with five turns waiting and 10.09–10.94% with just the selected session writing (two runs each). Exclude occluded windows from these figures: the sandbox display expired during the next run. Only idle met the initial targets.
