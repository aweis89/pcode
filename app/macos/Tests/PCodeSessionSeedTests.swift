import Combine
import Foundation
import Testing
@testable import Pcode

struct PCodeSessionSeedTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-seed-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJSON(_ obj: Any, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted])
        try data.write(to: url)
    }

    private func decodeSessionInfo(_ obj: [String: Any]) throws -> PCodeSessionInfo {
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(PCodeSessionInfo.self, from: data)
    }

    // MARK: - PCodeSessionInfo & LoadCache

    @Test func sharedSessionSnapshotsStillCompareByContent() throws {
        let fields: [String: Any] = ["id": "s", "workspace": "/tmp", "updated": "now", "turns": 1]
        let original = try decodeSessionInfo(fields)
        let decoded = try decodeSessionInfo(fields)
        let renamed = try decodeSessionInfo(fields.merging(["title": "New title"]) { _, new in new })
        let failed = try decodeSessionInfo(fields.merging(["status": "failed"]) { _, new in new })
        #expect(original !== decoded)
        #expect(original == decoded)
        #expect([original] != [renamed])
        #expect(Set([original, decoded, renamed, failed]).count == 3)
        #expect(MemoryLayout<PCodeSessionInfo>.stride == MemoryLayout<UnsafeRawPointer>.stride)
    }

    @Test func sessionInfoDecodesModelAndContextWithLegacyFallback() throws {
        let legacy = try decodeSessionInfo([
            "id": "s1",
            "workspace": "/tmp/proj",
            "updated": "2026-12-01T00:00:00Z",
            "turns": 2,
        ])
        #expect(legacy.model == nil)
        #expect(legacy.rateLimitFallbackFrom == nil)
        #expect(legacy.context == nil)

        let full = try decodeSessionInfo([
            "id": "s2",
            "workspace": "/tmp/proj",
            "updated": "2026-12-01T00:00:00Z",
            "turns": 3,
            "model": "anthropic:claude-sonnet-4-6",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
            "context": "42k/200k",
        ])
        #expect(full.model == "anthropic:claude-sonnet-4-6")
        #expect(full.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(full.context == "42k/200k")
    }

    @Test func loadCachePersistsModelAndContextAcrossReloads() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsRoot = root.appendingPathComponent("sessions", isDirectory: true)
        let indexURL = root.appendingPathComponent("session-index.json")

        try writeJSON([
            "id": "sess-1",
            "workspace": "/tmp/demo",
            "updated": "2026-12-01T10:00:00Z",
            "turns": 4,
            "model": "google:gemini-4-neon",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
            "served_model": "google:gemini-4-carbon",
            "context": "18k/1m",
        ], to: sessionsRoot.appendingPathComponent("sess-1/session.json"))

        let first = PCodeSessionInfo.LoadCache(indexURL: indexURL, persistingFor: sessionsRoot)
        let loaded1 = first.infos(root: sessionsRoot)
        first.flush()
        #expect(loaded1.count == 1)
        #expect(loaded1[0].model == "google:gemini-4-neon")
        #expect(loaded1[0].rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(loaded1[0].context == "18k/1m")

        // Second cache instance reads from persisted index without re-decoding session.json.
        let second = PCodeSessionInfo.LoadCache(indexURL: indexURL, persistingFor: sessionsRoot)
        let loaded2 = second.infos(root: sessionsRoot)
        #expect(second.decodes == 0)
        #expect(loaded2.count == 1)
        #expect(loaded2[0].model == "google:gemini-4-neon")
        #expect(loaded2[0].rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(loaded2[0].servedModel == "google:gemini-4-carbon")
        #expect(loaded2[0].context == "18k/1m")
    }

    // MARK: - PCodeSessionSeed layered preferences, effort, and MCP

    @Test func seedResolvesLayeredPreferencesProfileOverridesAndTrust() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let cfg = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("work-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let workProfileID = UUID()
        try writeJSON([
            "profiles": [
                ["id": PCodeProfile.defaultID.uuidString, "name": "Default", "directories": []],
                ["id": workProfileID.uuidString, "name": "Work", "directories": [workspace.path]],
            ],
            "project_overrides": [String: String](),
        ], to: cfg.appendingPathComponent("profiles.json"))

        try writeJSON([
            "model": "anthropic:claude-opus-4-6",
            "effort": "medium",
            "model_efforts": [
                "openai:gpt-5": "high",
            ],
            "send_mode": "queue",
            "sandbox": "on",
            "show_thinking": "scrollback",
        ], to: cfg.appendingPathComponent("preferences.json"))

        try writeJSON([
            "model": "openai:gpt-5",
        ], to: cfg.appendingPathComponent("profiles/\(workProfileID.uuidString.lowercased())/preferences.json"))

        try writeJSON([
            "model": "google:gemini-4-neon",
            "effort": "xhigh",
            "sandbox": "off",  // USER_ONLY: must be ignored
        ], to: workspace.appendingPathComponent(".pcode/preferences.json"))

        // Untrusted project: ignores project model/effort, uses profile model + user model_efforts.
        let untrusted = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in false }
        )
        #expect(untrusted.model == "openai:gpt-5")
        #expect(untrusted.effort == "high")
        #expect(untrusted.sendMode == "queue")
        #expect(untrusted.sandbox.enabled == true)
        #expect(untrusted.showThinking == true)

        // Trusted project: project model + effort apply; USER_ONLY sandbox still ignored.
        let trusted = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in true }
        )
        #expect(trusted.model == "google:gemini-4-neon")
        #expect(trusted.effort == "xhigh")
        #expect(trusted.sandbox.enabled == true)

        // Saved session info beats env and preferences.
        let savedInfo = try decodeSessionInfo([
            "id": "saved-1",
            "workspace": workspace.path,
            "updated": "2026-12-01T00:00:00Z",
            "turns": 2,
            "model": "anthropic:claude-sonnet-4-6",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
            "context": " · 24k/200k",
        ])
        let resumed = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: savedInfo,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in true }
        )
        #expect(resumed.model == "anthropic:claude-sonnet-4-6")
        #expect(resumed.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(resumed.context == "24k/200k")
        #expect(resumed.effort == "xhigh")

        // The effort picked in the session beats the saved one, for the model it was picked on.
        let picked = try decodeSessionInfo([
            "id": "saved-2", "workspace": workspace.path, "updated": "2026-12-01T00:00:00Z", "turns": 2,
            "model": "anthropic:claude-sonnet-4-6", "effort": "low",
        ])
        #expect(PCodeSessionSeed.load(
            directory: workspace.path, projectPath: workspace.path, info: picked, configDir: cfg,
            environment: [:], isFolderTrusted: { _ in true }).effort == "low")

        // Deleted worktree directory falls back to projectPath for trust and .pcode/preferences.json.
        let missingWorktree = root.appendingPathComponent("deleted-worktree").path
        let fallbackSeed = PCodeSessionSeed.load(
            directory: missingWorktree,
            projectPath: workspace.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { $0 == workspace.path }
        )
        #expect(fallbackSeed.model == "google:gemini-4-neon")
        #expect(fallbackSeed.effort == "xhigh")
    }

    @Test func invalidProjectPreferencesDoNotMaskValidUserDefaults() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let cfg = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        try writeJSON([
            "model": "anthropic:claude-sonnet-4-6",
            "effort": "high",
            "send_mode": "queue",
        ], to: cfg.appendingPathComponent("preferences.json"))

        try writeJSON([
            "model": "   ",
            "effort": "bogus",
            "send_mode": "invalid-mode",
            "show_thinking": "nonsense",
        ], to: workspace.appendingPathComponent(".pcode/preferences.json"))

        let seed = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in true }
        )
        #expect(seed.model == "anthropic:claude-sonnet-4-6")
        #expect(seed.effort == "high")
        #expect(seed.sendMode == "queue")
        #expect(seed.showThinking == true)
    }

    @Test func effortCapabilityDetection() {
        #expect(PCodeSessionSeed.supportsEffort(model: "openai:gpt-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "openai-codex:gpt-5-codex"))
        #expect(PCodeSessionSeed.supportsEffort(model: "openai-codex@work:gpt-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "anthropic:claude-opus-4-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "anthropic@personal:claude-opus-4-6"))
        #expect(PCodeSessionSeed.supportsEffort(model: "claude:claude-sonnet-4-6"))
        #expect(PCodeSessionSeed.supportsEffort(model: "anthropic:claude-opus-5-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "google:gemini-2.5-pro"))
        #expect(PCodeSessionSeed.supportsEffort(model: "google:gemini-4-neon"))
        #expect(PCodeSessionSeed.supportsEffort(model: "antigravity:gemini-4-neon"))

        #expect(!PCodeSessionSeed.supportsEffort(model: "anthropic:claude-haiku-4-5"))
        #expect(!PCodeSessionSeed.supportsEffort(model: "anthropic@work:claude-haiku-4-5"))
        #expect(!PCodeSessionSeed.supportsEffort(model: "anthropic:claude-sonnet-4-5"))
        #expect(!PCodeSessionSeed.supportsEffort(model: "google:gemini-2.0-flash"))
        #expect(!PCodeSessionSeed.supportsEffort(model: "ollama:llama3"))
        #expect(!PCodeSessionSeed.supportsEffort(model: ""))
    }

    @Test func seedLoadsMCPConfigAndProfileOverrides() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let cfg = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("work-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let workProfileID = UUID()
        try writeJSON([
            "profiles": [
                ["id": PCodeProfile.defaultID.uuidString, "name": "Default", "directories": []],
                ["id": workProfileID.uuidString, "name": "Work", "directories": [workspace.path]],
            ],
            "project_overrides": [String: String](),
        ], to: cfg.appendingPathComponent("profiles.json"))

        try writeJSON([
            "mcpServers": [
                "alpha": ["url": "https://alpha.example.com/mcp", "enabled": true, "auth": "oauth"],
                "beta": ["command": "npx", "enabled": false, "description": "Local tool"],
            ],
        ], to: cfg.appendingPathComponent("mcp.json"))

        try writeJSON([
            "servers": [
                "alpha": false,
                "beta": true,
            ],
        ], to: cfg.appendingPathComponent("profiles/\(workProfileID.uuidString.lowercased())/mcp-defaults.json"))

        let seed = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in false }
        )
        let mcp = try #require(seed.mcp)
        #expect(mcp.servers.count == 2)
        #expect(mcp.servers[0].name == "alpha")
        #expect(mcp.servers[0].enabled == false)
        #expect(mcp.servers[0].defaultSource == "profile")
        #expect(mcp.servers[0].oauth == true)
        #expect(mcp.servers[1].name == "beta")
        #expect(mcp.servers[1].enabled == true)
        #expect(mcp.servers[1].defaultSource == "profile")
        #expect(mcp.servers[1].transport == "stdio")
        #expect(mcp.enabledCount == 1)
    }

    // MARK: - Settled Journal Plan Preload

    @Test func settledJournalExtractsLatestPlanOnSelectedBranch() {
        let lines = [
            #"{"version":1,"kind":"turn_started","run_id":"r1","parent_id":null,"prompt":"first"}"#,
            #"{"version":1,"kind":"PlanUpdated","run_id":"r1","items":[{"id":"1","content":"Step A","status":"in_progress"}]}"#,
            #"{"version":1,"kind":"turn_completed","run_id":"r1"}"#,
            #"{"version":1,"kind":"turn_started","run_id":"r2","parent_id":"r1","prompt":"branch B"}"#,
            #"{"version":1,"kind":"PlanUpdated","run_id":"r2","items":[{"id":"1","content":"Step A","status":"done"},{"id":"2","content":"Branch B","status":"in_progress"}]}"#,
            #"{"version":1,"kind":"turn_completed","run_id":"r2"}"#,
            #"{"version":1,"kind":"tree_selected","node_id":"r1"}"#,
            #"{"version":1,"kind":"turn_started","run_id":"r3","parent_id":"r1","prompt":"branch C"}"#,
            #"{"version":1,"kind":"PlanUpdated","run_id":"r3","items":[{"id":"1","content":"Step A","status":"done"},{"id":"3","content":"Branch C","status":"pending"}]}"#,
            #"{"version":1,"kind":"turn_completed","run_id":"r3"}"#,
        ].joined(separator: "\n") + "\n"

        let settled = PCodeLiveTranscriptController.settledJournal(inJournal: Data(lines.utf8))
        #expect(settled.plan.count == 2)
        #expect(settled.plan[1].id == "3")
        #expect(settled.plan[1].content == "Branch C")
    }

    // MARK: - Pre-attach Composer Seeding, Model & Effort Picks

    @Test @MainActor func composerSeedsAndQueuesPreAttachModelAndEffortChanges() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PCodeCatalogStore(directory: dir.appendingPathComponent("catalog"))
        store.save(
            PCodeCommandCatalog.Snapshot(models: ["anthropic:claude-opus-4-6", "openai:gpt-5"]),
            workspace: dir.path
        )

        let seededMCP = PCodeMCPState(
            available: true,
            locked: false,
            canEditDefaults: true,
            configPath: "/tmp/mcp.json",
            configError: "",
            busy: false,
            enablingDefaults: false,
            status: "",
            servers: [
                PCodeMCPServerState(
                    name: "github",
                    enabled: true,
                    defaultOn: true,
                    defaultSource: "global",
                    transport: "http",
                    url: "https://example.com/mcp",
                    description: "",
                    oauth: true,
                    enabling: false,
                    needsSignIn: false,
                    error: "",
                    configured: true
                ),
            ]
        )
        let seed = PCodeSessionSeed(
            model: "anthropic:claude-sonnet-4-6",
            effort: "default",
            context: "12k/200k",
            sandbox: PCodeSandboxState(enabled: true, defaultEnabled: true),
            sendMode: "queue",
            mcp: seededMCP,
            showThinking: true
        )
        let session = PCodeComposerSession(
            directory: dir.path,
            resumeSessionID: "sess-1",
            launchHostID: "deadbeef",
            seed: seed,
            catalogStore: store,
            history: PCodePromptHistory(drafts: nil)
        )
        defer { session.stop() }

        #expect(session.state.model == "anthropic:claude-sonnet-4-6")
        #expect(session.state.effort == "default")
        #expect(session.state.context == "12k/200k")
        #expect(session.sendMode == "queue")
        #expect(session.sandboxState.enabled == true)
        #expect(session.mcpState.enabledCount == 1)
        #expect(session.cachedModelChoices().first == "anthropic:claude-sonnet-4-6")
        #expect(session.cachedModelChoices().contains("openai:gpt-5"))

        // Pre-attach adjustEffort matches Python controller.adjust_effort:
        // "default" steps as index 1 ("medium"): +1 -> "high", clamped at "xhigh" / "low".
        session.adjustEffort(1)
        #expect(session.state.effort == "high")
        #expect(session.pendingEffort == "high")

        session.adjustEffort(1)
        #expect(session.state.effort == "xhigh")
        session.adjustEffort(1)
        #expect(session.state.effort == "xhigh")  // Clamped (no wraparound to default/low)

        session.setEffort("default")
        session.adjustEffort(-1)
        #expect(session.state.effort == "low")
        session.adjustEffort(-1)
        #expect(session.state.effort == "low")  // Clamped at low

        // Startup-pending session_state with host placeholder effort ("default") and
        // unavailable MCP must not clobber disk-seeded / pending state.
        session.setEffort("high")
        session.receive("session_state", [[
            "model": "",
            "effort": "default",
            "context": "",
            "startup_pending": true,
            "mcp": [
                "available": false,
                "servers": [["name": "github", "enabled": false, "default_on": true]],
            ],
            "commands": [],
            "models": [],
        ]], [:])
        #expect(session.state.model == "anthropic:claude-sonnet-4-6")
        #expect(session.state.effort == "high")
        #expect(session.state.context == "12k/200k")
        #expect(session.mcpState.enabledCount == 1)
        #expect(session.completion.catalog.snapshot.models.contains("openai:gpt-5"))

        // Pre-attach model pick updates model, clears stale pendingEffort, records pendingModel.
        session.selectModel("openai:gpt-5")
        #expect(session.state.model == "openai:gpt-5")
        #expect(session.pendingModel == "openai:gpt-5")
        #expect(session.pendingEffort == nil)
    }

    @Test @MainActor func composerAndPaneSyncAndConfirmRateLimitFallbackModel() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seed = PCodeSessionSeed(
            model: "antigravity:gemini-4-neon",
            rateLimitFallbackFrom: "claude:claude-opus-4-6",
            effort: "high",
            context: "20k/200k"
        )
        let session = PCodeComposerSession(
            directory: dir.path,
            resumeSessionID: "sess-fallback",
            launchHostID: "feedface",
            seed: seed,
            history: PCodePromptHistory(drafts: nil)
        )
        defer { session.stop() }
        let pane = PCodeSessionPane(
            composer: session,
            directory: dir.path,
            projectPath: dir.path,
            sessionID: "sess-fallback"
        )

        #expect(session.state.model == "antigravity:gemini-4-neon")
        #expect(session.state.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(pane.modelName == "antigravity:gemini-4-neon")
        #expect(pane.rateLimitFallbackFrom == "claude:claude-opus-4-6")

        // Startup-pending session_state without fallback preserves disk-seeded fallback indicator.
        session.receive("session_state", [[
            "model": "antigravity:gemini-4-neon",
            "rate_limit_fallback_from": "",
            "effort": "default",
            "startup_pending": true,
            "commands": [],
            "models": [],
        ]], [:])
        #expect(session.state.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(pane.rateLimitFallbackFrom == "claude:claude-opus-4-6")

        // Confirming the same fallback model pre-attach clears the indicator and queues pendingModel.
        session.selectModel("antigravity:gemini-4-neon")
        #expect(session.state.model == "antigravity:gemini-4-neon")
        #expect(session.state.rateLimitFallbackFrom == "")
        #expect(session.pendingModel == "antigravity:gemini-4-neon")
        #expect(pane.rateLimitFallbackFrom == "")

        // Live session_state carrying a new rate-limit fallback syncs to both session and pane.
        session.selectModel("openai-codex:gpt-5.4")
        #expect(session.pendingModel == "openai-codex:gpt-5.4")
        let liveSession = PCodeComposerSession(
            directory: dir.path,
            resumeSessionID: "sess-fallback-2",
            launchHostID: "beefcafe",
            seed: PCodeSessionSeed(model: "claude:claude-opus-4-6", effort: "high"),
            history: PCodePromptHistory(drafts: nil)
        )
        defer { liveSession.stop() }
        let livePane = PCodeSessionPane(
            composer: liveSession,
            directory: dir.path,
            projectPath: dir.path,
            sessionID: "sess-fallback-2"
        )
        liveSession.receive("session_state", [[
            "model": "antigravity:gemini-4-neon",
            "rate_limit_fallback_from": "claude:claude-opus-4-6",
            "effort": "high",
            "startup_pending": false,
            "commands": [],
            "models": [],
        ]], [:])
        #expect(liveSession.state.model == "antigravity:gemini-4-neon")
        #expect(liveSession.state.rateLimitFallbackFrom == "claude:claude-opus-4-6")
        #expect(livePane.modelName == "antigravity:gemini-4-neon")
        #expect(livePane.rateLimitFallbackFrom == "claude:claude-opus-4-6")
    }

    @Test @MainActor func paneClearsStaleContextUsageOnceBooted() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seed = PCodeSessionSeed(
            model: "anthropic:claude-sonnet-4-6",
            effort: "high",
            context: "42k/200k"
        )
        let session = PCodeComposerSession(
            directory: dir.path,
            resumeSessionID: "sess-2",
            launchHostID: "deadbeef",
            seed: seed,
            history: PCodePromptHistory(drafts: nil)
        )
        defer { session.stop() }

        let pane = PCodeSessionPane(
            composer: session,
            directory: dir.path,
            projectPath: dir.path,
            sessionID: "sess-2"
        )
        #expect(pane.contextUsage == "42k/200k")

        // During startup_pending, empty context does not clear seeded contextUsage.
        session.receive("session_state", [[
            "model": "anthropic:claude-sonnet-4-6",
            "effort": "default",
            "context": "",
            "startup_pending": true,
        ]], [:])
        #expect(pane.contextUsage == "42k/200k")

        // Once booted (e.g. after /new), empty context clears pane.contextUsage.
        session.receive("session_state", [[
            "model": "anthropic:claude-sonnet-4-6",
            "effort": "high",
            "context": "",
            "startup_pending": false,
        ]], [:])
        #expect(pane.contextUsage == "")
    }

    // MARK: - Interactive Peek Controller

    @Test @MainActor func peekEngagePinsAndPromoteToLivePreservesFocus() {
        let controller = PCodePeekController()
        var restoredFocusCount = 0
        controller.onRestoreFocus = { restoredFocusCount += 1 }

        let closed = PCodePeekTarget(
            sessionID: "s-closed",
            title: "Closed",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: false,
            paneID: nil,
            info: nil
        )
        controller.peekFromMenu(closed)
        #expect(controller.isShowing)
        #expect(controller.pinned)

        let liveID = UUID()
        let live = PCodePeekTarget(
            sessionID: "s-closed",
            title: "Closed",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: true,
            paneID: liveID,
            info: nil
        )
        controller.promoteToLive(live)
        #expect(controller.target?.isOpen == true)
        #expect(controller.target?.paneID == liveID)
        #expect(controller.pinned == true)
        #expect(restoredFocusCount == 0)

        controller.engage()
        #expect(controller.pinned == true)
    }

    @Test @MainActor func peekTargetMirrorTracksSessionsAndTasksWithoutSpuriousInitEmit() {
        let controller = PCodePeekController()
        let mirror = PCodePeekTargetMirror(peek: controller)

        var emissions = 0
        let cancellable = mirror.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        #expect(mirror.target == nil)
        #expect(emissions == 0)

        let closed = PCodePeekTarget(
            sessionID: "s-1",
            title: "Closed",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: false,
            paneID: nil,
            info: nil
        )
        controller.peekFromMenu(closed)
        #expect(emissions == 1)
        #expect(mirror.isPeeked(paneID: nil, sessionID: "s-1", selectedPaneID: nil))
        #expect(!mirror.isPeeked(paneID: nil, sessionID: "s-2", selectedPaneID: nil))

        let paneID = UUID()
        let live = PCodePeekTarget(
            sessionID: "s-1",
            title: "Closed",
            subtitle: nil,
            directory: "/tmp/proj",
            turnsHint: 1,
            updatedDate: nil,
            isOpen: true,
            paneID: paneID,
            info: nil
        )
        controller.promoteToLive(live)
        #expect(emissions == 2)
        #expect(mirror.isPeeked(paneID: paneID, sessionID: "s-1", selectedPaneID: nil))
        #expect(!mirror.isPeeked(paneID: paneID, sessionID: "s-1", selectedPaneID: paneID))

        let task = PCodeTask(id: "t-1", title: "Fix outline", body: "")
        controller.peekFromMenu(.task(task, projectPath: "/tmp/proj"))
        #expect(emissions == 3)
        #expect(mirror.isPeeked(taskID: "t-1", projectPath: "/tmp/proj"))
        #expect(!mirror.isPeeked(taskID: "t-1", projectPath: "/tmp/other"))
        #expect(!mirror.isPeeked(paneID: paneID, sessionID: "s-1", selectedPaneID: nil))

        controller.dismiss(restoreFocus: false)
        #expect(emissions == 4)
        #expect(controller.target == nil)
        #expect(mirror.target == nil)
        #expect(!mirror.isPeeked(taskID: "t-1", projectPath: "/tmp/proj"))
    }

    // MARK: - Model teams: SessionInfo, LoadCache, Seed, Composer & Pane

    @Test func sessionInfoAndLoadCachePersistTeam() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsRoot = root.appendingPathComponent("sessions", isDirectory: true)
        let indexURL = root.appendingPathComponent("session-index.json")
        let duo = PCodeModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )

        try writeJSON([
            "id": "sess-team",
            "workspace": "/tmp/demo",
            "updated": "2026-12-01T10:00:00Z",
            "turns": 3,
            "model": "claude:claude-opus-4-6",
            "team": [
                "name": "duo",
                "lead": "claude:claude-opus-4-6",
                "worker": "openai-codex:gpt-5.4",
            ],
        ], to: sessionsRoot.appendingPathComponent("sess-team/session.json"))

        let first = PCodeSessionInfo.LoadCache(indexURL: indexURL, persistingFor: sessionsRoot)
        let loaded1 = first.infos(root: sessionsRoot)
        first.flush()
        #expect(loaded1.count == 1)
        #expect(loaded1[0].team == duo)

        let second = PCodeSessionInfo.LoadCache(indexURL: indexURL, persistingFor: sessionsRoot)
        let loaded2 = second.infos(root: sessionsRoot)
        #expect(second.decodes == 0)
        #expect(loaded2.count == 1)
        #expect(loaded2[0].team == duo)

        // Malformed team in session.json degrades gracefully to nil instead of failing decode.
        let malformed = try decodeSessionInfo([
            "id": "sess-bad-team",
            "workspace": "/tmp/demo",
            "updated": "2026-12-01T10:00:00Z",
            "turns": 1,
            "team": ["name": "", "lead": "claude:a", "worker": "openai:b"],
        ])
        #expect(malformed.team == nil)
    }

    @Test func seedResolvesTeamFromSavedInfoAndLayeredPreferences() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let cfg = root.appendingPathComponent("config", isDirectory: true)
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let workProfileID = UUID()
        try writeJSON([
            "profiles": [
                ["id": PCodeProfile.defaultID.uuidString, "name": "Default", "directories": []],
                ["id": workProfileID.uuidString, "name": "Work", "directories": [workspace.path]],
            ],
            "project_overrides": [String: String](),
        ], to: cfg.appendingPathComponent("profiles.json"))

        try writeJSON([
            "version": 1,
            "teams": [
                "duo": [
                    "lead": "claude:claude-opus-4-6",
                    "worker": "openai-codex:gpt-5.4",
                ],
                "fast": [
                    "lead": "openai:gpt-5",
                    "worker": "chain:cheap",
                ],
            ],
        ], to: cfg.appendingPathComponent("teams.json"))

        try writeJSON([
            "model": "claude:claude-opus-4-6",
            "team": "duo",
            "model_efforts": [
                "claude:claude-opus-4-6": "high",
                "openai:gpt-5": "xhigh",
            ],
        ], to: cfg.appendingPathComponent("preferences.json"))

        // Profile clears team with null -> fresh session has no team.
        try writeJSON([
            "model": "openai:gpt-5",
            "team": NSNull(),
        ], to: cfg.appendingPathComponent("profiles/\(workProfileID.uuidString.lowercased())/preferences.json"))

        // Project sets team "fast" -> trusted-project-only!
        try writeJSON([
            "model": "openai:gpt-5",
            "team": "fast",
        ], to: workspace.appendingPathComponent(".pcode/preferences.json"))

        let untrusted = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in false }
        )
        #expect(untrusted.model == "openai:gpt-5")
        #expect(untrusted.team == nil)
        #expect(untrusted.effort == "xhigh")

        let trusted = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in true }
        )
        #expect(trusted.model == "openai:gpt-5")
        #expect(trusted.team == PCodeModelTeamInfo(name: "fast", lead: "openai:gpt-5", worker: "chain:cheap"))
        #expect(trusted.effort == "xhigh")

        // A trusted project that overrides only `model` drops any lower-layer `team`.
        try writeJSON([
            "model": "claude:claude-opus-4-6",
            "team": "duo",
        ], to: cfg.appendingPathComponent("preferences.json"))
        let plainModelRepo = root.appendingPathComponent("plain-model-repo", isDirectory: true)
        try FileManager.default.createDirectory(
            at: plainModelRepo.appendingPathComponent(".pcode", isDirectory: true),
            withIntermediateDirectories: true
        )
        try writeJSON(
            ["model": "openai:gpt-5.4"],
            to: plainModelRepo.appendingPathComponent(".pcode/preferences.json")
        )
        let projectPlain = PCodeSessionSeed.load(
            directory: plainModelRepo.path,
            projectPath: plainModelRepo.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in true }
        )
        #expect(projectPlain.model == "openai:gpt-5.4")
        #expect(projectPlain.team == nil)

        // Default profile with only "team" set (no "model") expands to team.lead and computes lead effort.
        let otherRepo = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRepo, withIntermediateDirectories: true)
        try writeJSON([
            "team": "duo",
            "model_efforts": ["claude:claude-opus-4-6": "high"],
        ], to: cfg.appendingPathComponent("preferences.json"))
        let teamOnly = PCodeSessionSeed.load(
            directory: otherRepo.path,
            projectPath: otherRepo.path,
            info: nil,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in false }
        )
        #expect(teamOnly.model == "claude:claude-opus-4-6")
        #expect(teamOnly.team == PCodeModelTeamInfo(name: "duo", lead: "claude:claude-opus-4-6", worker: "openai-codex:gpt-5.4"))
        #expect(teamOnly.effort == "high")

        // Resumed session keeps its recorded team, or nil if it ran on a plain model.
        let resumedWithTeam = try decodeSessionInfo([
            "id": "s-team",
            "workspace": otherRepo.path,
            "updated": "2026-12-01T00:00:00Z",
            "turns": 2,
            "model": "openai:gpt-5",
            "team": ["name": "fast", "lead": "openai:gpt-5", "worker": "chain:cheap"],
        ])
        let seedResumed = PCodeSessionSeed.load(
            directory: otherRepo.path,
            projectPath: otherRepo.path,
            info: resumedWithTeam,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in false }
        )
        #expect(seedResumed.model == "openai:gpt-5")
        #expect(seedResumed.team == PCodeModelTeamInfo(name: "fast", lead: "openai:gpt-5", worker: "chain:cheap"))

        let resumedPlain = try decodeSessionInfo([
            "id": "s-plain",
            "workspace": otherRepo.path,
            "updated": "2026-12-01T00:00:00Z",
            "turns": 2,
            "model": "claude:claude-opus-4-6",
        ])
        let seedPlain = PCodeSessionSeed.load(
            directory: otherRepo.path,
            projectPath: otherRepo.path,
            info: resumedPlain,
            configDir: cfg,
            environment: [:],
            isFolderTrusted: { _ in false }
        )
        #expect(seedPlain.model == "claude:claude-opus-4-6")
        #expect(seedPlain.team == nil)
    }

    @Test @MainActor func composerHandlesTeamSelectionDiskSyncAndConductorExclusion() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let duo = PCodeModelTeamInfo(
            name: "duo",
            lead: "claude:claude-opus-4-6",
            worker: "openai-codex:gpt-5.4"
        )
        let fast = PCodeModelTeamInfo(
            name: "fast",
            lead: "openai:gpt-5",
            worker: "chain:cheap"
        )
        let store = PCodeCatalogStore(directory: dir.appendingPathComponent("catalog"))
        store.save(
            PCodeCommandCatalog.Snapshot(
                models: ["team:stale", "chain:cheap", "claude:claude-opus-4-6", "openai:gpt-5"],
                teams: [duo]
            ),
            workspace: dir.path
        )

        var diskTeams: [PCodeModelTeamInfo]? = [duo, fast]
        let seed = PCodeSessionSeed(
            model: "claude:claude-opus-4-6",
            team: duo,
            effort: "high"
        )
        let session = PCodeComposerSession(
            directory: dir.path,
            resumeSessionID: "sess-team",
            launchHostID: "deadbeef",
            seed: seed,
            catalogStore: store,
            history: PCodePromptHistory(drafts: nil),
            loadDiskTeams: { diskTeams }
        )
        defer { session.stop() }
        let pane = PCodeSessionPane(
            composer: session,
            directory: dir.path,
            projectPath: dir.path,
            sessionID: "sess-team"
        )

        #expect(session.state.team == duo)
        #expect(pane.team == duo)
        // Disk teams replace stale catalog teams and lead ahead of chains & models.
        #expect(session.cachedTeams() == [duo, fast])
        #expect(session.cachedModelChoices() == [
            "team:duo", "team:fast", "chain:cheap", "claude:claude-opus-4-6", "openai:gpt-5",
        ])

        // Startup-pending session_state without team preserves seeded team when model matches.
        session.receive("session_state", [[
            "model": "claude:claude-opus-4-6",
            "team": NSNull(),
            "effort": "default",
            "startup_pending": true,
            "commands": [],
            "models": [],
        ]], [:])
        #expect(session.state.team == duo)
        #expect(pane.team == duo)

        // Switching from `team:duo` back to its own lead model is NOT a no-op!
        session.selectModel("claude:claude-opus-4-6")
        #expect(session.state.model == "claude:claude-opus-4-6")
        #expect(session.state.team == nil)
        #expect(session.pendingModel == "claude:claude-opus-4-6")
        #expect(pane.team == nil)

        // Picking `team:fast` sets lead model and team optimistically and queues `/model team:fast`.
        session.selectModel("team:fast")
        #expect(session.state.model == "openai:gpt-5")
        #expect(session.state.team == fast)
        #expect(session.pendingModel == "team:fast")
        #expect(pane.team == fast)

        // Deleting all teams on disk (`[]`) immediately drops teams from cachedTeams,
        // while keeping the active team row visible if still selected.
        diskTeams = []
        #expect(session.cachedTeams().isEmpty)
        #expect(session.cachedModelChoices().first == "team:fast")
        #expect(!session.cachedModelChoices().contains("team:duo"))

        // Absent disk file (`nil`) falls back to catalog snapshot teams.
        diskTeams = nil
        #expect(session.cachedTeams() == [duo])

        // Conductor ignores seeded teams and excludes `team:` from choices and selection.
        let conductor = PCodeComposerSession(
            directory: dir.path,
            resumeSessionID: nil,
            launchHostID: "cafebabe",
            seed: seed,
            catalogStore: store,
            history: PCodePromptHistory(drafts: nil),
            isConductor: true,
            loadDiskTeams: { [duo, fast] }
        )
        defer { conductor.stop() }
        #expect(conductor.state.team == nil)
        #expect(!conductor.cachedModelChoices().contains { $0.hasPrefix("team:") })
        conductor.selectModel("team:fast")
        #expect(conductor.state.team == nil)
        #expect(conductor.pendingModel == nil)

        // Model pill tooltip formatting for team and team+fallback.
        #expect(
            PCodeNativeSessionPaneContent.modelPillTooltip(
                model: "claude:claude-opus-4-6",
                team: duo,
                rateLimitFallbackFrom: "",
                interactive: true
            ) == "Team team:duo: claude:claude-opus-4-6 → openai-codex:gpt-5.4 — click to change model (⌘L / /model)"
        )
        #expect(
            PCodeNativeSessionPaneContent.modelPillTooltip(
                model: "antigravity:gemini-4-neon",
                team: duo,
                rateLimitFallbackFrom: "claude:claude-opus-4-6",
                interactive: true
            ).contains("team:duo")
        )
    }
}
