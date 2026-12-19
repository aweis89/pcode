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

- [ ] **#3 Fix transcript parking and wire memory-pressure eviction in `Pcode.app`**
  - **Impact:** Saves ~100–200 MB dirty RAM + Retina `CALayer` backing stores (`owned unmapped (graphics)`).
  - **Where:** `app/macos/PCode/PCodeTranscriptView.swift` (`releaseCachesForParking`, `reusePools`), `app/macos/PCode/PCodeJournalCache.swift`, `app/macos/PCode/PCodePeek.swift` (`PCodeTranscriptLoader`), `app/macos/PCode/PCodeFileIndex.swift`, `app/macos/PCode/PCodeSyntaxHighlighter.swift`.
  - **Root cause:** `releaseCachesForParking()` leaves `mountedViews` (TextKit 2 layouts + layer backing stores) and an uncapped `reusePools` alive across up to 8 parked transcripts. `PCodeJournalCache` budgets by raw JSONL bytes (48 MB -> ~150–250 MB heap because it keeps both `events` and `prepared`) with no `DispatchSourceMemoryPressure` eviction; same for `PCodeTranscriptLoader`, `PCodeFileIndex.sharedIndexes`, and `PCodePrismSyntaxHighlighter`.

- [ ] **#4 Drop duplicate in-RAM conversation histories in `pcode.host`**
  - **Impact:** Saves 50–200 MB dirty RAM per active host.
  - **Where:** `src/pcode/worker_channel.py`, `src/pcode/isolated_delegation.py`, `src/pcode/aside.py`, `src/pcode/conversation_tree.py`, `src/pcode/host.py` (`turn_finished` / `buffer`), `src/pcode/workers.py`.
  - **Root cause:** Finished workers retain full `ModelMessage` lists after saving to disk (isolated workers can't even resume); `Asides` retains up to 20 deep-copied histories; `SessionHost.buffer` isn't cleared at `turn_finished()`; `ConversationTree` keeps every past `compaction_checkpoint` history deserialized in RAM.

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

- [x] **#1 Cap and reap parked/worker `claude` subprocesses** (`e9c1b4b4`, `111f68df` — 2026-12-18)
  - **Where:** `src/pcode/claude_sdk/{session_pool,session,model,workspace}.py`, `src/pcode/memory_pressure.py`, `src/pcode/agent.py`, `src/pcode/aside_guard.py`, `src/pcode/compaction.py`, `src/pcode/extensions/workflows.py`.
  - **Fix:** Bounded parked sessions (`MAX_PARKED_SESSIONS = 4`, evicting `keep_warm=False` workers before parents; `PARKED_SECONDS = 600`), added run-scoped reaping on run end/cancel and supersession dropping without touching concurrent runs, bound `run_id`/`keep_warm` via `ContextVar` + `_KeepWarmModel` so workers, `/btw` asides, compaction summaries, workflow workers, and mixed `FailoverModel` chains drop their CLI on finish without leaking settings or breaking tool-round reuse/fork indexing, and added zero-subprocess macOS kernel VM pressure detection (`kern.memorystatus_vm_pressure_level >= 2`).
  - **Verification:** `make lint` clean; 237 focused tests passing across `test_claude_sdk.py`, `test_memory_pressure.py`, `test_aside.py`, `test_session_naming.py`, `test_advisor.py`, `test_compaction.py`, `test_workflows.py`, `test_stream_timeout.py` (plus `test_worker_channel.py` and `test_isolated_delegation.py`).

- [x] **#2 Defer WebKit hydration at `Pcode.app` launch and allow unloading off-screen browser tabs** (`6d728a06`, `b8edb214` — 2026-12-18)
  - **Where:** `app/macos/PCode/PCodeBrowserRegistry.swift`, `app/macos/PCode/PCodeBrowserTab.swift`, `app/macos/PCode/PCodeBrowserSplit.swift`, `app/macos/PCode/PCodeBrowserSplitView.swift`, `app/macos/PCode/PCodeWorkspace.swift`.
  - **Fix:** Deferred `global.activeTab.hydrate()` and `PCodeBrowserContentBlocker.shared.prepareIfNeeded()` at launch when the global Browser is hidden, made `PCodeBrowserTab.contentBlocker` lazy, allowed idle and memory-pressure unloading of `global.activeTab` while Browser is hidden (stamping `lastActive` on leave/enter and preserving `autoUnload == .never`, session-owned tab protection, and `webView.window == nil` guards), prevented Browser split transitions from hydrating unrelated unloaded tabs, and warmed content blocking on cold-launch direct opens.
  - **Verification:** `make app-test` across `PCodeBrowserUnloadTests`, `PCodeBrowserRegistryTests`, `PCodeGlobalBrowserTests`, `PCodeBrowserContentBlockingTests`, `PCodeBrowserSpacesTests`, `PCodeBrowserSplitTests`: 99/99 passed.
