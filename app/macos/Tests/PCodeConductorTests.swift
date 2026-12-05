import AppKit
import Foundation
import Testing
@testable import Ghostty

struct PCodeConductorTests {
    @Test
    func conductorPreferencesStayIndependentFromRegularSessionModelAndEffort() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-prefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["PCODE_CONFIG_DIR": dir.path, "XDG_STATE_HOME": dir.path]
        PCodePreferences.set("model", value: "anthropic:claude-sonnet-4-6", environment: env)
        PCodePreferences.set("effort", value: "low", environment: env)

        PCodeConductor.saveModel("antigravity:gemini-4-neon", environment: env)
        PCodeConductor.saveEffort("high", environment: env)

        #expect(PCodeConductor.loadModel(environment: env) == "antigravity:gemini-4-neon")
        #expect(PCodeConductor.loadEffort(environment: env) == "high")

        let prefs = PCodePreferences.load(environment: env)
        #expect((prefs["model"] as? String) == "anthropic:claude-sonnet-4-6")
        #expect((prefs["effort"] as? String) == "low")
    }

    @Test
    func conductorWorkspaceDetectionMatchesStateDirectoryOnly() {
        let env = ["XDG_STATE_HOME": "/tmp/pcode-test-state"]
        let conductorDir = PCodeConductor.directoryPath(environment: env)

        #expect(PCodeConductor.isConductorWorkspace(conductorDir, environment: env))
        #expect(PCodeConductor.isConductorWorkspace(conductorDir + "/sub", environment: env))
        #expect(!PCodeConductor.isConductorWorkspace("/tmp/pcode-test-state/other", environment: env))
        #expect(!PCodeConductor.isConductorWorkspace("/Users/test/repo", environment: env))
    }

    @Test
    func spawnArgumentsIncludeConductorFlagWhenEnabled() {
        let normal = PCodeComposerSession.spawnArguments(resume: nil, trust: nil)
        #expect(!normal.contains("--conductor"))

        let conductor = PCodeComposerSession.spawnArguments(
            resume: "sess123",
            trust: nil,
            isConductor: true
        )
        #expect(conductor.contains("--conductor"))
        #expect(conductor.contains("-c"))
        #expect(conductor.contains("sess123"))
    }

    @Test
    func hostStatusSkipsConductorEntries() throws {
        let regularJSON = Data(#"""
        {
          "id": "aaaa1111",
          "pid": 12345,
          "session_id": "sess-regular",
          "state": "idle",
          "title": "Regular",
          "outcome": "done",
          "turns": 2,
          "unseen": true,
          "updated": 1700000000
        }
        """#.utf8)
        let conductorJSON = Data(#"""
        {
          "id": "bbbb2222",
          "pid": 12345,
          "session_id": "sess-conductor",
          "state": "idle",
          "title": "Conductor",
          "outcome": "done",
          "turns": 2,
          "unseen": true,
          "conductor": true,
          "updated": 1700000000
        }
        """#.utf8)

        #expect(PCodeHostStatus.parse(regularJSON) != nil)
        #expect(PCodeHostStatus.parse(conductorJSON) == nil)
    }

    @Test @MainActor
    func conductorMenuInstallsShortcutInViewMenuOnce() {
        let menu = NSMenu(title: "View")
        PCodeGlobalBrowserMenu.shared.installInViewMenu(menu)
        PCodeConductorMenu.shared.installInViewMenu(menu)
        PCodeConductorMenu.shared.installInViewMenu(menu)

        let matches = menu.items.filter { $0.title == PCodeConductorMenu.title }
        #expect(matches.count == 1)
        #expect(matches.first?.keyEquivalent == "k")
        #expect(matches.first?.keyEquivalentModifierMask == [.command, .option])
    }

    @Test
    func conductorScopeAndSessionIDPersistInDefaults() {
        let suiteName = "com.pcode.tests.conductor.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Could not create scratch UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PCodeConductor.loadScope(defaults: defaults) == .all)
        PCodeConductor.saveScope(.currentProject, defaults: defaults)
        #expect(PCodeConductor.loadScope(defaults: defaults) == .currentProject)

        #expect(PCodeConductor.loadSessionID(defaults: defaults) == nil)
        PCodeConductor.saveSessionID("abc12345", defaults: defaults)
        #expect(PCodeConductor.loadSessionID(defaults: defaults) == "abc12345")
        PCodeConductor.saveSessionID(nil, defaults: defaults)
        #expect(PCodeConductor.loadSessionID(defaults: defaults) == nil)
    }

    @Test
    func conductorProfileDefaultsToDefaultAndPersistsExplicitProfileID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["PCODE_CONFIG_DIR": dir.path, "XDG_STATE_HOME": dir.path]
        #expect(PCodeConductor.loadProfileID(environment: env) == PCodeProfile.defaultID)

        let customID = UUID()
        PCodeConductor.saveProfileID(customID, environment: env)
        #expect(PCodeConductor.loadProfileID(environment: env) == customID)

        PCodeConductor.saveProfileID(PCodeProfile.defaultID, environment: env)
        #expect(PCodeConductor.loadProfileID(environment: env) == PCodeProfile.defaultID)
        let prefs = PCodePreferences.load(environment: env)
        #expect((prefs["conductor_profile"] as? String) == "")
    }
}
