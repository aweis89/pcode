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

    @Test @MainActor
    func conductorResetAndSubmitWaitsForConversationResetBeforeSendingPrompt() {
        let session = PCodeComposerSession(
            directory: "/tmp/pcode-conductor-test",
            resumeSessionID: nil,
            launchHostID: "conductor-test-1",
            isConductor: true
        )
        defer { session.stop() }

        var resetCount = 0
        session.onConversationReset = { resetCount += 1 }

        session.resetConversationAndSubmit("  Summarize unread  ")
        #expect(session.outbox == [.command("/new", marksSent: true)])
        #expect(session.pendingPromptAfterReset == "Summarize unread")

        session.receive("conversation_reset", ["New conversation"], [:])
        #expect(resetCount == 1)
        #expect(session.pendingPromptAfterReset == nil)
        #expect(session.outbox.count == 2)
        if case .submit(let text, _) = session.outbox.last {
            #expect(text == "Summarize unread")
        } else {
            Issue.record("Expected follow-up prompt submission after conversation_reset")
        }

        // Another user action before conversation_reset cancels any queued post-reset prompt.
        session.resetConversationAndSubmit("Stale prompt")
        #expect(session.pendingPromptAfterReset == "Stale prompt")
        session.sendSessionCommand("/status")
        #expect(session.pendingPromptAfterReset == nil)
        let countBefore = session.outbox.count
        session.receive("conversation_reset", ["New conversation"], [:])
        #expect(session.outbox.count == countBefore)
    }

    @Test @MainActor
    func conductorBusyRefusesNewWithPromptAndPreservesDraft() {
        let session = PCodeComposerSession(
            directory: "/tmp/pcode-conductor-test",
            resumeSessionID: nil,
            launchHostID: "conductor-test-1",
            isConductor: true
        )
        defer { session.stop() }

        session.receive("state", [["busy": true]], [:])
        #expect(session.isBusy)

        let accepted = session.submit("/new Summarize inbox")
        #expect(!accepted)
        #expect(session.pendingPromptAfterReset == nil)
        #expect(session.outbox.isEmpty)
        #expect(session.toast?.contains("Wait for Conductor to finish") == true)
    }

    @Test @MainActor
    func conductorPendingResetMarksBusyBlocksRacesAndClearsOnCancel() {
        let session = PCodeComposerSession(
            directory: "/tmp/pcode-conductor-test",
            resumeSessionID: nil,
            launchHostID: "conductor-test-3",
            isConductor: true
        )
        defer { session.stop() }

        session.resetConversationAndSubmit("First prompt")
        #expect(session.isBusy)
        #expect(session.pendingPromptAfterReset == "First prompt")

        // Second /new <prompt> and racing regular prompt are both refused while reset is in flight.
        #expect(!session.submit("/new Second prompt"))
        #expect(!session.submit("Regular follow-up"))
        #expect(session.pendingPromptAfterReset == "First prompt")

        // Ctrl+C cancels both the queued /new and the armed post-reset prompt.
        session.cancel()
        #expect(session.pendingPromptAfterReset == nil)
        #expect(session.outbox.isEmpty)
        #expect(!session.isBusy)

        // Startup error refuses /new <prompt> cleanly without arming a dangling reset prompt.
        session.receive("session_state", [["startup_error": "Invalid model"]], [:])
        #expect(!session.submit("/new After error"))
        #expect(session.pendingPromptAfterReset == nil)
        #expect(session.toast?.contains("Fix the startup error") == true)
    }

    @Test
    func conductorSideCardLayoutSplitsWideWindowsAndFallsBackToOverlayWhenNarrow() {
        #expect(PCodeConductorLayout.shouldUseOverlay(totalWidth: 700))
        #expect(PCodeConductorLayout.shouldUseOverlay(totalWidth: PCodeConductorLayout.splitThreshold - 1))
        #expect(!PCodeConductorLayout.shouldUseOverlay(totalWidth: PCodeConductorLayout.splitThreshold))
        #expect(!PCodeConductorLayout.shouldUseOverlay(totalWidth: 1200))

        // In split mode, main pane keeps at least minMainWidth beside the card + gap + trailing inset.
        let splitWidth = PCodeConductorLayout.cardWidth(
            in: 900,
            fraction: 0.55,
            isOverlay: false
        )
        let reserved = PCodeConductorLayout.reservedSplitWidth(cardWidth: splitWidth)
        #expect(900 - reserved >= PCodeConductorLayout.minMainWidth)
        #expect(splitWidth >= PCodeConductorLayout.minCardWidth)
        #expect(splitWidth <= PCodeConductorLayout.maxCardWidth)

        // Wide windows cap the card at maxCardWidth.
        let wideWidth = PCodeConductorLayout.cardWidth(
            in: 1800,
            fraction: 0.55,
            isOverlay: false
        )
        #expect(wideWidth == PCodeConductorLayout.maxCardWidth)

        // Overlay mode can take up to maxOverlayFraction without reserving main width.
        let overlayWidth = PCodeConductorLayout.cardWidth(
            in: 600,
            fraction: 0.75,
            isOverlay: true
        )
        #expect(overlayWidth == 450)
    }

    @Test
    func conductorWidthFractionPersistsAndClampsInDefaults() {
        let suiteName = "com.pcode.tests.conductor.width.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Could not create scratch UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(PCodeConductorLayout.loadFraction(defaults: defaults) == PCodeConductorLayout.defaultFraction)

        PCodeConductorLayout.saveFraction(0.48, defaults: defaults)
        #expect(abs(PCodeConductorLayout.loadFraction(defaults: defaults) - 0.48) < 0.001)

        PCodeConductorLayout.saveFraction(0.95, defaults: defaults)
        #expect(abs(PCodeConductorLayout.loadFraction(defaults: defaults) - PCodeConductorLayout.maxOverlayFraction) < 0.001)

        PCodeConductorLayout.saveFraction(0.05, defaults: defaults)
        #expect(abs(PCodeConductorLayout.loadFraction(defaults: defaults) - 0.2) < 0.001)
    }

    @Test @MainActor
    func conductorComposerEscapeInvokesCallbackOnlyWithoutActivePopover() {
        let session = PCodeComposerSession(
            directory: "/tmp/pcode-conductor-escape-test",
            resumeSessionID: nil,
            launchHostID: "conductor-escape-1",
            isConductor: true
        )
        defer { session.stop() }

        var escapedCount = 0
        session.onEscape = {
            escapedCount += 1
            return true
        }

        // Open popover blocks Escape callback.
        session.uiPopoverOpenCount = 1
        #expect(session.editor.textView.onAction?(.escape) == false)
        #expect(escapedCount == 0)

        // Closing popover allows Escape callback to dismiss docked Conductor.
        session.uiPopoverOpenCount = 0
        #expect(session.editor.textView.onAction?(.escape) == true)
        #expect(escapedCount == 1)
    }
}
