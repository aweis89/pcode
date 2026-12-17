import Foundation
import Testing
@testable import Ghostty

/// Focused tests for the composer's session Agents control: policy resolution,
/// saved session directory safety (never writing global), pill display, worker controls,
/// and host `session_directory` decoding.
extension PCodeComposerTests {
    private final class MockAgentSettingsStore {
        var global: [String: Any]
        var sessions: [URL: [String: Any]]
        private(set) var writes: [(key: String, value: Any?, directory: URL?)] = []

        init(global: [String: Any] = [:], sessions: [URL: [String: Any]] = [:]) {
            self.global = global
            self.sessions = sessions
        }

        var io: PCodeSessionAgentSettingsIO {
            PCodeSessionAgentSettingsIO(
                read: { [self] directory in
                    guard let directory else { return self.global }
                    return self.sessions[directory.standardizedFileURL] ?? [:]
                },
                set: { [self] key, value, directory in
                    self.writes.append((key: key, value: value, directory: directory))
                    if let directory {
                        let keyURL = directory.standardizedFileURL
                        var current = self.sessions[keyURL] ?? [:]
                        if let value {
                            current[key] = value
                        } else {
                            current.removeValue(forKey: key)
                        }
                        self.sessions[keyURL] = current
                    } else {
                        if let value {
                            self.global[key] = value
                        } else {
                            self.global.removeValue(forKey: key)
                        }
                    }
                }
            )
        }
    }

    private func makeTempDirectory(prefix: String = "pcode-agents-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func routingOnlyChangesTheImplicitWorkerDefault() {
        let inherited = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: [:], routingEnabled: true)
        #expect(inherited.effectiveModel == .auto)
        let pinned = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": "same"], sessionRaw: [:], routingEnabled: true)
        #expect(pinned.effectiveModel == .same)
        let local = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: [:], sessionRaw: ["model": "same"], routingEnabled: true)
        #expect(local.effectiveModel == .same)
    }

    @Test func agentPolicyResolutionInheritsGlobalAndAppliesSessionOverrides() {
        let defaults = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: [:])
        #expect(defaults.globalUsage == .auto)
        #expect(defaults.sessionUsageOverride == nil)
        #expect(defaults.effectiveUsage == .auto)
        #expect(defaults.globalModel == .same)
        #expect(defaults.sessionModelOverride == nil)
        #expect(defaults.effectiveModel == .same)
        #expect(defaults.allowedModels.isEmpty)
        #expect(defaults.maxConcurrent == 10)
        #expect(defaults.tokenBudget == 0)
        #expect(!defaults.hasSessionOverride)

        let inherited = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: [
                "usage": "PREFER",
                "model": "claude:claude-sonnet-5",
                "allowed_models": ["claude:claude-sonnet-5", "antigravity:gemini-4-neon", "claude:claude-sonnet-5"],
                "max_concurrent": 5,
                "token_budget": 120_000,
            ],
            sessionRaw: [:]
        )
        #expect(inherited.effectiveUsage == .prefer)
        #expect(inherited.usageOverride == .inherit)
        #expect(inherited.effectiveModel == .fixed("claude:claude-sonnet-5"))
        #expect(inherited.modelOverride == .inherit)
        #expect(inherited.effectiveModelKind == .fixed)
        #expect(inherited.modelSelection(inherited.globalModel) == .inherit)
        #expect(inherited.allowedModels == ["claude:claude-sonnet-5", "antigravity:gemini-4-neon"])
        #expect(inherited.maxConcurrent == 5)
        #expect(inherited.tokenBudget == 120_000)
        #expect(!inherited.hasSessionOverride)

        let overridden = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["usage": "prefer", "model": "auto"],
            sessionRaw: ["usage": "off", "model": "same"]
        )
        #expect(overridden.globalUsage == .prefer)
        #expect(overridden.sessionUsageOverride == .off)
        #expect(overridden.effectiveUsage == .off)
        #expect(overridden.usageOverride == .mode(.off))
        #expect(overridden.globalModel == .auto)
        #expect(overridden.sessionModelOverride == .same)
        #expect(overridden.effectiveModel == .same)
        #expect(overridden.modelOverride == .same)
        #expect(overridden.effectiveModelKind == .same)
        #expect(overridden.modelSelection(.auto) == .inherit)
        #expect(overridden.modelSelection(.same) == .same)
        #expect(overridden.usageSelection(.prefer) == .inherit)
        #expect(overridden.usageSelection(.auto) == .mode(.auto))
        #expect(overridden.hasSessionOverride)

        // Unknown usage strings, team specs, and non-integer numbers safely fall back.
        let invalid = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: [
                "usage": "prefer",
                "max_concurrent": true,
                "token_budget": 12.5,
                "allowed_models": ["team:duo", "claude:claude-sonnet-5"],
            ],
            sessionRaw: ["usage": "bogus", "model": "team:duo"]
        )
        #expect(invalid.effectiveUsage == .prefer)
        #expect(invalid.sessionUsageOverride == nil)
        #expect(invalid.sessionModelOverride == nil)
        #expect(invalid.maxConcurrent == 10)
        #expect(invalid.tokenBudget == 0)
        #expect(invalid.allowedModels == ["claude:claude-sonnet-5"])
    }

    @Test func savedSessionDirectoryResolutionRejectsUnsavedSymlinksAndTraversal() throws {
        let root = try makeTempDirectory(prefix: "pcode-sessions-root")
        defer { try? FileManager.default.removeItem(at: root) }

        let savedDir = root.appendingPathComponent("sess-123", isDirectory: true)
        try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)

        let customDir = try makeTempDirectory(prefix: "pcode-custom-session")
        defer { try? FileManager.default.removeItem(at: customDir) }

        // Prefers explicit host-reported session_directory over sessionsRoot/sessionID.
        let resolvedReported = PCodeSavedSessionDirectory.resolve(
            reportedDirectory: customDir.path,
            sessionID: "sess-123",
            sessionsRoot: root
        )
        #expect(resolvedReported == customDir.standardizedFileURL)

        // Falls back to sessionsRoot/<sessionID> when reportedDirectory is empty.
        let resolvedByID = PCodeSavedSessionDirectory.resolve(
            reportedDirectory: "",
            sessionID: "sess-123",
            sessionsRoot: root
        )
        #expect(resolvedByID == savedDir.standardizedFileURL)

        // Unsaved sessions return nil (never a global or workspace directory).
        #expect(
            PCodeSavedSessionDirectory.resolve(reportedDirectory: "", sessionID: nil, sessionsRoot: root) == nil
        )
        #expect(
            PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "nonexistent", sessionsRoot: root) == nil
        )

        // Path traversal in sessionID is rejected even if parent directory exists.
        #expect(
            PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "../etc", sessionsRoot: root) == nil
        )
        #expect(
            PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "a/b", sessionsRoot: root) == nil
        )

        // Symlinked session directories are rejected.
        let linkURL = root.appendingPathComponent("sess-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: savedDir)
        #expect(
            PCodeSavedSessionDirectory.resolve(reportedDirectory: linkURL.path, sessionID: nil, sessionsRoot: root) == nil
        )
        #expect(
            PCodeSavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "sess-link", sessionsRoot: root) == nil
        )
    }

    @Test func sessionAgentWritesNeverTouchGlobalWhenSessionDirectoryIsMissingOrInvalid() throws {
        let store = MockAgentSettingsStore(global: ["usage": "auto", "model": "same"])

        #expect(throws: PCodeSessionAgentWriteError.noSavedSessionDirectory) {
            try PCodeSessionAgents.writeUsage(.mode(.prefer), sessionDirectory: nil, io: store.io)
        }
        #expect(throws: PCodeSessionAgentWriteError.noSavedSessionDirectory) {
            try PCodeSessionAgents.writeModel(.auto, sessionDirectory: nil, io: store.io)
        }
        #expect(throws: PCodeSessionAgentWriteError.noSavedSessionDirectory) {
            try PCodeSessionAgents.resetSessionOverrides(sessionDirectory: nil, io: store.io)
        }

        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-missing-\(UUID().uuidString)", isDirectory: true)
        #expect(throws: PCodeSessionAgentWriteError.noSavedSessionDirectory) {
            try PCodeSessionAgents.writeUsage(.mode(.off), sessionDirectory: missingDir, io: store.io)
        }

        // Symlinked target directory is also refused.
        let realDir = try makeTempDirectory(prefix: "pcode-real-session")
        defer { try? FileManager.default.removeItem(at: realDir) }
        let symlinkDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-sym-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)
        defer { try? FileManager.default.removeItem(at: symlinkDir) }

        #expect(throws: PCodeSessionAgentWriteError.noSavedSessionDirectory) {
            try PCodeSessionAgents.writeModel(.fixed("claude:claude-sonnet-5"), sessionDirectory: symlinkDir, io: store.io)
        }

        // Zero writes must have reached the underlying settings store, and global is untouched.
        #expect(store.writes.isEmpty)
        #expect(store.global["usage"] as? String == "auto")
        #expect(store.global["model"] as? String == "same")
    }

    @Test func sessionAgentWritesTargetExactSavedSessionDirectoryAndClearOnInherit() throws {
        let sessionDir = try makeTempDirectory(prefix: "pcode-saved-session")
        defer { try? FileManager.default.removeItem(at: sessionDir) }

        let store = MockAgentSettingsStore(global: ["usage": "auto", "model": "same"])

        try PCodeSessionAgents.writeUsage(.mode(.prefer), sessionDirectory: sessionDir, io: store.io)
        try PCodeSessionAgents.writeModel(.auto, sessionDirectory: sessionDir, io: store.io)
        try PCodeSessionAgents.writeModel(
            .fixed("claude:claude-sonnet-5"),
            allowedModels: ["claude:claude-sonnet-5", "antigravity:gemini-4-neon"],
            sessionDirectory: sessionDir,
            io: store.io
        )

        var loaded = PCodeSessionAgents.loadPolicy(sessionDirectory: sessionDir, io: store.io)
        #expect(loaded.effectiveUsage == .prefer)
        #expect(loaded.sessionUsageOverride == .prefer)
        #expect(loaded.effectiveModel == .fixed("claude:claude-sonnet-5"))
        #expect(loaded.sessionModelOverride == .fixed("claude:claude-sonnet-5"))
        #expect(store.writes.allSatisfy { $0.directory?.standardizedFileURL == sessionDir.standardizedFileURL })
        #expect(store.global["usage"] as? String == "auto")
        #expect(store.global["model"] as? String == "same")

        // Clearing back to inherit passes nil value to the saved session directory (never global).
        try PCodeSessionAgents.writeUsage(.inherit, sessionDirectory: sessionDir, io: store.io)
        try PCodeSessionAgents.writeModel(.inherit, sessionDirectory: sessionDir, io: store.io)

        loaded = PCodeSessionAgents.loadPolicy(sessionDirectory: sessionDir, io: store.io)
        #expect(loaded.sessionUsageOverride == nil)
        #expect(loaded.sessionModelOverride == nil)
        #expect(loaded.effectiveUsage == .auto)
        #expect(loaded.effectiveModel == .same)
        let lastWrite = try #require(store.writes.last)
        #expect(lastWrite.directory?.standardizedFileURL == sessionDir.standardizedFileURL)
        #expect(lastWrite.value == nil)
    }

    @Test func sessionAgentWriteModelValidatesSpecsAndAllowedModels() throws {
        let sessionDir = try makeTempDirectory(prefix: "pcode-model-validation")
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let store = MockAgentSettingsStore()

        #expect(!PCodeSessionAgents.isValidFixedModelSpec(""))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("same"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("auto"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("inherit"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("team:duo"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("chain:"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("chain:bad name"))
        #expect(PCodeSessionAgents.isValidFixedModelSpec("chain:default"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("claude:"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec(":claude-sonnet-5"))
        #expect(!PCodeSessionAgents.isValidFixedModelSpec("claude:sonnet 5"))
        #expect(PCodeSessionAgents.isValidFixedModelSpec("claude:claude-sonnet-5"))
        #expect(PCodeSessionAgents.isValidFixedModelSpec("openai-codex@work:gpt-5.4"))

        #expect(throws: PCodeSessionAgentWriteError.invalidModelSpec("team:duo")) {
            try PCodeSessionAgents.writeModel(.fixed("team:duo"), sessionDirectory: sessionDir, io: store.io)
        }
        #expect(throws: PCodeSessionAgentWriteError.disallowedModel("openai:gpt-5")) {
            try PCodeSessionAgents.writeModel(
                .fixed("openai:gpt-5"),
                allowedModels: ["claude:claude-sonnet-5"],
                sessionDirectory: sessionDir,
                io: store.io
            )
        }
        #expect(store.writes.isEmpty)
    }

    @Test func candidateFixedModelsDeduplicatesAndRespectsAllowedModels() {
        let unrestricted = PCodeSessionAgents.candidateFixedModels(
            cachedModels: ["team:duo", "chain:fast", "claude:claude-sonnet-5", "openai:gpt-5.4", "invalid"],
            routingModels: ["antigravity:gemini-4-neon", "claude:claude-sonnet-5"],
            allowedModels: [],
            currentFixed: "google:gemini-2.5-pro"
        )
        #expect(unrestricted == [
            "google:gemini-2.5-pro",
            "antigravity:gemini-4-neon",
            "claude:claude-sonnet-5",
            "chain:fast",
            "openai:gpt-5.4",
        ])

        let restricted = PCodeSessionAgents.candidateFixedModels(
            cachedModels: ["openai:gpt-5.4", "claude:claude-sonnet-5"],
            routingModels: ["antigravity:gemini-4-neon"],
            allowedModels: ["claude:claude-sonnet-5"],
            currentFixed: "openai:gpt-5.4"
        )
        #expect(restricted == ["claude:claude-sonnet-5"])
    }

    @Test func agentsPillDisplayShowsUsageModeWhenIdleAndCountWhenActive() {
        let autoPolicy = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: ["usage": "auto"], sessionRaw: [:])
        let idleAuto = PCodeSessionAgentsPillDisplay.make(policy: autoPolicy, activeCount: 0)
        #expect(idleAuto.label == "Auto")
        #expect(idleAuto.icon == "person.2")
        #expect(idleAuto.tone == .normal)
        #expect(idleAuto.tooltip.contains("Auto (inherited)"))

        let offPolicy = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: ["usage": "auto"], sessionRaw: ["usage": "off"])
        let idleOff = PCodeSessionAgentsPillDisplay.make(policy: offPolicy, activeCount: 0)
        #expect(idleOff.label == "Off")
        #expect(idleOff.icon == "person.2.slash")
        #expect(idleOff.tone == .muted)
        #expect(idleOff.hasSessionOverride)

        let preferPolicy = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: ["usage": "prefer"])
        let idlePrefer = PCodeSessionAgentsPillDisplay.make(policy: preferPolicy, activeCount: 0)
        #expect(idlePrefer.label == "Prefer")
        #expect(idlePrefer.icon == "person.2.fill")
        #expect(idlePrefer.tone == .emphasized)

        let activeOne = PCodeSessionAgentsPillDisplay.make(policy: autoPolicy, activeCount: 1)
        #expect(activeOne.label == "1 agent")
        #expect(activeOne.icon == "person.2.fill")
        #expect(activeOne.tone == .active)

        let activeWaiting = PCodeSessionAgentsPillDisplay.make(policy: autoPolicy, activeCount: 2, waitingCount: 1)
        #expect(activeWaiting.label == "2 agents")
        #expect(activeWaiting.icon == "questionmark.circle.fill")
        #expect(activeWaiting.tone == .waiting)
        #expect(activeWaiting.tooltip.contains("1 waiting for answer"))
    }

    @Test func workerControlHelpersDistinguishDirectNestedAndWaitingWorkers() {
        let topLevel = PCodeInspectorAgentItem(id: "c1", workerID: "w1", role: "Explorer", status: .running)
        let nested = PCodeInspectorAgentItem(id: "c2", workerID: "w1.1", role: "Helper", status: .running)
        let waiting = PCodeInspectorAgentItem(
            id: "c3",
            workerID: "w2",
            role: "Implementer",
            status: .waiting,
            pendingQuestion: "Should I migrate the old table?"
        )
        let unnamed = PCodeInspectorAgentItem(id: "c4", workerID: nil, role: "Worker", status: .running)

        #expect(PCodeSessionAgents.canManageDirectly(topLevel, hostAttached: true))
        #expect(!PCodeSessionAgents.canManageDirectly(topLevel, hostAttached: false))
        #expect(!PCodeSessionAgents.canManageDirectly(nested, hostAttached: true))
        #expect(!PCodeSessionAgents.canManageDirectly(unnamed, hostAttached: true))
        #expect(PCodeSessionAgents.canManageDirectly(waiting, hostAttached: true))

        #expect(PCodeSessionAgents.workerSteerAction(for: topLevel) == "message")
        #expect(PCodeSessionAgents.workerSteerAction(for: waiting) == "answer")
    }

    @Test func hostClientStateDecodesSessionDirectoryAndSavingFlag() {
        var state = PCodeHostClientState()
        #expect(state.sessionDirectory.isEmpty)
        #expect(state.saving)

        state.applySession([
            "session_id": "abc123",
            "session_directory": "/tmp/pcode-sessions/abc123",
            "saving": false,
        ])
        #expect(state.sessionID == "abc123")
        #expect(state.sessionDirectory == "/tmp/pcode-sessions/abc123")
        #expect(!state.saving)
    }

    @Test func liveAgentSettingsRoundTripUsesOnlySavedSessionDirectory() throws {
        let sessionDir = try makeTempDirectory(prefix: "pcode-live-agent-settings")
        defer { try? FileManager.default.removeItem(at: sessionDir) }

        #expect(PCodeAgentSettings.read(directory: sessionDir).isEmpty)

        try PCodeSessionAgents.writeUsage(.mode(.prefer), sessionDirectory: sessionDir, io: .live)
        try PCodeSessionAgents.writeModel(.fixed("claude:claude-sonnet-5"), sessionDirectory: sessionDir, io: .live)

        let raw = PCodeAgentSettings.read(directory: sessionDir)
        #expect(raw["usage"] as? String == "prefer")
        #expect(raw["model"] as? String == "claude:claude-sonnet-5")

        try PCodeSessionAgents.resetSessionOverrides(sessionDirectory: sessionDir, io: .live)
        let cleared = PCodeAgentSettings.read(directory: sessionDir)
        #expect(cleared["usage"] == nil)
        #expect(cleared["model"] == nil)
    }
}
