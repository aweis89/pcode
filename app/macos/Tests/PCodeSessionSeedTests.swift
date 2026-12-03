import Foundation
import Testing
@testable import Ghostty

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

    @Test func sessionInfoDecodesModelAndContextWithLegacyFallback() throws {
        let legacy = try decodeSessionInfo([
            "id": "s1",
            "workspace": "/tmp/proj",
            "updated": "2026-12-01T00:00:00Z",
            "turns": 2,
        ])
        #expect(legacy.model == nil)
        #expect(legacy.context == nil)

        let full = try decodeSessionInfo([
            "id": "s2",
            "workspace": "/tmp/proj",
            "updated": "2026-12-01T00:00:00Z",
            "turns": 3,
            "model": "anthropic:claude-sonnet-4-6",
            "context": "42k/200k",
        ])
        #expect(full.model == "anthropic:claude-sonnet-4-6")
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
            "context": "18k/1m",
        ], to: sessionsRoot.appendingPathComponent("sess-1/session.json"))

        let first = PCodeSessionInfo.LoadCache(indexURL: indexURL, persistingFor: sessionsRoot)
        let loaded1 = first.infos(root: sessionsRoot)
        first.flush()
        #expect(loaded1.count == 1)
        #expect(loaded1[0].model == "google:gemini-4-neon")
        #expect(loaded1[0].context == "18k/1m")

        // Second cache instance reads from persisted index without re-decoding session.json.
        let second = PCodeSessionInfo.LoadCache(indexURL: indexURL, persistingFor: sessionsRoot)
        let loaded2 = second.infos(root: sessionsRoot)
        #expect(second.decodes == 0)
        #expect(loaded2.count == 1)
        #expect(loaded2[0].model == "google:gemini-4-neon")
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
            "context": " · 24k/200k",
        ])
        let resumed = PCodeSessionSeed.load(
            directory: workspace.path,
            projectPath: workspace.path,
            info: savedInfo,
            configDir: cfg,
            environment: ["PCODE_MODEL": "openai:gpt-5"],
            isFolderTrusted: { _ in true }
        )
        #expect(resumed.model == "anthropic:claude-sonnet-4-6")
        #expect(resumed.context == "24k/200k")
        #expect(resumed.effort == "xhigh")
    }

    @Test func effortCapabilityDetection() {
        #expect(PCodeSessionSeed.supportsEffort(model: "openai:gpt-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "openai-codex:gpt-5-codex"))
        #expect(PCodeSessionSeed.supportsEffort(model: "anthropic:claude-opus-4-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "claude:claude-sonnet-4-6"))
        #expect(PCodeSessionSeed.supportsEffort(model: "anthropic:claude-opus-5-5"))
        #expect(PCodeSessionSeed.supportsEffort(model: "google:gemini-2.5-pro"))
        #expect(PCodeSessionSeed.supportsEffort(model: "google:gemini-4-neon"))
        #expect(PCodeSessionSeed.supportsEffort(model: "antigravity:gemini-4-neon"))

        #expect(!PCodeSessionSeed.supportsEffort(model: "anthropic:claude-haiku-4-5"))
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
                "alpha": ["url": "https://alpha.example.com/mcp", "enabled": true, "oauth": true],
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

        let seed = PCodeSessionSeed(
            model: "anthropic:claude-sonnet-4-6",
            effort: "medium",
            context: "12k/200k",
            sandbox: PCodeSandboxState(enabled: true, defaultEnabled: true),
            sendMode: "queue",
            mcp: nil,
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
        #expect(session.state.effort == "medium")
        #expect(session.state.context == "12k/200k")
        #expect(session.sendMode == "queue")
        #expect(session.sandboxState.enabled == true)
        #expect(session.cachedModelChoices().first == "anthropic:claude-sonnet-4-6")
        #expect(session.cachedModelChoices().contains("openai:gpt-5"))

        // Pre-attach effort change updates optimistically and queues pendingEffort.
        session.setEffort("high")
        #expect(session.state.effort == "high")
        #expect(session.pendingEffort == "high")

        // Pre-attach adjustEffort steps cleanly.
        session.adjustEffort(1)
        #expect(session.state.effort == "xhigh")
        #expect(session.pendingEffort == "xhigh")

        // Pre-attach model pick updates model, clears stale pendingEffort, records pendingModel.
        session.selectModel("openai:gpt-5")
        #expect(session.state.model == "openai:gpt-5")
        #expect(session.pendingModel == "openai:gpt-5")
        #expect(session.pendingEffort == nil)

        // Startup-pending session_state with empty fields does not wipe seeded/pending values.
        session.receive("session_state", [[
            "model": "",
            "effort": "",
            "context": "",
            "startup_pending": true,
            "commands": [],
            "models": [],
        ]], [:])
        #expect(session.state.model == "openai:gpt-5")
        #expect(session.state.context == "12k/200k")
        #expect(session.completion.catalog.snapshot.models.contains("openai:gpt-5"))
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
}
