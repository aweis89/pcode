import AppKit
import Foundation
import Testing
@testable import Pcode

struct ConductorTests {
    @Test
    func conductorPreferencesStayIndependentFromRegularSessionModelAndEffort() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-prefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["PCODE_CONFIG_DIR": dir.path, "XDG_STATE_HOME": dir.path]
        Preferences.set("model", value: "anthropic:claude-sonnet-4-6", environment: env)
        Preferences.set("effort", value: "low", environment: env)

        Conductor.saveModel("antigravity:gemini-4-neon", environment: env)
        Conductor.saveEffort("high", environment: env)

        #expect(Conductor.loadModel(environment: env) == "antigravity:gemini-4-neon")
        #expect(Conductor.loadEffort(environment: env) == "high")

        let prefs = Preferences.load(environment: env)
        #expect((prefs["model"] as? String) == "anthropic:claude-sonnet-4-6")
        #expect((prefs["effort"] as? String) == "low")
    }

    @Test
    func conductorWorkspaceDetectionMatchesStateDirectoryOnly() {
        let env = ["XDG_STATE_HOME": "/tmp/pcode-test-state"]
        let conductorDir = Conductor.directoryPath(environment: env)

        #expect(Conductor.isConductorWorkspace(conductorDir, environment: env))
        #expect(Conductor.isConductorWorkspace(conductorDir + "/sub", environment: env))
        #expect(!Conductor.isConductorWorkspace("/tmp/pcode-test-state/other", environment: env))
        #expect(!Conductor.isConductorWorkspace("/Users/test/repo", environment: env))
    }

    @Test
    func spawnArgumentsIncludeConductorFlagWhenEnabled() {
        let normal = ComposerSession.spawnArguments(resume: nil, trust: nil)
        #expect(!normal.contains("--conductor"))

        let conductor = ComposerSession.spawnArguments(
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

        #expect(HostStatus.parse(regularJSON) != nil)
        #expect(HostStatus.parse(conductorJSON) == nil)
    }

    @Test @MainActor
    func conductorMenuInstallsShortcutInViewMenuOnce() {
        let menu = NSMenu(title: "View")
        ConductorMenu.shared.installInViewMenu(menu)
        ConductorMenu.shared.installInViewMenu(menu)

        let matches = menu.items.filter { $0.title == ConductorMenu.title }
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

        #expect(Conductor.loadScope(defaults: defaults) == .all)
        Conductor.saveScope(.currentProject, defaults: defaults)
        #expect(Conductor.loadScope(defaults: defaults) == .currentProject)

        #expect(Conductor.loadSessionID(defaults: defaults) == nil)
        Conductor.saveSessionID("abc12345", defaults: defaults)
        #expect(Conductor.loadSessionID(defaults: defaults) == "abc12345")
        Conductor.saveSessionID(nil, defaults: defaults)
        #expect(Conductor.loadSessionID(defaults: defaults) == nil)
    }

    @Test
    func conductorProfileDefaultsToDefaultAndPersistsExplicitProfileID() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["PCODE_CONFIG_DIR": dir.path, "XDG_STATE_HOME": dir.path]
        #expect(Conductor.loadProfileID(environment: env) == Profile.defaultID)

        let customID = UUID()
        Conductor.saveProfileID(customID, environment: env)
        #expect(Conductor.loadProfileID(environment: env) == customID)

        Conductor.saveProfileID(Profile.defaultID, environment: env)
        #expect(Conductor.loadProfileID(environment: env) == Profile.defaultID)
        let prefs = Preferences.load(environment: env)
        #expect((prefs["conductor_profile"] as? String) == "")
    }

    @Test @MainActor
    func conductorResetAndSubmitWaitsForConversationResetBeforeSendingPrompt() {
        let session = ComposerSession(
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
        let session = ComposerSession(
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
        let session = ComposerSession(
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
        #expect(ConductorLayout.shouldUseOverlay(totalWidth: 700))
        #expect(ConductorLayout.shouldUseOverlay(totalWidth: ConductorLayout.splitThreshold - 1))
        #expect(!ConductorLayout.shouldUseOverlay(totalWidth: ConductorLayout.splitThreshold))
        #expect(!ConductorLayout.shouldUseOverlay(totalWidth: 1200))

        // Dragged as wide as it goes, the card leaves the sessions minMainWidth.
        let splitWidth = ConductorLayout.cardWidth(in: 1200, fraction: 0.80, isOverlay: false)
        #expect(1200 - ConductorLayout.reservedSplitWidth(cardWidth: splitWidth)
            == BtwSideChatLayout.minMainWidth)

        // It always reaches half the pane, even on the narrowest split.
        #expect(ConductorLayout.cardWidth(
            in: ConductorLayout.splitThreshold, fraction: 0.80, isOverlay: false
        ) == ConductorLayout.splitThreshold / 2)

        // Wide windows have no cap in points.
        let wideWidth = ConductorLayout.cardWidth(
            in: 1800,
            fraction: 0.55,
            isOverlay: false
        )
        #expect(abs(wideWidth - 990) < 0.001)

        // Overlay mode can take up to maxFraction without reserving main width.
        let overlayWidth = ConductorLayout.cardWidth(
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

        #expect(ConductorLayout.loadFraction(defaults: defaults) == ConductorLayout.defaultFraction)

        ConductorLayout.saveFraction(0.48, defaults: defaults)
        #expect(abs(ConductorLayout.loadFraction(defaults: defaults) - 0.48) < 0.001)

        ConductorLayout.saveFraction(0.95, defaults: defaults)
        #expect(abs(ConductorLayout.loadFraction(defaults: defaults) - ConductorLayout.maxFraction) < 0.001)

        ConductorLayout.saveFraction(0.05, defaults: defaults)
        #expect(abs(ConductorLayout.loadFraction(defaults: defaults) - 0.2) < 0.001)
    }

    @Test @MainActor
    func conductorComposerEscapeInvokesCallbackOnlyWithoutActivePopover() {
        let session = ComposerSession(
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
        // On a 1200pt detail pane the card stops at 752pt, leaving the sessions minMainWidth.
        // Dragging further left must clamp to 752 / 1200 rather than storing 0.70.
        let wideClamped = ConductorLayout.clampedDragFraction(
            proposed: 0.70,
            in: 1200,
            isOverlay: false
        )
        #expect(abs(wideClamped - (752.0 / 1200)) < 0.0001)

        // Dragging too narrow clamps to minCardWidth / totalWidth.
        let minClamped = ConductorLayout.clampedDragFraction(
            proposed: 0.05,
            in: 1200,
            isOverlay: false
        )
        #expect(abs(minClamped - (BtwSideChatLayout.minCardWidth / 1200)) < 0.0001)

        // On a 600pt narrow overlay pane, maxFraction (0.80 -> 480pt) applies.
        let overlayClamped = ConductorLayout.clampedDragFraction(
            proposed: 0.95,
            in: 600,
            isOverlay: true
        )
        #expect(abs(overlayClamped - ConductorLayout.maxFraction) < 0.0001)
    }

    @Test
    func conductorEscapePolicyRespectsFocusModeAndBlockingOverlays() {
        // Split mode: Escape dismisses only when focus is inside Conductor.
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: false,
            isOverlay: false,
            requireConductorFocus: true,
            isConductorFocused: false
        ))
        #expect(ConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: false,
            isOverlay: false,
            requireConductorFocus: true,
            isConductorFocused: true
        ))

        // Narrow overlay mode: Escape dismisses even when focus is outside Conductor.
        #expect(ConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: false,
            isOverlay: true,
            requireConductorFocus: true,
            isConductorFocused: false
        ))

        // Popped-out window never dismisses via the docked Escape monitor.
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true,
            isPoppedOut: true,
            isOverlay: true,
            requireConductorFocus: false,
            isConductorFocused: true
        ))

        // Active IME, sheets, Peek/search/pickers, popovers, or find bar/selection block dismissal.
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasMarkedText: true
        ))
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasAttachedSheetOrChildWindow: true
        ))
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasBlockingWorkspaceOverlay: true
        ))
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasActiveConductorPopoverOrMenu: true
        ))
        #expect(!ConductorEscapePolicy.shouldDismiss(
            showingConductor: true, isPoppedOut: false, isOverlay: true,
            requireConductorFocus: false, isConductorFocused: true, hasFindBarOrTranscriptSelection: true
        ))
    }

    @Test
    func btwSideCardAndDockedConductorNeverShowTogether() {
        // No docked Conductor: the side card opens as before.
        #expect(ConductorBtwPolicy.decision(conductorDocked: false, paneVisible: true, explicit: true) == .open)
        #expect(ConductorBtwPolicy.decision(conductorDocked: false, paneVisible: true, explicit: false) == .open)
        #expect(ConductorBtwPolicy.decision(conductorDocked: false, paneVisible: false, explicit: false) == .open)
        // Asking for /btw on the visible pane closes docked Conductor; auto-opened answers
        // and hidden/background panes skip so unread state waits on the Side pill.
        #expect(ConductorBtwPolicy.decision(conductorDocked: true, paneVisible: true, explicit: true)
            == .dismissConductorThenOpen)
        #expect(ConductorBtwPolicy.decision(conductorDocked: true, paneVisible: true, explicit: false) == .skip)
        #expect(ConductorBtwPolicy.decision(conductorDocked: true, paneVisible: false, explicit: false) == .skip)
        #expect(ConductorBtwPolicy.decision(conductorDocked: true, paneVisible: false, explicit: true) == .skip)
    }

    @Test @MainActor
    func openBtwConsultsOnBtwWillOpenForAutoOpenAndExplicitOpen() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef"
        )
        defer { session.stop() }

        var conductorDocked = true
        var receivedExplicit: [Bool] = []
        session.onBtwWillOpen = { explicit in
            receivedExplicit.append(explicit)
            switch ConductorBtwPolicy.decision(
                conductorDocked: conductorDocked, paneVisible: true, explicit: explicit
            ) {
            case .open:
                return true
            case .dismissConductorThenOpen:
                conductorDocked = false
                return true
            case .skip:
                return false
            }
        }

        // Auto-opened answer waits while docked Conductor is open.
        session.openBtw(thread: "t1", focusInput: false)
        #expect(!session.btwDrawer.isOpen)
        #expect(conductorDocked)
        #expect(receivedExplicit == [false])

        // Explicit open dismisses docked Conductor and opens the side card.
        session.openBtw(thread: "t1", focusInput: true)
        #expect(session.btwDrawer.isOpen)
        #expect(!conductorDocked)
        #expect(receivedExplicit == [false, true])
        session.closeBtw()
    }

    @Test
    func conductorDirectoriesAndSessionsStayIsolatedPerProfile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-per-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["XDG_STATE_HOME": dir.path]
        let workID = UUID()
        let defaultDir = Conductor.directoryPath(profileID: Profile.defaultID, environment: env)
        let workDir = Conductor.directoryPath(profileID: workID, environment: env)

        #expect(defaultDir != workDir)
        #expect(workDir.hasPrefix(defaultDir + "/profiles/"))
        #expect(Conductor.isConductorWorkspace(defaultDir, environment: env))
        #expect(Conductor.isConductorWorkspace(workDir, environment: env))
        #expect(Conductor.draftsDirectoryURL(profileID: Profile.defaultID, environment: env)
            != Conductor.draftsDirectoryURL(profileID: workID, environment: env))

        let suiteName = "com.pcode.tests.conductor.profiles.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Could not create scratch UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Legacy single-session key maps only to Default and migrates cleanly without leaking to Work.
        defaults.set("legacy-default-sess", forKey: Conductor.sessionIDDefaultsKey)
        #expect(Conductor.loadSessionID(forProfile: Profile.defaultID, defaults: defaults) == "legacy-default-sess")
        #expect(Conductor.loadSessionID(forProfile: workID, defaults: defaults) == nil)

        Conductor.saveSessionID("work-sess-1", forProfile: workID, defaults: defaults)
        #expect(Conductor.loadSessionID(forProfile: Profile.defaultID, defaults: defaults) == "legacy-default-sess")
        #expect(Conductor.loadSessionID(forProfile: workID, defaults: defaults) == "work-sess-1")

        // Clearing Work's session never affects Default.
        Conductor.saveSessionID(nil, forProfile: workID, defaults: defaults)
        #expect(Conductor.loadSessionID(forProfile: workID, defaults: defaults) == nil)
        #expect(Conductor.loadSessionID(forProfile: Profile.defaultID, defaults: defaults) == "legacy-default-sess")

        // Removing a deleted profile cleans up both its defaults slot and its Conductor directory.
        _ = Conductor.ensureDirectoryExists(profileID: workID, environment: env)
        Conductor.saveSessionID("work-sess-2", forProfile: workID, defaults: defaults)
        #expect(FileManager.default.fileExists(atPath: workDir))
        Conductor.removeProfileData(workID, defaults: defaults, environment: env)
        #expect(!FileManager.default.fileExists(atPath: workDir))
        #expect(Conductor.loadSessionID(forProfile: workID, defaults: defaults) == nil)
        #expect(Conductor.loadSessionID(forProfile: Profile.defaultID, defaults: defaults) == "legacy-default-sess")
    }

    @Test
    func conductorProjectFilteringAndFocusedResolutionRespectProfile() {
        let workID = UUID()
        let workProfile = Profile(id: workID, name: "Work", directories: ["/tmp/work"])
        let config = ProfilesConfig(
            profiles: [.defaultProfile, workProfile],
            projectOverrides: ["/tmp/override-work": workID]
        )
        let groups = [
            ProjectGroup(path: Paths.normalize("/tmp/personal/pcode"), openPanes: [], recentSessions: []),
            ProjectGroup(path: Paths.normalize("/tmp/work/api"), openPanes: [], recentSessions: []),
            ProjectGroup(path: Paths.normalize("/tmp/work/web"), openPanes: [], recentSessions: []),
            ProjectGroup(path: Paths.normalize("/tmp/override-work"), openPanes: [], recentSessions: []),
        ]

        let defaultGroups = Conductor.filterProjects(groups, forProfile: Profile.defaultID, config: config)
        #expect(defaultGroups.map(\.name) == ["pcode"])

        let workGroups = Conductor.filterProjects(groups, forProfile: workID, config: config)
        #expect(workGroups.map(\.name) == ["api", "web", "override-work"])

        // A selected pane belonging to Default is ignored when resolving the focused project for Work.
        let workFocused = Conductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: nil,
            selectedPanePath: "/tmp/personal/pcode",
            boardPath: nil
        )
        #expect(workFocused == Paths.normalize("/tmp/work/api"))

        // Explicit project choice within the active profile wins over selected pane.
        let workExplicit = Conductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: "/tmp/work/web",
            selectedPanePath: "/tmp/work/api",
            boardPath: nil
        )
        #expect(workExplicit == Paths.normalize("/tmp/work/web"))

        // Explicit choice from a different profile is rejected cleanly.
        let staleExplicit = Conductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: "/tmp/personal/pcode",
            selectedPanePath: "/tmp/work/web",
            boardPath: nil
        )
        #expect(staleExplicit == Paths.normalize("/tmp/work/web"))

        // Open Board takes precedence over a hidden selected pane behind it.
        let boardFocused = Conductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: nil,
            selectedPanePath: "/tmp/work/api",
            boardPath: "/tmp/work/web"
        )
        #expect(boardFocused == Paths.normalize("/tmp/work/web"))

        // Board belonging to another profile falls back to the selected pane in the active profile.
        let otherProfileBoard = Conductor.resolveFocusedProject(
            eligible: workGroups,
            explicitPath: nil,
            selectedPanePath: "/tmp/work/api",
            boardPath: "/tmp/personal/pcode"
        )
        #expect(otherProfileBoard == Paths.normalize("/tmp/work/api"))
    }

    @Test
    func conductorActiveWindowProjectPrefersVisibleBoardOverSelectedPane() {
        let board = Paths.normalize("/tmp/work/web")
        let pane = Paths.normalize("/tmp/personal/pcode")

        #expect(
            Conductor.resolveActiveWindowProject(
                showingBoard: true,
                boardPath: "/tmp/work/web",
                selectedPanePath: "/tmp/personal/pcode"
            ) == board
        )
        #expect(
            Conductor.resolveActiveWindowProject(
                showingBoard: false,
                boardPath: "/tmp/work/web",
                selectedPanePath: "/tmp/personal/pcode"
            ) == pane
        )
        #expect(
            Conductor.resolveActiveWindowProject(
                showingBoard: true,
                boardPath: "",
                selectedPanePath: "/tmp/personal/pcode"
            ) == pane
        )
        #expect(
            Conductor.resolveActiveWindowProject(
                showingBoard: false,
                boardPath: nil,
                selectedPanePath: nil
            ) == nil
        )
    }

    @Test
    func conductorGlobalOpenScopesToAllProjectsAndFollowsActiveProfileWhenIdle() {
        let workID = UUID()
        let deletedID = UUID()
        let workProfile = Profile(id: workID, name: "Work", directories: ["/tmp/work"])
        let config = ProfilesConfig(
            profiles: [.defaultProfile, workProfile],
            projectOverrides: ["/tmp/override-work": workID]
        )

        // Idle on Default profile while viewing a Work pane -> switch to Work, scoped to all projects.
        let switchToWork = Conductor.resolveGlobalOpenTarget(
            currentProfileID: Profile.defaultID,
            activeWindowProjectPath: "/tmp/work/api",
            isConductorRunning: false,
            config: config
        )
        #expect(switchToWork == .init(profileID: workID, scopeToAllProjects: true))

        // Idle on Work profile while viewing a Default pane -> switch back to Default, all projects.
        let switchToDefault = Conductor.resolveGlobalOpenTarget(
            currentProfileID: workID,
            activeWindowProjectPath: "/tmp/personal/pcode",
            isConductorRunning: false,
            config: config
        )
        #expect(switchToDefault == .init(profileID: Profile.defaultID, scopeToAllProjects: true))

        // Explicit project override resolves to its overridden profile.
        let overrideTarget = Conductor.resolveGlobalOpenTarget(
            currentProfileID: Profile.defaultID,
            activeWindowProjectPath: "/tmp/override-work",
            isConductorRunning: false,
            config: config
        )
        #expect(overrideTarget == .init(profileID: workID, scopeToAllProjects: true))

        // Same profile still resets to all projects: the global toggle is never project-scoped.
        let sameProfile = Conductor.resolveGlobalOpenTarget(
            currentProfileID: workID,
            activeWindowProjectPath: "/tmp/work/web",
            isConductorRunning: false,
            config: config
        )
        #expect(sameProfile == .init(profileID: workID, scopeToAllProjects: true))

        // No active project (nil or empty string) keeps the last profile, still all projects.
        let noActiveProject = Conductor.resolveGlobalOpenTarget(
            currentProfileID: workID,
            activeWindowProjectPath: nil,
            isConductorRunning: false,
            config: config
        )
        #expect(noActiveProject == .init(profileID: workID, scopeToAllProjects: true))

        let emptyActiveProject = Conductor.resolveGlobalOpenTarget(
            currentProfileID: workID,
            activeWindowProjectPath: "",
            isConductorRunning: false,
            config: config
        )
        #expect(emptyActiveProject == .init(profileID: workID, scopeToAllProjects: true))

        // Deleted saved profile falls back to Default when no active project is present.
        let deletedFallback = Conductor.resolveGlobalOpenTarget(
            currentProfileID: deletedID,
            activeWindowProjectPath: nil,
            isConductorRunning: false,
            config: config
        )
        #expect(deletedFallback == .init(profileID: Profile.defaultID, scopeToAllProjects: true))

        // Running turn is never interrupted by switching profiles or changing its scope.
        let runningGuard = Conductor.resolveGlobalOpenTarget(
            currentProfileID: workID,
            activeWindowProjectPath: "/tmp/personal/pcode",
            isConductorRunning: true,
            config: config
        )
        #expect(runningGuard == .init(profileID: workID, scopeToAllProjects: false))

        // Deleted profile still falls back to Default even while running.
        let runningDeleted = Conductor.resolveGlobalOpenTarget(
            currentProfileID: deletedID,
            activeWindowProjectPath: "/tmp/work/api",
            isConductorRunning: true,
            config: config
        )
        #expect(runningDeleted == .init(profileID: Profile.defaultID, scopeToAllProjects: false))
    }

    @Test
    func conductorProfileSwitchKeepsCurrentProjectScopeOnlyWhenActiveWindowMatchesNewProfile() {
        let workID = UUID()
        let workProfile = Profile(id: workID, name: "Work", directories: ["/tmp/work"])
        let config = ProfilesConfig(profiles: [.defaultProfile, workProfile])

        // Global open on a Work Board (with a hidden Personal pane behind it) preserves `.currentProject`.
        let workBoardPath = Conductor.resolveActiveWindowProject(
            showingBoard: true,
            boardPath: "/tmp/work/web",
            selectedPanePath: "/tmp/personal/pcode"
        )
        #expect(
            Conductor.resolveScopeAfterProfileSwitch(
                currentScope: .currentProject,
                activeWindowProjectPath: workBoardPath,
                targetProfileID: workID,
                config: config
            ) == .currentProject
        )

        // Switching to Default while the visible Work Board is showing resets `.currentProject` to `.all`
        // even though the hidden pane behind the Board belongs to Default.
        #expect(
            Conductor.resolveScopeAfterProfileSwitch(
                currentScope: .currentProject,
                activeWindowProjectPath: workBoardPath,
                targetProfileID: Profile.defaultID,
                config: config
            ) == .all
        )

        // `.all` scope is always preserved across profile switches.
        #expect(
            Conductor.resolveScopeAfterProfileSwitch(
                currentScope: .all,
                activeWindowProjectPath: workBoardPath,
                targetProfileID: workID,
                config: config
            ) == .all
        )

        // No active window project resets `.currentProject` to `.all`.
        #expect(
            Conductor.resolveScopeAfterProfileSwitch(
                currentScope: .currentProject,
                activeWindowProjectPath: nil,
                targetProfileID: workID,
                config: config
            ) == .all
        )
    }

    @Test
    func conductorProjectNamePrefersGroupNameThenHomeThenLastComponent() {
        let groups = [
            ProjectGroup(path: Paths.normalize("/tmp/work/api"), openPanes: [], recentSessions: []),
        ]
        let api = Paths.normalize("/tmp/work/api")
        #expect(Workspace.conductorProjectName(path: api, in: groups) == groups[0].name)
        #expect(Workspace.conductorProjectName(path: "/tmp/elsewhere/web", in: groups) == "web")
        #expect(Workspace.conductorProjectName(
            path: Paths.normalize(NSHomeDirectory()), in: []) == "~")
        #expect(Workspace.conductorProjectName(path: nil, in: groups) == nil)
        #expect(Workspace.conductorProjectName(path: "", in: groups) == nil)
    }

    @Test @MainActor
    func conductorConversationResetClearsBlankTrackingAndContext() {
        let workID = UUID()
        let session = ComposerSession(
            directory: Conductor.directoryPath(profileID: workID),
            resumeSessionID: nil,
            launchHostID: "conductor-reset-1",
            isConductor: true,
            conductorProfileID: workID
        )
        defer { session.stop() }

        #expect(session.history.drafts?.directory == Conductor.draftsDirectoryURL(profileID: workID))

        let pane = SessionPane(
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
        let session = ComposerSession(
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
        let byHost = ConductorWorkspaceRPC.resolveLiveHost(
            selector: "abcd1111", in: dir, isAlive: { $0 == pid }
        )
        #expect(byHost?.hostID == "abcd1111")
        #expect(byHost?.sessionID == "sess-aaaa9999")
        #expect(byHost?.workspace == "/tmp/proj-a")

        let bySessionPrefix = ConductorWorkspaceRPC.resolveLiveHost(
            selector: "sess-aaaa", in: dir, isAlive: { $0 == pid }
        )
        #expect(bySessionPrefix?.hostID == "abcd1111")

        // Blank host with no session_id yet still resolves by host ID.
        let blankHost = ConductorWorkspaceRPC.resolveLiveHost(
            selector: "abcd2222", in: dir, isAlive: { $0 == pid }
        )
        #expect(blankHost?.hostID == "abcd2222")
        #expect(blankHost?.sessionID == "")

        // Reused/non-pcode PID (default isAlive check against test runner PID) is rejected.
        #expect(ConductorWorkspaceRPC.resolveLiveHost(selector: "abcd1111", in: dir) == nil)

        // Conductor workspace path is rejected even if conductor flag was omitted.
        try writeHost("cws00001.json", [
            "id": "cws00001",
            "pid": pid,
            "session_id": "sess-cws",
            "workspace": Conductor.directoryPath(),
            "state": "idle",
            "conductor": false,
        ])
        #expect(
            ConductorWorkspaceRPC.resolveLiveHost(
                selector: "cws00001", in: dir, isAlive: { $0 == pid }
            ) == nil
        )

        // Ambiguous prefix returns nil; Conductor and stopped hosts are ignored.
        #expect(
            ConductorWorkspaceRPC.resolveLiveHost(
                selector: "abcd", in: dir, isAlive: { $0 == pid }
            ) == nil
        )
        #expect(
            ConductorWorkspaceRPC.resolveLiveHost(
                selector: "cond0001", in: dir, isAlive: { $0 == pid }
            ) == nil
        )
        #expect(
            ConductorWorkspaceRPC.resolveLiveHost(
                selector: "stop0001", in: dir, isAlive: { $0 == pid }
            ) == nil
        )
    }

    @Test @MainActor
    func markDoneClearsUnreadAndPersistsAcrossSubsequentReadsAndRestart() throws {
        let suiteName = "com.pcode.tests.conductor.markdone.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Could not create scratch UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let scratchRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-markdone-test-\(UUID().uuidString)", isDirectory: true)
        let sessionsRoot = scratchRoot.appendingPathComponent("sessions", isDirectory: true)
        let hostsRoot = scratchRoot.appendingPathComponent("hosts", isDirectory: true)
        let stoppedDir = hostsRoot.appendingPathComponent("stopped", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stoppedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchRoot) }

        let projectPath = Paths.normalize("/tmp/pcode-markdone-proj")
        func writeSessionJSON(id: String, title: String, turns: Int) throws -> SessionInfo {
            let dir = sessionsRoot.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let json = """
            {"id":"\(id)","workspace":"\(projectPath)","project":"\(projectPath)","updated":"2026-12-05T19:40:00+00:00","turns":\(turns),"status":"complete","title":"\(title)"}
            """
            let data = Data(json.utf8)
            try data.write(to: dir.appendingPathComponent("session.json"))
            return try JSONDecoder().decode(SessionInfo.self, from: data)
        }
        func writeStoppedHost(sessionID: String, hostID: String, turns: Int, updated: Double) throws {
            let json = """
            {"id":"\(hostID)","pid":99,"session_id":"\(sessionID)","state":"stopped","unseen":true,"turns":\(turns),"updated":\(updated)}
            """
            try Data(json.utf8).write(to: stoppedDir.appendingPathComponent("\(sessionID).json"))
        }

        // Mirrors Workspace's unread persistence & reconciliation against an isolated UserDefaults suite and scratch state dirs.
        @MainActor
        final class FakeSessionStore: ConductorSessionStore {
            let defaults: UserDefaults
            let projectPath: String
            let sessionsRoot: URL
            let hostsRoot: URL
            var panes: [SessionPane]
            var recentInfos: [SessionInfo]
            var hostedSessions: [HostedSession]
            var tasksByProject: [String: [BoardTask]]
            var taskDoneCalls: [(id: String, done: Bool)] = []
            var unseenIDs: Set<String>
            var lastSeenTurns: [String: Int]
            var hostUnseenDismissed: [String: String]
            var stoppedUnseenAbsorbed: [String: Double]
            var historyByID: [String: SessionInfo]
            var allHostStatuses: [String: HostStatus]

            init(
                defaults: UserDefaults,
                projectPath: String,
                sessionsRoot: URL,
                hostsRoot: URL,
                panes: [SessionPane] = [],
                recentInfos: [SessionInfo],
                hostedSessions: [HostedSession] = [],
                tasks: [BoardTask] = [],
                historyByID: [String: SessionInfo]? = nil
            ) {
                self.defaults = defaults
                self.projectPath = projectPath
                self.sessionsRoot = sessionsRoot
                self.hostsRoot = hostsRoot
                self.panes = panes
                self.recentInfos = recentInfos
                self.hostedSessions = hostedSessions
                self.tasksByProject = [projectPath: tasks]
                self.unseenIDs = Set(defaults.stringArray(forKey: "PCodeWorkspaceUnseenSessions") ?? [])
                self.lastSeenTurns = (defaults.dictionary(forKey: "PCodeWorkspaceLastSeenTurns") as? [String: Int]) ?? [:]
                self.hostUnseenDismissed = (defaults.dictionary(forKey: "PCodeWorkspaceHostUnseenDismissed") as? [String: String]) ?? [:]
                self.stoppedUnseenAbsorbed = (defaults.dictionary(forKey: "PCodeWorkspaceStoppedUnseenAbsorbed") as? [String: Double]) ?? [:]
                self.historyByID = historyByID ?? Dictionary(
                    uniqueKeysWithValues: (recentInfos + hostedSessions.map(\.info)).map { ($0.id, $0) }
                )
                self.allHostStatuses = Dictionary(
                    uniqueKeysWithValues: hostedSessions.map { ($0.id, $0.host) }
                )
            }

            private func persist() {
                defaults.set(Array(unseenIDs), forKey: "PCodeWorkspaceUnseenSessions")
                defaults.set(lastSeenTurns, forKey: "PCodeWorkspaceLastSeenTurns")
                defaults.set(hostUnseenDismissed, forKey: "PCodeWorkspaceHostUnseenDismissed")
                defaults.set(stoppedUnseenAbsorbed, forKey: "PCodeWorkspaceStoppedUnseenAbsorbed")
            }

            var conductorProjectGroups: [ProjectGroup] {
                ProjectGroupBuilder.groups(
                    panes: panes,
                    projectPathForPane: { _ in projectPath },
                    history: recentInfos + hostedSessions.map(\.info),
                    detachedHostStatuses: allHostStatuses,
                    pinnedFolders: [projectPath],
                    hiddenFolders: []
                )
            }

            func isUnread(_ row: SidebarRow) -> Bool {
                ProjectGroup.isUnread(row, unseenIDs: unseenIDs)
            }

            func setUnread(_ unread: Bool, row: SidebarRow) {
                if case .pane(let pane) = row {
                    pane.unseen = unread
                    if let id = pane.sessionID {
                        if unread {
                            hostUnseenDismissed[id] = nil
                            unseenIDs.insert(id)
                        } else {
                            let liveHost = allHostStatuses[id] ?? pane.hostStatus
                            let stoppedEntry = liveHost == nil
                                ? HostStatus.stoppedUnseenEntry(forSessionID: id, in: hostsRoot)
                                : nil
                            Unread.applyMarkRead(
                                sessionID: id,
                                diskTurns: SessionInfo.diskTurnCount(sessionID: id, root: sessionsRoot),
                                savedTurns: historyByID[id]?.turns,
                                liveHost: liveHost,
                                stoppedEntry: stoppedEntry,
                                unseenIDs: &unseenIDs,
                                lastSeenTurns: &lastSeenTurns,
                                dismissedHostTokens: &hostUnseenDismissed,
                                stoppedAbsorbed: &stoppedUnseenAbsorbed
                            )
                        }
                    }
                    persist()
                    return
                }
                guard let id = row.sessionID else { return }
                if unread {
                    hostUnseenDismissed[id] = nil
                    unseenIDs.insert(id)
                } else {
                    let liveHost: HostStatus?
                    if case .hosted(let hosted) = row {
                        liveHost = allHostStatuses[id] ?? hosted.host
                    } else {
                        liveHost = allHostStatuses[id]
                    }
                    let stoppedEntry = liveHost == nil
                        ? HostStatus.stoppedUnseenEntry(forSessionID: id, in: hostsRoot)
                        : nil
                    Unread.applyMarkRead(
                        sessionID: id,
                        diskTurns: SessionInfo.diskTurnCount(sessionID: id, root: sessionsRoot),
                        savedTurns: historyByID[id]?.turns,
                        liveHost: liveHost,
                        stoppedEntry: stoppedEntry,
                        rowTurns: row.sessionTurns ?? 0,
                        unseenIDs: &unseenIDs,
                        lastSeenTurns: &lastSeenTurns,
                        dismissedHostTokens: &hostUnseenDismissed,
                        stoppedAbsorbed: &stoppedUnseenAbsorbed
                    )
                }
                persist()
            }

            func tasks(for projectPath: String) -> [BoardTask] {
                tasksByProject[Paths.normalize(projectPath)] ?? []
            }

            func setTaskDone(_ done: Bool, id: String, projectPath: String) {
                taskDoneCalls.append((id: id, done: done))
                let key = Paths.normalize(projectPath)
                guard var list = tasksByProject[key],
                      let idx = list.firstIndex(where: { $0.id == id })
                else { return }
                list[idx].done = done
                tasksByProject[key] = list
            }

            func statusResolution(for row: SidebarRow) -> SidebarStatus.Resolution {
                SidebarStatus.Resolution(
                    activity: .idle,
                    hasUnderlyingFailure: false,
                    isFailureAcknowledged: false,
                    failureReason: nil
                )
            }

            func close(_ pane: SessionPane, stopHost: Bool) {}
            func info(for pane: SessionPane) -> SessionInfo? { pane.sessionID.flatMap { historyByID[$0] } }
            func displayTitle(for pane: SessionPane) -> String { pane.sessionID ?? "" }
            func isStarred(_ sessionID: String?) -> Bool { false }
            func attention(for sessionID: String?) -> SessionAttention? { nil }

            func simulateHostUpdate(_ statuses: [String: HostStatus]) {
                allHostStatuses = statuses
                for (id, host) in statuses
                where Unread.hostReportsUnseen(host, dismissedHostTokens: hostUnseenDismissed)
                    && !unseenIDs.contains(id)
                {
                    unseenIDs.insert(id)
                }
                hostUnseenDismissed = Unread.pruneDismissedHosts(
                    hostUnseenDismissed, liveStatuses: statuses
                )
                persist()
            }

            func simulateHistoryReload(diskSessions: [(id: String, turns: Int)]) {
                let stoppedEntries = HostStatus.stoppedUnseenEntries(in: hostsRoot)
                let reconciled = Unread.reconcileTurnCounts(
                    sessions: diskSessions,
                    lastSeenTurns: lastSeenTurns,
                    seeded: true,
                    currentUnseen: unseenIDs,
                    viewedSessionID: nil,
                    stoppedUnseen: stoppedEntries.mapValues(\.updated),
                    stoppedAbsorbed: stoppedUnseenAbsorbed,
                    stoppedUnseenTokens: stoppedEntries.compactMapValues(\.hostUnseenToken),
                    dismissedHostTokens: hostUnseenDismissed
                )
                lastSeenTurns = reconciled.lastSeenTurns
                stoppedUnseenAbsorbed = reconciled.stoppedAbsorbed
                hostUnseenDismissed = reconciled.dismissedHostTokens
                for id in reconciled.newlyUnseen {
                    hostUnseenDismissed[id] = nil
                    unseenIDs.insert(id)
                }
                persist()
            }
        }

        // 1) Recent session whose host already idle-stopped on disk before mark_done runs.
        let recentA = try writeSessionJSON(id: "31c0689b-0000-0000-0000-000000000001", title: "Session A", turns: 3)
        try writeStoppedHost(sessionID: recentA.id, hostID: "stop1111", turns: 1, updated: 450)
        // 2) Recent session with ONLY an archived linked task (must be ignored and reported in no_linked_task).
        let recentB = try writeSessionJSON(id: "1d9dd8af-0000-0000-0000-000000000002", title: "Session B", turns: 2)
        let archivedTask = BoardTask(
            id: "task-arch", title: "Old archived task", sessionID: recentB.id,
            extra: [TaskExtraField(key: "archived", value: "true")]
        )
        // 3) Resumed hosted session: cached history lags at 5 turns, disk session.json is already at 6,
        //    and per-host `HostEntry.turns` is 1 (restarted at 0 on resume).
        let hostedStaleInfo = try writeSessionJSON(id: "74fdbfe9-0000-0000-0000-000000000003", title: "Hosted C", turns: 5)
        let hostedDiskUpdated = try writeSessionJSON(id: hostedStaleInfo.id, title: "Hosted C", turns: 6)
        let hostedStatusH1 = HostStatus(
            hostID: "cafe1234", pid: 99, sessionID: hostedStaleInfo.id,
            state: "idle", title: "Hosted C", outcome: "done",
            turns: 1, unseen: true, updated: 500
        )
        let hostedRow = HostedSession(info: hostedStaleInfo, host: hostedStatusH1)
        // 4) Open pane whose pane.unseen is false while unseenIDs still holds its session ID.
        let paneInfo = try writeSessionJSON(id: "92eb259b-0000-0000-0000-000000000004", title: "Pane D", turns: 4)
        let paneSession = ComposerSession(
            directory: projectPath,
            resumeSessionID: paneInfo.id,
            launchHostID: "pane-host-d"
        )
        defer { paneSession.stop() }
        let openPane = SessionPane(
            composer: paneSession,
            directory: projectPath,
            projectPath: projectPath,
            sessionID: paneInfo.id
        )
        openPane.unseen = false

        defaults.set([recentA.id, recentB.id, hostedStaleInfo.id, paneInfo.id], forKey: "PCodeWorkspaceUnseenSessions")
        defaults.set([recentA.id: 2, recentB.id: 1, hostedStaleInfo.id: 5, paneInfo.id: 3], forKey: "PCodeWorkspaceLastSeenTurns")

        let store = FakeSessionStore(
            defaults: defaults,
            projectPath: projectPath,
            sessionsRoot: sessionsRoot,
            hostsRoot: hostsRoot,
            panes: [openPane],
            recentInfos: [recentA, recentB],
            hostedSessions: [hostedRow],
            tasks: [archivedTask]
        )

        // Before mark_done: recentA, recentB, hostedC show up in unread_only (openPane has pane.unseen == false).
        let before = ConductorWorkspaceRPC.listSessions(
            params: ["unread_only": true],
            workspace: store
        )
        #expect((before["count"] as? Int) == 3)

        // Call mark_done on all 4 sessions (none have active non-archived linked tasks).
        let doneRes = ConductorWorkspaceRPC.markDone(
            params: [
                "session_ids": [recentA.id, recentB.id, hostedStaleInfo.id, paneInfo.id],
                "done": true,
                "mark_read": true,
            ],
            workspace: store
        )
        #expect((doneRes["ok"] as? Bool) == true)
        #expect((doneRes["marked_read"] as? [String]) == [recentA.id, recentB.id, hostedStaleInfo.id, paneInfo.id])
        #expect((doneRes["no_linked_task"] as? [String]) == [recentA.id, recentB.id, hostedStaleInfo.id, paneInfo.id])
        #expect(store.taskDoneCalls.isEmpty)
        #expect(store.unseenIDs.isEmpty)
        // recentA absorbed its already-stopped file directly without adding to hostUnseenDismissed.
        #expect(store.stoppedUnseenAbsorbed[recentA.id] == 450)
        #expect(store.hostUnseenDismissed[recentA.id] == nil)
        // hostedC recorded cumulative disk turns (6) and host token "cafe1234:1".
        #expect(store.lastSeenTurns[hostedStaleInfo.id] == 6)
        #expect(store.hostUnseenDismissed[hostedStaleInfo.id] == "cafe1234:1")

        // Immediately after mark_done: unread_only is empty.
        let after = ConductorWorkspaceRPC.listSessions(
            params: ["unread_only": true],
            workspace: store
        )
        #expect((after["count"] as? Int) == 0)

        // Also verify markRead(all: true) clears an open pane whose pane.unseen == false while unseenIDs contains its ID.
        store.unseenIDs.insert(paneInfo.id)
        let markAllRes = ConductorWorkspaceRPC.markRead(
            params: ["all": true, "unread": false],
            workspace: store
        )
        #expect((markAllRes["updated_count"] as? Int) == 1)
        #expect(store.unseenIDs.isEmpty)

        // Simulate app restart reading back from the same persisted UserDefaults:
        // 1) Startup empty host snapshot before HostWatcher's first scan finishes
        // 2) Live host H1 still advertising unseen: true at per-host turns: 1
        // 3) Host H1 idle-stops (disappears from liveStatuses and writes hosts/stopped/<id>.json)
        // 4) History reload reconciles disk session.json (turns: 6) and stopped files
        let restarted = FakeSessionStore(
            defaults: defaults,
            projectPath: projectPath,
            sessionsRoot: sessionsRoot,
            hostsRoot: hostsRoot,
            recentInfos: [recentA, recentB, paneInfo],
            hostedSessions: [HostedSession(info: hostedDiskUpdated, host: hostedStatusH1)]
        )
        restarted.simulateHostUpdate([:])
        restarted.simulateHostUpdate([hostedStaleInfo.id: hostedStatusH1])
        try writeStoppedHost(sessionID: hostedStaleInfo.id, hostID: "cafe1234", turns: 1, updated: 600)
        restarted.hostedSessions = []
        restarted.simulateHostUpdate([:])
        restarted.simulateHistoryReload(
            diskSessions: [(recentA.id, 3), (recentB.id, 2), (hostedStaleInfo.id, 6), (paneInfo.id, 4)]
        )

        let afterRestart = ConductorWorkspaceRPC.listSessions(
            params: ["unread_only": true],
            workspace: restarted
        )
        #expect((afterRestart["count"] as? Int) == 0)
        #expect(restarted.unseenIDs.isEmpty)
        #expect(restarted.hostUnseenDismissed.isEmpty)

        // Later, a new resumed host H2 runs 1 detached turn (per-host turns == 1) on hostedC ->
        // MUST mark unread (not suppressed by H1's prior dismissal).
        let hostedStatusH2 = HostStatus(
            hostID: "beef5678", pid: 100, sessionID: hostedStaleInfo.id,
            state: "idle", title: "Hosted C", outcome: "done",
            turns: 1, unseen: true, updated: 900
        )
        restarted.simulateHostUpdate([hostedStaleInfo.id: hostedStatusH2])
        #expect(restarted.unseenIDs == [hostedStaleInfo.id])
    }

    @Test
    func conductorProfileWorkspaceParsingDisplayNamesAndDetection() throws {
        let profileID = try #require(UUID(uuidString: "12345678-1234-5678-9abc-123456789abc"))
        let env = ["XDG_STATE_HOME": "/tmp/pcode-test-state"]
        let profileDir = Conductor.directoryPath(profileID: profileID, environment: env)
        let defaultDir = Conductor.directoryPath(profileID: Profile.defaultID, environment: env)
        let canonicalOtherStateProfile = "/var/tmp/alt-state/pcode/conductor/profiles/\(profileID.uuidString.lowercased())"
        let canonicalHomeConductor = (NSHomeDirectory() as NSString)
            .appendingPathComponent(".local/state/pcode/conductor")
        let invalidUUIDPath = "/var/tmp/alt-state/pcode/conductor/profiles/not-a-uuid"

        // profileID extraction across active dir, nested subpath, and canonical alternate state root.
        #expect(Conductor.profileID(forWorkspace: profileDir, environment: env) == profileID)
        #expect(Conductor.profileID(forWorkspace: profileDir + "/drafts", environment: env) == profileID)
        #expect(Conductor.profileID(forWorkspace: canonicalOtherStateProfile, environment: env) == profileID)
        #expect(Conductor.profileID(forWorkspace: defaultDir, environment: env) == nil)
        #expect(Conductor.profileID(forWorkspace: invalidUUIDPath, environment: env) == nil)
        #expect(Conductor.profileID(forWorkspace: "/Users/test/repo", environment: env) == nil)

        // Display names resolve to "Conductor (<name>)" or "Conductor", never a raw UUID.
        #expect(Conductor.displayName(
            forWorkspace: profileDir, environment: env,
            profileName: { $0 == profileID ? "Work" : nil }
        ) == "Conductor (Work)")
        #expect(Conductor.displayName(
            forWorkspace: canonicalOtherStateProfile, environment: env,
            profileName: { $0 == profileID ? "Personal" : nil }
        ) == "Conductor (Personal)")
        #expect(Conductor.displayName(
            forWorkspace: profileDir, environment: env,
            profileName: { _ in nil }
        ) == "Conductor")
        #expect(Conductor.displayName(
            forWorkspace: profileDir, environment: env,
            profileName: { _ in "   " }
        ) == "Conductor")
        #expect(Conductor.displayName(forWorkspace: defaultDir, environment: env) == "Conductor")
        #expect(Conductor.displayName(forWorkspace: "/Users/test/repo", environment: env) == nil)

        // Hardened workspace and session detection covers canonical ~/.local/state/pcode/conductor,
        // alternate-XDG_STATE_HOME default-profile .../pcode/conductor (including trailing slashes),
        // canonical .../pcode/conductor/profiles/<uuid> (including uppercase UUIDs), and info.normalizedProjectPath.
        let alternateDefaultConductor = "/var/tmp/alt-state/pcode/conductor"
        let uppercaseUUIDProfile = "/var/tmp/alt-state/pcode/conductor/profiles/\(profileID.uuidString.uppercased())/"
        #expect(Conductor.isConductorWorkspace(canonicalHomeConductor, environment: env))
        #expect(Conductor.isConductorWorkspace(alternateDefaultConductor, environment: env))
        #expect(Conductor.isConductorWorkspace(alternateDefaultConductor + "/", environment: env))
        #expect(Conductor.displayName(forWorkspace: alternateDefaultConductor + "/", environment: env) == "Conductor")
        #expect(Conductor.isConductorWorkspace(canonicalOtherStateProfile, environment: env))
        #expect(Conductor.isConductorWorkspace(uppercaseUUIDProfile, environment: env))
        #expect(Conductor.profileID(forWorkspace: uppercaseUUIDProfile, environment: env) == profileID)
        #expect(Conductor.displayName(
            forWorkspace: uppercaseUUIDProfile, environment: env,
            profileName: { $0 == profileID ? "Work" : nil }
        ) == "Conductor (Work)")
        #expect(!Conductor.isConductorWorkspace(invalidUUIDPath, environment: env))

        let projectOnlyJSON = """
        {"id":"s-cond-proj","workspace":"/tmp/worktree-x","project":"\(canonicalOtherStateProfile)","updated":"2026-12-01T00:00:00+00:00","turns":1}
        """
        let projectOnlyInfo = try JSONDecoder().decode(SessionInfo.self, from: Data(projectOnlyJSON.utf8))
        #expect(Conductor.isConductorSession(projectOnlyInfo, environment: env))

        // Archived session subtitle and task peek target format Conductor profile workspaces cleanly.
        let archivedConductorJSON = """
        {"id":"s-cond-arch","workspace":"\(canonicalOtherStateProfile)","updated":"2026-12-01T00:00:00+00:00","turns":1}
        """
        let archivedConductorInfo = try JSONDecoder().decode(SessionInfo.self, from: Data(archivedConductorJSON.utf8))
        let archivedSubtitle = ArchivedSessions.subtitle(
            archivedConductorInfo,
            profileName: { $0 == profileID ? "Work" : nil }
        )
        #expect(archivedSubtitle == "Conductor (Work)")
        let taskPeek = PeekTarget.task(
            BoardTask(id: "t1", title: "Review fleet", body: ""),
            projectPath: canonicalOtherStateProfile,
            profileName: { $0 == profileID ? "Work" : nil }
        )
        #expect(taskPeek.subtitle == "Conductor (Work)")

        // Centralized helpers across conductorProjectName and session search never show raw UUIDs.
        #expect(Workspace.conductorProjectName(
            path: canonicalOtherStateProfile,
            in: [],
            profileName: { $0 == profileID ? "Work" : nil }
        ) == "Conductor (Work)")
        #expect(Workspace.conductorProjectName(
            path: canonicalOtherStateProfile,
            in: [],
            profileName: { _ in nil }
        ) == "Conductor")

        let searchRow = SessionSearchRow(
            id: "s1", title: "Status check", workspace: canonicalOtherStateProfile,
            worktreeName: nil, updatedDate: nil, turns: [])
        #expect(SessionSearchModel.folderDisplayName(
            for: searchRow,
            profileName: { $0 == profileID ? "Work" : nil }
        ) == "Conductor (Work)")
        #expect(SessionSearchModel.folderDisplayName(
            for: searchRow,
            profileName: { _ in nil }
        ) == "Conductor")
    }

    @Test @MainActor
    func clearingConductorModelPropagatesEffectiveDefaultToRunningConductor() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-conductor-clear-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = ["PCODE_CONFIG_DIR": dir.path, "XDG_STATE_HOME": dir.path]
        Preferences.set("model", value: "anthropic:claude-sonnet-4-6", environment: env)
        Conductor.saveModel("antigravity:gemini-4-neon", environment: env)

        #expect(
            Workspace.effectiveConductorModel("antigravity:gemini-4-neon", environment: env)
                == "antigravity:gemini-4-neon"
        )
        #expect(
            Workspace.effectiveConductorModel("", environment: env)
                == "anthropic:claude-sonnet-4-6"
        )

        // Non-default profile with its own default model resolves that profile's model.
        let workID = UUID()
        let workDir = dir.appendingPathComponent("profiles/\(workID.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        try Data(#"{"model": "openai-codex:gpt-5.4"}"#.utf8)
            .write(to: workDir.appendingPathComponent("preferences.json"))
        #expect(
            Workspace.effectiveConductorModel("", profileID: workID, environment: env)
                == "openai-codex:gpt-5.4"
        )

        // Clearing Conductor's model updates an already-running Conductor composer to the default
        // session model without overwriting the cleared `conductor_model` preference.
        let seed = SessionSeed(model: "antigravity:gemini-4-neon", effort: "high")
        let session = ComposerSession(
            directory: Conductor.ensureDirectoryExists(environment: env),
            resumeSessionID: nil,
            launchHostID: "conductor-clear-model",
            seed: seed,
            isConductor: true
        )
        defer { session.stop() }
        #expect(session.state.model == "antigravity:gemini-4-neon")

        Conductor.saveModel("", environment: env)
        Workspace.applyConductorDefaults(to: session, model: "", environment: env)

        #expect(session.state.model == "anthropic:claude-sonnet-4-6")
        #expect(session.pendingModel == "anthropic:claude-sonnet-4-6")
        #expect(Conductor.loadModel(environment: env).isEmpty)
    }
}
