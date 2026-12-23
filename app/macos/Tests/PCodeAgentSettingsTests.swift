import Foundation
import Testing
@testable import Pcode

struct PCodeAgentSettingsTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-agent-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func sharedRawReadAndSetPreservesUnknownKeysAndSupportsNilGlobal() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(PCodeAgentSettings.read(directory: dir).isEmpty)

        // Clearing an absent key on a missing file must be a no-op and not create agents.json.
        try PCodeAgentSettings.set("usage", value: nil, directory: dir)
        let target = PCodeAgentSettings.url(directory: dir)
        #expect(!FileManager.default.fileExists(atPath: target.path))

        // Seed unknown keys and verify set/clear preserve them verbatim.
        let initial = #"{"custom_flag":true,"nested":{"k":"v"},"usage":"auto"}"#
        try Data(initial.utf8).write(to: target)

        try PCodeAgentSettings.set("model", value: "claude:claude-sonnet-5", directory: dir)
        try PCodeAgentSettings.set("usage", value: "prefer", directory: dir)
        let afterSet = PCodeAgentSettings.read(directory: dir)
        #expect(afterSet["usage"] as? String == "prefer")
        #expect(afterSet["model"] as? String == "claude:claude-sonnet-5")
        #expect(afterSet["custom_flag"] as? Bool == true)
        #expect((afterSet["nested"] as? [String: String])?["k"] == "v")

        // Clearing a key removes only that key while keeping other known and unknown keys.
        try PCodeAgentSettings.set("usage", value: nil, directory: dir)
        let afterClear = PCodeAgentSettings.read(directory: dir)
        #expect(afterClear["usage"] == nil)
        #expect(afterClear["model"] as? String == "claude:claude-sonnet-5")
        #expect(afterClear["custom_flag"] as? Bool == true)

        // directory == nil resolves against config_dir() (PCODE_CONFIG_DIR).
        let globalDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: globalDir) }
        let env = ["PCODE_CONFIG_DIR": globalDir.path]
        try PCodeAgentSettings.set("usage", value: "off", directory: nil, environment: env)
        let globalRaw = PCodeAgentSettings.read(directory: nil, environment: env)
        #expect(globalRaw["usage"] as? String == "off")
        #expect(FileManager.default.fileExists(atPath: globalDir.appendingPathComponent("agents.json").path))
    }

    @Test func malformedFileThrowsOnSetAndNeverWipesExistingContent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = PCodeAgentSettings.url(directory: dir)
        let corrupt = "{not valid json"
        try Data(corrupt.utf8).write(to: target)

        #expect(PCodeAgentSettings.read(directory: dir).isEmpty)
        #expect(throws: Error.self) {
            _ = try PCodeAgentSettings.readStrict(directory: dir)
        }
        #expect(throws: Error.self) {
            try PCodeAgentSettings.set("usage", value: "off", directory: dir)
        }
        #expect(try String(contentsOf: target, encoding: .utf8) == corrupt)

        // Non-JSON values must throw rather than aborting inside JSONSerialization.
        let cleanDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: cleanDir) }
        #expect(throws: PCodeAgentSettingsError.invalidValue("bad")) {
            try PCodeAgentSettings.set("bad", value: Date(), directory: cleanDir)
        }
    }

    @Test func typedParsingAppliesDefaultsAndRejectsBooleansAndTeams() {
        let defaults = PCodeAgentSettings(raw: [:])
        #expect(defaults.usage == .auto)
        #expect(defaults.model == .same)
        #expect(defaults.maxConcurrent == 10)
        #expect(defaults.tokenBudget == 0)
        #expect(defaults.allowedModels.isEmpty)
        #expect(!defaults.hasAnyExplicitSetting)
        #expect(defaults.workerEffort == "default")

        let quirky = PCodeAgentSettings(raw: [
            "usage": "bogus",
            "model": "team:duo",
            "max_concurrent": true,
            "token_budget": -100,
            "allowed_models": [
                "team:duo",
                "claude:claude-sonnet-5",
                "claude:claude-sonnet-5",
                "bad spec with space",
                "antigravity:gemini-4-neon",
                42,
            ],
        ])
        #expect(quirky.usage == .auto)
        #expect(!quirky.hasExplicitUsage)
        #expect(quirky.model == .same)
        #expect(!quirky.hasExplicitModel)
        #expect(quirky.maxConcurrent == 10)
        #expect(!quirky.hasExplicitMaxConcurrent)
        #expect(quirky.tokenBudget == 0)
        #expect(!quirky.hasExplicitTokenBudget)
        #expect(quirky.allowedModels == ["claude:claude-sonnet-5", "antigravity:gemini-4-neon"])
        #expect(quirky.isModelRestricted)
    }

    @Test func sessionOverridesInheritMissingKeysFromGlobal() throws {
        let globalDir = try makeTempDir()
        let sessionDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: globalDir)
            try? FileManager.default.removeItem(at: sessionDir)
        }

        try PCodeAgentSettings.set("usage", value: "prefer", directory: globalDir)
        try PCodeAgentSettings.set("model", value: "claude:claude-sonnet-5", directory: globalDir)
        try PCodeAgentSettings.set("max_concurrent", value: 6, directory: globalDir)
        try PCodeAgentSettings.set("token_budget", value: 500_000, directory: globalDir)
        try PCodeAgentSettings.set("allowed_models", value: ["claude:claude-sonnet-5"], directory: globalDir)

        try PCodeAgentSettings.set("usage", value: "off", directory: sessionDir)

        let overridden = PCodeAgentSettings.loadEffective(
            sessionDirectory: sessionDir,
            globalDirectory: globalDir
        )
        #expect(overridden.usage == .off)
        #expect(overridden.model == .fixed("claude:claude-sonnet-5"))
        #expect(overridden.maxConcurrent == 6)
        #expect(overridden.tokenBudget == 500_000)
        #expect(overridden.allowedModels == ["claude:claude-sonnet-5"])

        // Clearing the session override restores inheritance from global.
        try PCodeAgentSettings.set("usage", value: nil, directory: sessionDir)
        let inherited = PCodeAgentSettings.loadEffective(
            sessionDirectory: sessionDir,
            globalDirectory: globalDir
        )
        #expect(inherited.usage == .prefer)
        #expect(inherited.model == .fixed("claude:claude-sonnet-5"))
    }

    @Test func tokenBudgetParsingAndFormattingRoundTrip() {
        #expect(PCodeAgentSettings.parseTokenBudget("") == 0)
        #expect(PCodeAgentSettings.parseTokenBudget("0") == 0)
        #expect(PCodeAgentSettings.parseTokenBudget("Unlimited") == 0)
        #expect(PCodeAgentSettings.parseTokenBudget("off") == 0)
        #expect(PCodeAgentSettings.parseTokenBudget("250000") == 250_000)
        #expect(PCodeAgentSettings.parseTokenBudget("250_000") == 250_000)
        #expect(PCodeAgentSettings.parseTokenBudget("250,000") == 250_000)
        #expect(PCodeAgentSettings.parseTokenBudget("250k") == 250_000)
        #expect(PCodeAgentSettings.parseTokenBudget("1.5M") == 1_500_000)

        #expect(PCodeAgentSettings.parseTokenBudget("-100") == nil)
        #expect(PCodeAgentSettings.parseTokenBudget("1.5") == nil)
        #expect(PCodeAgentSettings.parseTokenBudget("abc") == nil)
        #expect(PCodeAgentSettings.parseTokenBudget("1e5k") == nil)
        #expect(PCodeAgentSettings.parseTokenBudget("k") == nil)

        #expect(PCodeAgentSettings.formatTokenBudget(0) == "")
        #expect(PCodeAgentSettings.displayTokenBudget(0) == "Unlimited")
        for sample in [50_000, 250_000, 1_000_000, 1_500_000, 123_456] {
            let formatted = PCodeAgentSettings.formatTokenBudget(sample)
            #expect(PCodeAgentSettings.parseTokenBudget(formatted) == sample)
        }
    }

    @Test func workerModelValidationRejectsTeamsAndInvalidSpecs() {
        #expect(PCodeAgentSettings.isValidWorkerModelSpec("claude:claude-sonnet-5"))
        #expect(PCodeAgentSettings.isValidWorkerModelSpec("antigravity:gemini-4-neon"))
        #expect(PCodeAgentSettings.isValidWorkerModelSpec("claude@work:claude-opus-5-5"))
        #expect(PCodeAgentSettings.isValidWorkerModelSpec("chain:fast"))

        #expect(!PCodeAgentSettings.isValidWorkerModelSpec(""))
        #expect(!PCodeAgentSettings.isValidWorkerModelSpec("same"))
        #expect(!PCodeAgentSettings.isValidWorkerModelSpec("auto"))
        #expect(!PCodeAgentSettings.isValidWorkerModelSpec("team:duo"))
        #expect(!PCodeAgentSettings.isValidWorkerModelSpec("unknown-provider:model"))
        #expect(!PCodeAgentSettings.isValidWorkerModelSpec("claude:has space"))

        #expect(PCodeAgentSettings.isStoredWorkerModelSpec("chain:fast"))
        #expect(PCodeAgentSettings.isStoredWorkerModelSpec("openrouter:anthropic/claude-sonnet-5"))
        #expect(!PCodeAgentSettings.isStoredWorkerModelSpec("TEAM:duo"))
        #expect(!PCodeAgentSettings.isStoredWorkerModelSpec("CHAIN:fast"))
        #expect(!PCodeAgentSettings.isStoredWorkerModelSpec("claude@:model"))
        #expect(!PCodeAgentSettings.isStoredWorkerModelSpec("@work:model"))
    }

    /// Worker models accept exactly what the core's `validate_model_member` does.
    @Test func workerSpecsMatchTheCoreValidator() {
        for good in [
            "claude:claude-opus-5-5", "chain:fast", "claude@work:claude-opus-5-5",
            "claude@*:claude-opus-5-5", "ollama:llama3:8b",
        ] {
            #expect(PCodeAgentSettings.isWorkerSpec(good), "\(good)")
        }
        for bad in [
            "", "same", "auto", "team:duo", "TEAM:duo", "CHAIN:fast", "chain:", "chain:bad name",
            "unknown-provider:model", "claude@:model", "@work:model", "claude@bad.profile:model",
            "claude:", "bare",
        ] {
            #expect(!PCodeAgentSettings.isWorkerSpec(bad), "\(bad)")
        }
    }

    @Test @MainActor func writesPreserveSlashesAndResetDefaultsIsNoOpWhenMissing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = PCodeAgentSettings.url(directory: dir)
        let lockPath = target.path + ".lock"
        let store = PCodeAgentSettingsStore(directory: dir)
        store.resetDefaults()
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(!FileManager.default.fileExists(atPath: lockPath))

        try PCodeAgentSettings.set("model", value: "openrouter:anthropic/claude-sonnet-5", directory: dir)
        let rawText = try String(contentsOf: target, encoding: .utf8)
        #expect(rawText.contains("openrouter:anthropic/claude-sonnet-5"))
        #expect(!rawText.contains("\\/"))
    }

    @Test @MainActor func storeNeverOptsIntoCrossProviderRoutingAndPreservesUnknownKeysOnReset() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let routing = PCodeImplementationRouting(directory: dir)
        let store = PCodeAgentSettingsStore(directory: dir)

        // Initializing neither writes files nor enables cross-provider routing.
        #expect(routing.mode == "off")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("agents.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("implementation-routing.json").path))

        // Preserve an unknown key alongside managed edits.
        try PCodeAgentSettings.set("future_key", value: "keep-me", directory: dir)
        store.reload()

        store.setUsage(.prefer)
        store.setModel(.same)
        store.setMaxConcurrent(0)
        store.setTokenBudget(250_000)
        #expect(store.addAllowedModel("claude:claude-sonnet-5"))
        #expect(!store.addAllowedModel("team:duo"))

        // Same as lead must NOT turn on quota spill.
        #expect(routing.mode == "off")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("implementation-routing.json").path))

        // Pinning a fixed model outside allowed_models flags the mismatch.
        store.setModel(.fixed("antigravity:gemini-4-neon"))
        #expect(store.settings.fixedModelOutsideAllowedList)

        store.setModel(.same)
        #expect(!store.settings.fixedModelOutsideAllowedList)

        store.setWorkerEffort("low")
        #expect(store.settings.workerEffort == "low")

        // Resetting clears managed keys while keeping unknown keys intact.
        store.resetDefaults()
        #expect(!store.settings.hasAnyExplicitSetting)
        #expect(store.settings.usage == .auto)
        #expect(store.settings.model == .same)
        #expect(store.settings.maxConcurrent == PCodeAgentSettings.defaultMaxConcurrent)
        #expect(store.settings.tokenBudget == 0)
        #expect(store.settings.allowedModels.isEmpty)

        let rawAfterReset = PCodeAgentSettings.read(directory: dir)
        #expect(rawAfterReset["future_key"] as? String == "keep-me")
        #expect(rawAfterReset["usage"] == nil)
        #expect(rawAfterReset["model"] == nil)
        #expect(rawAfterReset["max_concurrent"] == nil)
        #expect(rawAfterReset["token_budget"] == nil)
        #expect(rawAfterReset["allowed_models"] == nil)
        #expect(rawAfterReset["worker_effort"] == nil)
    }

    @Test @MainActor func workerEffortRoundTripsAndSteps() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PCodeAgentSettingsStore(directory: dir)
        store.setWorkerEffort("low")
        #expect(PCodeAgentSettings.read(directory: dir)["worker_effort"] as? String == "low")
        #expect(store.settings.hasAnyExplicitSetting)
        // Unknown levels never reach the file, nor survive a read.
        store.setWorkerEffort("max")
        #expect(store.settings.workerEffort == "low")
        #expect(PCodeAgentSettings(raw: ["worker_effort": "max"]).workerEffort == "default")
        store.setWorkerEffort("default")
        #expect(PCodeAgentSettings.read(directory: dir)["worker_effort"] == nil)

        // From the model's own, up is High and down Low; the ends clamp.
        #expect(PCodeAgentSettings.steppedWorkerEffort("default", up: true) == "high")
        #expect(PCodeAgentSettings.steppedWorkerEffort("default", up: false) == "low")
        #expect(PCodeAgentSettings.steppedWorkerEffort("low", up: false) == "low")
        #expect(PCodeAgentSettings.steppedWorkerEffort("high", up: true) == "xhigh")
        #expect(!PCodeAgentSettings.takesWorkerEffort("chain:fast"))
        #expect(PCodeAgentSettings.takesWorkerEffort("claude:claude-opus-5-5"))
    }

    /// The per-lead pairings of older files are the core's to migrate; the app ignores them.
    @Test func olderFilesReadAsSameAsLead() {
        let settings = PCodeAgentSettings(raw: [
            "model": "auto", "workers": ["claude:claude-fable-5-2": "claude:claude-opus-5-5"],
        ])
        #expect(settings.model == .same)
        #expect(!settings.fixedModelOutsideAllowedList)
    }

    @Test func legacyRoutingTabNormalizesToAgents() {
        #expect(PCodeAgentSettings.normalizedSettingsTab("routing") == PCodeAgentsSettingsPane.tab)
        #expect(PCodeAgentSettings.normalizedSettingsTab("agents") == "agents")
        #expect(PCodeAgentSettings.normalizedSettingsTab("general") == "general")
    }
}
