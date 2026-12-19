# Performance Issues Log

Ongoing log of measured `pcode` and `Pcode.app` performance bottlenecks. Move items from **Ongoing** to **Fixed** as they land on `master`, recording the commit SHA and before/after notes.

## Baseline Snapshot (2026-12-18)

Measured on macOS arm64 (36 GB RAM, 11 logical CPUs) during active multi-session use:

- **`Pcode.app` (PID 71245, 32m uptime):** 1.24 GB RSS (476–514 MB physical footprint, 780 MB peak), 3m24s CPU (~10% avg), 1.67M live heap objects (315 MB dirty `DefaultMallocZone`, 33% fragmentation), 24.4 MB SwiftUI `AttributeGraph` (291k allocs), 85 MB `owned unmapped (graphics)`, plus a 333 MB RSS `com.apple.WebKit.WebContent` helper spawned at launch.
- **`pcode.host` (4 Python processes):** 932 MB RSS total (`cb4e5499` grew 373 -> 468 MB RSS / 433 MB dirty with 1m05s main-thread CPU in 48m; two other hosts at 231–277 MB vs 25 MB spare).
- **Provider subprocesses:** 3 concurrent bundled `claude` processes under `cb4e5499` totaling 1.18 GB RSS (480 + 373 + 324 MB), plus `agy` at 253 MB.
- **Background build bursts:** A single agent `make app-test` job (`xcodebuild -jobs 4`, 4x `swift-frontend` at 92–98% CPU + 768 MB `SWBBuildService`) pushed load 3.3 -> 7.4, disk writes to 247 MB/s, compressor 3.5 -> 5.0 GB, and swap 0 -> 992 MB.
- **State directory:** `~/.local/state/pcode` at 11 GB (10 GB across 12,257 entries under `sessions/`, including a 152 MB history index and several 50–154 MB `steps.sqlite3` files).
- **External noise noted during baseline (not pcode):** `colorsync.displayservices` + `colorsyncd` burning ~100% of one core (18h+ CPU time); Microsoft Edge at 6.6 GB RSS / 126m CPU across 33 processes.

---

## Ongoing

### Priority 1 — High-ROI RAM Wins

- All fixed; see below.

### Priority 2 — CPU, Battery & Responsiveness Wins

- [ ] **#5 Fix streaming hot path in `pcode.host`**
  - **Impact:** Major reduction in active-turn CPU, syscalls, and buffer growth.
  - **Where:** `src/pcode/stream_events.py` (`on_part_delta`), `src/pcode/sessions.py` (`SavedSession.append`), `src/pcode/host.py` (`emit`, `_buffer`), `src/pcode/rpc.py`.
  - **Root cause:** `on_part_delta` yields `RunStatus("Thinking...")` after every `ThinkingDelta`, breaking `_buffer()` coalescing; `TextDelta` merging does O(N^2) string concat; `SavedSession.append()` does `open/seek/read/write/flush/close` per token; `emit()` re-encodes JSON per peer instead of using `rpc.broadcast()`.

- [ ] **#6 Eliminate triple O(N^2) per-request history passes in `pcode.host`**
  - **Impact:** Cuts 50–70% of host CPU in long tool-loop sessions and reduces pymalloc arena fragmentation.
  - **Where:** `src/pcode/retries.py` (`RequestCheckpoint`), `src/pcode/claude_sdk/messages.py` (`lineage`), `src/pcode/cache_diagnostics.py` (`fingerprint`), `src/pcode/compaction.py` (`schema_tokens`).
  - **Root cause:** Every model request runs full `deepcopy(messages)`, full message normalization + `json.dumps(..., sort_keys=True)` + SHA-256 over `0..N`, and a second full `prepare_request` + schema JSON + SHA-256 pass in `CacheBustReporting`.

- [ ] **#7 Replace un-gated idle polling loops in `Pcode.app`**
  - **Impact:** Cuts ~10% steady-state app CPU and idle wakeups.
  - **Where:** `app/macos/PCode/PCodeSidebarFolders.swift`, `app/macos/PCode/PCodeCoordination.swift`, `app/macos/PCode/PCodeNotifications.swift`, `app/macos/PCode/PCodeWorkspace+Review.swift`, `app/macos/PCode/PCodeHostWatcher.swift`, `app/macos/PCode/PCodeTaskStore.swift`.
  - **Root cause:** Per-folder 3s SQLite open/query/close loops run even for collapsed folders with no visibility gate; `PCodeNotificationWatcher` re-reads/decodes all `.json` files every 2s despite kqueue; `PCodeWorkMonitor` runs 15s synchronous main-thread JSON loads + 60s `pcode` CLI probes.

- [ ] **#8 Make streaming Markdown settling incremental in `Pcode.app`**
  - **Impact:** Eliminates O(L^2) main-thread parsing jank during long streamed responses.
  - **Where:** `app/macos/PCode/PCodeTranscriptStreaming.swift` (`PCodeMarkdownSettler.collectNewlySettled`).
  - **Root cause:** Every newline copies and re-parses the entire message from index 0 via cmark-gfm on the main thread (twice on `\n\n`).

### Priority 3 — Structural & Baseline Savings

- [ ] **#9 Split `PCodeWorkspace` (`74` `@Published` props) and slim the SwiftUI sidebar**
  - **Impact:** Cuts 24.4 MB SwiftUI `AttributeGraph` (291k allocs), 16 KB/row view bloat, and per-turn sidebar rebuilds.
  - **Where:** `app/macos/PCode/PCodeWorkspace.swift`, `app/macos/PCode/PCodeSidebarView.swift`, `app/macos/PCode/PCodeSidebarFolders.swift`, `app/macos/PCode/PCodeProjectGroupsCache.swift`, `app/macos/PCode/PCodeSessionInfo.swift`.
  - **Root cause:** ~66 views observe one monolithic `ObservableObject`; sidebar uses non-lazy `VStack`s with always-on `matchedGeometryEffect`; `PCodeProjectGroupsCache` expires every run-loop turn; 21-field `PCodeSessionInfo` structs are duplicated across ~27 contiguous arrays.

- [ ] **#10 Trim headless `pcode.host` baseline RSS and monolithic journal reads**
  - **Impact:** Saves ~60–100 MB baseline RSS per host and avoids 30–100 MB `Malloc Large` spikes on attach/replay.
  - **Where:** `src/pcode/host.py` (line 72 `pcode.ui` import; `_read_observer_history`), `src/pcode/controller.py` (`start_mcp_defaults`), `src/pcode/agent.py` (4-level `create_coder` tree), `src/pcode/preferences.py` (`load_preferences` uncached), `src/pcode/usage_ledger.py` (per-response `_SCHEMA`).

---

## Fixed

- [x] **#11 Stop hot-plugging a virtual display per test run and GUI sandbox session** (`397e28e7`, `b47bd6bf` — 2026-12-18)
  - **Impact:** The likely trigger of a machine-wide UI lockup that needed a power-button reset (2026-12-18 22:04). Each `CGVirtualDisplay` create or destroy made ~68 GUI processes time out on `kCGSDisplayDidReconfigure2`; 49 Pcode displays were created between noon and the lockup, and ColorSync's display-info request rate ratcheted up with every cycle (237/min at 20:00, ~750/min by 21:10, 24/min after reboot; `colorsync.displayservices` flagged at 62% CPU).
  - **Where:** `app/macos/PCode/PCodeVirtualDisplay.swift`, `app/macos/Tests/PCodeTestDisplay.swift`, `PCodeAppHooksImpl.swift`; design in `dev/gui-sandbox.md`.
  - **Root cause:** The test bundle made, placed and destroyed its own display in every test process (three reconfigures per run, serial = PID, so a new monitor to macOS each time); the GUI sandbox destroyed its display as soon as the last session left.
  - **Fix:** One display per login with a fixed identity; any process adopts the one online; creation serialised by a bounded `flock`; owned display lingers 30 min; test processes ask the installed Pcode.app (distributed notification) to own it.
  - **Verification:** `make app-test` `PCodeGUISandboxLifecycleTests`, `PCodeTestDisplayTests`, `PCodeComposerTests`: 139/139. Cross-process handoff to be confirmed after install via `log show` (see `dev/gui-sandbox.md`).

- [x] **#12 Drop synchronous `NSScreen.main` lookups from view attach, layout and offscreen measuring** (`6f2a43c1` — 2026-12-18)
  - **Impact:** A 7.1 s hang (21:56) had ~half its main-thread samples in `PCodeRunningSpinnerView.viewDidMoveToWindow → updateBackingScale → NSScreen.main → SLSWindowServerClientSpaceCopyOwners` while the transcript unmounted rows.
  - **Fix:** `PCodeDisplayScale` caches the fallback scale, refreshed on `didChangeScreenParameters`; 11 call sites.

- [x] **#13 Send Pcode.app's composer connection only the view calls it handles** (`69c910e7`, `b47bd6bf` — 2026-12-18)
  - **Impact:** Every streamed transcript delta was encoded and sent to both the composer and transcript connections, and the composer hopped each one to the main queue only to ignore it.
  - **Fix:** `hello` carries `notifications`; the host skips the rest (live and in the attach replay), and the client filters on its reader thread for older hosts.
  - **Verification:** `tests/test_session_host.py -k only_the_view_calls`, `PCodeComposerTests`.

- [x] **#14 Re-project only the live turn on grouped transcript updates** (`e5f80d1a` — 2026-12-18)
  - **Impact:** `PCodeRealSessionReplayBenchmark` on a 35 MB session (9,256 events, 3,029 raw rows): live-streaming the biggest turn 73.2 s -> 19.0 s main-thread, worst event 90.3 -> 34.2 ms; coalesced catch-up 979 -> 582 ms. 864/865 projections in the last turn were incremental.
  - **Where:** new `app/macos/PCode/PCodeIncrementalProjection.swift`, `PCodeTranscriptView.swift`.
  - **Fix:** Cache the projection before the latest main-turn prompt (a wall for every grouping pass); announced `rawItems` mutations; full projection on any doubt. `PCODE_VERIFY_INCREMENTAL_PROJECTION=1` checks every result in debug builds.
  - **Not changed:** `syncProjectedItems`' prefix/suffix diff and display-index rebuild are still history-sized (most of the remaining per-event cost). A command-section hold on the previous turn briefly forces full projections.
  - **Verification:** 417 tests (`PCodeIncrementalProjectionTests`, `PCodeTranscriptTests` incl. answer-stability and command-fold extensions, `PCodeInProgressSectionTests`, `PCodeHistoryLoadPerfTests`) with verification on.

- [x] **#1 Cap and reap parked/worker `claude` subprocesses** (`e9c1b4b4`, `111f68df` — 2026-12-18)
  - **Where:** `src/pcode/claude_sdk/{session_pool,session,model,workspace}.py`, `src/pcode/memory_pressure.py`, `src/pcode/agent.py`, `src/pcode/aside_guard.py`, `src/pcode/compaction.py`, `src/pcode/extensions/workflows.py`.
  - **Fix:** Bounded parked sessions (`MAX_PARKED_SESSIONS = 4`, evicting `keep_warm=False` workers before parents; `PARKED_SECONDS = 600`), added run-scoped reaping on run end/cancel and supersession dropping without touching concurrent runs, bound `run_id`/`keep_warm` via `ContextVar` + `_KeepWarmModel` so workers, `/btw` asides, compaction summaries, workflow workers, and mixed `FailoverModel` chains drop their CLI on finish without leaking settings or breaking tool-round reuse/fork indexing, and added zero-subprocess macOS kernel VM pressure detection (`kern.memorystatus_vm_pressure_level >= 2`).
  - **Verification:** `make lint` clean; 237 focused tests passing across `test_claude_sdk.py`, `test_memory_pressure.py`, `test_aside.py`, `test_session_naming.py`, `test_advisor.py`, `test_compaction.py`, `test_workflows.py`, `test_stream_timeout.py` (plus `test_worker_channel.py` and `test_isolated_delegation.py`).

- [x] **#2 Defer WebKit hydration at `Pcode.app` launch and allow unloading off-screen browser tabs** (`6d728a06`, `b8edb214` — 2026-12-18)
  - **Where:** `app/macos/PCode/PCodeBrowserRegistry.swift`, `app/macos/PCode/PCodeBrowserTab.swift`, `app/macos/PCode/PCodeBrowserSplit.swift`, `app/macos/PCode/PCodeBrowserSplitView.swift`, `app/macos/PCode/PCodeWorkspace.swift`.
  - **Fix:** Deferred `global.activeTab.hydrate()` and `PCodeBrowserContentBlocker.shared.prepareIfNeeded()` at launch when the global Browser is hidden, made `PCodeBrowserTab.contentBlocker` lazy, allowed idle and memory-pressure unloading of `global.activeTab` while Browser is hidden (stamping `lastActive` on leave/enter and preserving `autoUnload == .never`, session-owned tab protection, and `webView.window == nil` guards), prevented Browser split transitions from hydrating unrelated unloaded tabs, and warmed content blocking on cold-launch direct opens.
  - **Verification:** `make app-test` across `PCodeBrowserUnloadTests`, `PCodeBrowserRegistryTests`, `PCodeGlobalBrowserTests`, `PCodeBrowserContentBlockingTests`, `PCodeBrowserSpacesTests`, `PCodeBrowserSplitTests`: 99/99 passed.

- [x] **#3 Release parked transcripts and trim app caches under memory pressure** (`a4edb940`, `7f96a417` — 2026-12-18)
  - **Where:** `app/macos/PCode/PCodeTranscriptView.swift`, `PCodeLiveTranscriptPane.swift`, new `PCodeMemoryPressure.swift`, `PCodeJournalCache.swift`, `PCodeSyntaxHighlighter.swift`, `PCodeFileIndex.swift`, `PCodeBrowserRegistry.swift`, `PCodePeek.swift`, `PCodeWorkspaceController.swift`.
  - **Fix:** Parking drops mounted row views, spare/measuring views and off-screen parsed text, and remounts the same rows in place on return (held shrinks stay held). Reuse pools are capped at 24 per kind. One shared `PCodeMemoryPressure` listener (started at window show; the browser registry registers with it) trims the journal cache, syntax highlighter, unused file indexes and parked transcripts. Removed the dead `PCodeTranscriptLoader` cache.
  - **Not changed:** `PCodeJournalCache` still keeps both `events` and `prepared` per entry; several readers (resume check, inspector preload, Peek reload) need `events`. Heap cost unmeasured; covered by pressure trimming.
  - **Verification:** `make app-test` across `PCodeTranscriptTests`, `PCodeParkedTranscriptTests`, `PCodeInspectorHistoryReplayTests`, `PCodeFileIndexTests`, `PCodeBrowserUnloadTests`, `PCodeSyntaxPaletteTests`: 470/470.

- [x] **#4 Keep finished worker, aside and compaction-checkpoint histories on disk** (`6b46cbc4`, `7f96a417` — 2026-12-18)
  - **Where:** `src/pcode/worker_channel.py`, `isolated_delegation.py`, `background_delegation.py`, `aside.py`, `live.py`, `controller.py`, `conversation_tree.py`, `sessions.py`.
  - **Fix:** Saved workers drop `messages` and read them back on `continue_worker`; `/btw` replies release their history after journaling and restore it for follow-ups and summaries; journaled trees no longer deserialize compaction checkpoints, and `history_at` reads the one it needs off the event loop.
  - **Not changed:** `SessionHost.buffer` (audit was wrong: it resets every `turn_began` and holds unjournaled notes needed for late attach).
  - **Verification:** `make lint`; focused pytest across worker, aside, session, compaction and tree suites (350+ passed).
