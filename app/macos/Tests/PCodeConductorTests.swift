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

        // Open /btw drawer takes Escape first and does not fire the Conductor dismiss callback.
        session.btwDrawer.show(host: "conductor-escape-1", thread: "t1", initialAsides: [], focusInput: false)
        #expect(session.btwDrawer.isOpen)
        #expect(session.editor.textView.onAction?(.escape) == true)
        #expect(!session.btwDrawer.isOpen)
        #expect(escapedCount == 1)
    }

    @Test
    func conductorDragResizeClampsToRenderedCeilingWithoutOvershoot() {
        // On a wide 1800pt detail pane, maxCardWidth (640pt) is ~0.3556 of totalWidth.
        // Dragging further left must clamp to 640 / 1800 rather than storing 0.55.
        let wideClamped = PCodeConductorLayout.clampedDragFraction(
            proposed: 0.70,
            in: 1800,
            isOverlay: false
        )
        #expect(abs(wideClamped - (PCodeConductorLayout.maxCardWidth / 1800)) < 0.0001)

        // Dragging too narrow clamps to minCardWidth / totalWidth.
        let minClamped = PCodeConductorLayout.clampedDragFraction(
            proposed: 0.05,
            in: 1200,
            isOverlay: false
        )
        #expect(abs(minClamped - (PCodeConductorLayout.minCardWidth / 1200)) < 0.0001)

        // On a 600pt narrow overlay pane, maxOverlayFraction (0.80 -> 480pt) applies.
        let overlayClamped = PCodeConductorLayout.clampedDragFraction(
            proposed: 0.95,
            in: 600,
            isOverlay: true
        )
        #expect(abs(overlayClamped - PCodeConductorLayout.maxOverlayFraction) < 0.0001)
    }

    @Test
    func conductorEscapePolicyRespectsFocusModeAndBlockingOverlays() {
        // Split mode: Escape dismisses only when focus is inside Conductor.
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: false,
            isOverlay: false,
            requireConductorFocus: true,
            isConductorFocused: false
        ))
        #expect(PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: false,
            isOverlay: false,
            requireConductorFocus: true,
            isConductorFocused: true
        ))

        // Narrow overlay mode: Escape dismisses even when focus is outside Conductor.
        #expect(PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: false,
            isOverlay: true,
            requireConductorFocus: true,
            isConductorFocused: false
        ))

        // Popped-out window never dismisses via the docked Escape monitor.
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: true,
            isOverlay: true,
            requireConductorFocus: false,
            isConductorFocused: true
        ))

        // Active IME, sheets, Peek/search/pickers, popovers, or find bar/selection block dismissal.
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasMarkedText: true
        ))
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasAttachedSheetOrChildWindow: true
        ))
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasBlockingWorkspaceOverlay: true
        ))
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasActiveConductorPopoverOrMenu: true
        ))
        #expect(!PCodeConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasFindBarOrTranscriptSelection: true
        ))
    }

    @Test
    func conductorDirectoriesAndSessionsStayIsolatedPerProfile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-per-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["XDG_STATE_HOME": dir.path]
        let workID = UUID()
        let defaultDir = PCodeConductor.directoryPath(profileID: PCodeProfile.defaultID, environment: env)
        let workDir = PCodeConductor.directoryPath(profileID: workID, environment: env)

        #expect(defaultDir != workDir)
        #expect(workDir.hasPrefix(defaultDir + "/profiles/"))
        #expect(PCodeConductor.isConductorWorkspace(defaultDir, environment: env))
        #expect(PCodeConductor.isConductorWorkspace(workDir, environment: env))
        #expect(PCodeConductor.draftsDirectoryURL(profileID: PCodeProfile.defaultID, environment: env)
            != PCodeConductor.draftsDirectoryURL(profileID: workID, environment: env))

        let suiteName = "com.pcode.tests.conductor.profiles.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Could not create scratch UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Legacy single-session key maps only to Default and migrates cleanly without leaking to Work.
        defaults.set("legacy-default-sess", forKey: PCodeConductor.sessionIDDefaultsKey)
        #expect(PCodeConductor.loadSessionID(forProfile: PCodeProfile.defaultID, defaults: defaults) == "legacy-default-sess")
        #expect(PCodeConductor.loadSessionID(forProfile: workID, defaults: defaults) == nil)

        PCodeConductor.saveSessionID("work-sess-1", forProfile: workID, defaults: defaults)
        #expect(PCodeConductor.loadSessionID(forProfile: PCodeProfile.defaultID, defaults: defaults) == "legacy-default-sess")
        #expect(PCodeConductor.loadSessionID(forProfile: workID, defaults: defaults) == "work-sess-1")

        // Clearing Work's session never affects Default.
        PCodeConductor.saveSessionID(nil, forProfile: workID, defaults: defaults)
        #expect(PCodeConductor.loadSessionID(forProfile: workID, defaults: defaults) == nil)
        #expect(PCodeConductor.loadSessionID(forProfile: PCodeProfile.defaultID, defaults: defaults) == "legacy-default-sess")

        // Removing a deleted profile cleans up both its defaults slot and its Conductor directory.
        _ = PCodeConductor.ensureDirectoryExists(profileID: workID, environment: env)
        PCodeConductor.saveSessionID("work-sess-2", forProfile: workID, defaults: defaults)
        #expect(FileManager.default.fileExists(atPath: workDir))
        PCodeConductor.removeProfileData(workID, defaults: defaults, environment: env)
        #expect(!FileManager.default.fileExists(atPath: workDir))
        #expect(PCodeConductor.loadSessionID(forProfile: workID, defaults: defaults) == nil)
        #expect(PCodeConductor.loadSessionID(forProfile: PCodeProfile.defaultID, defaults: defaults) == "legacy-default-sess")
    }

    @Test
    func conductorProjectFilteringAndFocusedResolutionRespectProfile() {
        let workID = UUID()
        let workProfile = PCodeProfile(id: workID, name: "Work", directories: ["/tmp/work"])
        let config = PCodeProfilesConfig(
            profiles: [.defaultProfile, workProfile],
            projectOverrides: ["/tmp/override-work": workID]
        )
        let groups = [
            PCodeProjectGroup(path: PCodeWorkspace.normalizePath("/tmp/personal/pcode"), openPanes: [], recentSessions: []),
            PCodeProjectGroup(path: PCodeWorkspace.normalizePath("/tmp/work/api"), openPanes: [], recentSessions: []),
            PCodeProjectGroup(path: PCodeWorkspace.normalizePath("/tmp/work/web"), openPanes: [], recentSessions: []),
            PCodeProjectGroup(path: PCodeWorkspace.normalizePath("/tmp/override-work"), openPanes: [], recentSessions: []),
        ]

        let defaultGroups = PCodeConductor.filterProjects(groups, forProfile: PCodeProfile.defaultID, config: config)
        #expect(defaultGroups.map(\.name) == ["pcode"])

        let workGroups = PCodeConductor.filterProjects(groups, forProfile: workID, config: config)
        #expect(workGroups.map(\.name) == ["api", "web", "override-work"])

        // A selected pane belonging to Default is ignored when resolving the focused project for Work.
        let workFocused = PCodeConductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: nil,
            selectedPanePath: "/tmp/personal/pcode",
            boardPath: nil
        )
        #expect(workFocused == PCodeWorkspace.normalizePath("/tmp/work/api"))

        // Explicit project choice within the active profile wins over selected pane.
        let workExplicit = PCodeConductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: "/tmp/work/web",
            selectedPanePath: "/tmp/work/api",
            boardPath: nil
        )
        #expect(workExplicit == PCodeWorkspace.normalizePath("/tmp/work/web"))

        // Explicit choice from a different profile is rejected cleanly.
        let staleExplicit = PCodeConductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: "/tmp/personal/pcode",
            selectedPanePath: "/tmp/work/web",
            boardPath: nil
        )
        #expect(staleExplicit == PCodeWorkspace.normalizePath("/tmp/work/web"))
    }

    @Test @MainActor
    func conductorConversationResetClearsBlankTrackingAndContext() {
        let workID = UUID()
        let session = PCodeComposerSession(
            directory: PCodeConductor.directoryPath(profileID: workID),
            resumeSessionID: nil,
            launchHostID: "conductor-reset-1",
            isConductor: true,
            conductorProfileID: workID
        )
        defer { session.stop() }

        #expect(session.history.drafts?.directory == PCodeConductor.draftsDirectoryURL(profileID: workID))

        let pane = PCodeSessionPane(
            composer: session,
            directory: session.directory,
            projectPath: nil,
            sessionID: nil
        )
        #expect(pane.isBlank)

        session.onConversationReset = { [weak pane, weak session] in
            if let pane, let session, !session.hasSentInput {
                pane.resetToBlank()
            } else {
                pane?.sessionID = nil
            }
        }

        // Simulate an active turn on a connected host (no un-flushed offline outbox items).
        session.receive("session_state", [["session_id": "sess-work-1", "context": "14%"]], [:])
        pane.sessionID = "sess-work-1"
        #expect(!pane.isBlank)
        #expect(session.state.context == "14%")

        // Host confirms `/new` with `conversation_reset`: pane returns to blank and clears context.
        session.receive("conversation_reset", ["New conversation"], [:])
        #expect(pane.sessionID == nil)
        #expect(pane.isBlank)
        #expect(!session.hasSentInput)
        #expect(session.state.context.isEmpty)
    }

    @Test @MainActor
    func regularSessionConversationResetPreservesHasSentInputForPostResetNotes() {
        let session = PCodeComposerSession(
            directory: "/tmp/pcode-regular-test",
            resumeSessionID: nil,
            launchHostID: "regular-reset-1",
            isConductor: false
        )
        defer { session.stop() }

        _ = session.submit("Hello")
        #expect(session.hasSentInput)
        session.receive("conversation_reset", ["New conversation"], [:])
        #expect(session.hasSentInput)
    }

    @Test
    func resolveLiveHostFindsRunningProjectHostAndSkipsConductorOrStopped() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-live-hosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pid = ProcessInfo.processInfo.processIdentifier
        func writeHost(_ filename: String, _ payload: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: payload)
            try data.write(to: dir.appendingPathComponent(filename))
        }

        try writeHost("abcd1111.json", [
            "id": "abcd1111",
            "pid": pid,
            "session_id": "sess-aaaa9999",
            "workspace": "/tmp/proj-a",
            "model": "anthropic:claude-sonnet-4-6",
            "state": "idle",
            "title": "Fix cache",
            "conductor": false,
        ])
        try writeHost("abcd2222.json", [
            "id": "abcd2222",
            "pid": pid,
            "session_id": "",
            "workspace": "/tmp/proj-b",
            "model": "openai:gpt-5.4",
            "state": "idle",
            "title": "",
            "conductor": false,
        ])
        try writeHost("cond0001.json", [
            "id": "cond0001",
            "pid": pid,
            "session_id": "sess-cond",
            "workspace": "/tmp/conductor",
            "state": "idle",
            "conductor": true,
        ])
        try writeHost("stop0001.json", [
            "id": "stop0001",
            "pid": pid,
            "session_id": "sess-stop",
            "workspace": "/tmp/stopped",
            "state": "stopped",
            "conductor": false,
        ])

        // Exact host ID and exact/prefix session ID resolve cleanly when PID is verified alive.
        let byHost = PCodeConductorWorkspaceRPC.resolveLiveHost(
            selector: "abcd1111", in: dir, isAlive: { $0 == pid }
        )
        #expect(byHost?.hostID == "abcd1111")
        #expect(byHost?.sessionID == "sess-aaaa9999")
        #expect(byHost?.workspace == "/tmp/proj-a")

        let bySessionPrefix = PCodeConductorWorkspaceRPC.resolveLiveHost(
            selector: "sess-aaaa", in: dir, isAlive: { $0 == pid }
        )
        #expect(bySessionPrefix?.hostID == "abcd1111")

        // Blank host with no session_id yet still resolves by host ID.
        let blankHost = PCodeConductorWorkspaceRPC.resolveLiveHost(
            selector: "abcd2222", in: dir, isAlive: { $0 == pid }
        )
        #expect(blankHost?.hostID == "abcd2222")
        #expect(blankHost?.sessionID == "")

        // Reused/non-pcode PID (default isAlive check against test runner PID) is rejected.
        #expect(PCodeConductorWorkspaceRPC.resolveLiveHost(selector: "abcd1111", in: dir) == nil)

        // Conductor workspace path is rejected even if conductor flag was omitted.
        try writeHost("cws00001.json", [
            "id": "cws00001",
            "pid": pid,
            "session_id": "sess-cws",
            "workspace": PCodeConductor.directoryPath(),
            "state": "idle",
            "conductor": false,
        ])
        #expect(
            PCodeConductorWorkspaceRPC.resolveLiveHost(
                selector: "cws00001", in: dir, isAlive: { $0 == pid }
            ) == nil
        )

        // Ambiguous prefix returns nil; Conductor and stopped hosts are ignored.
        #expect(
            PCodeConductorWorkspaceRPC.resolveLiveHost(
                selector: "abcd", in: dir, isAlive: { $0 == pid }
            ) == nil
        )
        #expect(
            PCodeConductorWorkspaceRPC.resolveLiveHost(
                selector: "cond0001", in: dir, isAlive: { $0 == pid }
            ) == nil
        )
        #expect(
            PCodeConductorWorkspaceRPC.resolveLiveHost(
                selector: "stop0001", in: dir, isAlive: { $0 == pid }
            ) == nil
        )
    }
}
