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

    @Test @MainActor
    func markDoneClearsUnreadAndPersistsAcrossSubsequentReadsAndRestart() throws {
        let suiteName = "com.pcode.tests.conductor.markdone.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Could not create scratch UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let projectPath = PCodeWorkspace.normalizePath("/tmp/pcode-markdone-proj")
        func makeInfo(id: String, title: String, turns: Int) throws -> PCodeSessionInfo {
            let json = """
            {"id":"\(id)","workspace":"\(projectPath)","project":"\(projectPath)","updated":"2026-12-05T19:40:00+00:00","turns":\(turns),"status":"complete","title":"\(title)"}
            """
            return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
        }

        // Mirrors PCodeWorkspace's unread persistence keys & reconciliation against an isolated UserDefaults suite.
        @MainActor
        final class FakeSessionStore: PCodeConductorSessionStore {
            let defaults: UserDefaults
            let projectPath: String
            var recentInfos: [PCodeSessionInfo]
            var hostedSessions: [PCodeHostedSession]
            var tasksByProject: [String: [PCodeTask]]
            var unseenIDs: Set<String>
            var lastSeenTurns: [String: Int]
            var hostUnseenDismissed: [String: Int]
            var stoppedUnseenAbsorbed: [String: Double]
            var historyByID: [String: PCodeSessionInfo]
            var allHostStatuses: [String: PCodeHostStatus]

            init(
                defaults: UserDefaults,
                projectPath: String,
                recentInfos: [PCodeSessionInfo],
                hostedSessions: [PCodeHostedSession] = [],
                tasks: [PCodeTask] = [],
                historyByID: [String: PCodeSessionInfo]? = nil
            ) {
                self.defaults = defaults
                self.projectPath = projectPath
                self.recentInfos = recentInfos
                self.hostedSessions = hostedSessions
                self.tasksByProject = [projectPath: tasks]
                self.unseenIDs = Set(defaults.stringArray(forKey: "unseen") ?? [])
                self.lastSeenTurns = (defaults.dictionary(forKey: "lastSeenTurns") as? [String: Int]) ?? [:]
                self.hostUnseenDismissed = (defaults.dictionary(forKey: "hostUnseenDismissed") as? [String: Int]) ?? [:]
                self.stoppedUnseenAbsorbed = (defaults.dictionary(forKey: "stoppedUnseenAbsorbed") as? [String: Double]) ?? [:]
                self.historyByID = historyByID ?? Dictionary(
                    uniqueKeysWithValues: (recentInfos + hostedSessions.map(\.info)).map { ($0.id, $0) }
                )
                self.allHostStatuses = Dictionary(
                    uniqueKeysWithValues: hostedSessions.map { ($0.id, $0.host) }
                )
            }

            private func persist() {
                defaults.set(Array(unseenIDs), forKey: "unseen")
                defaults.set(lastSeenTurns, forKey: "lastSeenTurns")
                defaults.set(hostUnseenDismissed, forKey: "hostUnseenDismissed")
                defaults.set(stoppedUnseenAbsorbed, forKey: "stoppedUnseenAbsorbed")
            }

            var conductorProjectGroups: [PCodeProjectGroup] {
                PCodeWorkspace.buildProjectGroups(
                    panes: [],
                    projectPathForPane: { _ in projectPath },
                    history: recentInfos + hostedSessions.map(\.info),
                    detachedHostStatuses: allHostStatuses,
                    pinnedFolders: [projectPath],
                    hiddenFolders: []
                )
            }

            func isUnread(_ row: PCodeSidebarRow) -> Bool {
                PCodeProjectGroup.isUnread(row, unseenIDs: unseenIDs)
            }

            func setUnread(_ unread: Bool, row: PCodeSidebarRow) {
                guard let id = row.sessionID else { return }
                if unread {
                    hostUnseenDismissed[id] = nil
                    unseenIDs.insert(id)
                } else {
                    let rowTurns: Int
                    let liveHost: PCodeHostStatus?
                    switch row {
                    case .dormant(let info), .recent(let info):
                        rowTurns = info.turns
                        liveHost = allHostStatuses[id]
                    case .hosted(let hosted):
                        rowTurns = max(hosted.info.turns, hosted.host.turns)
                        liveHost = allHostStatuses[id] ?? hosted.host
                    case .pane:
                        rowTurns = 0
                        liveHost = allHostStatuses[id]
                    }
                    PCodeUnread.applyMarkRead(
                        sessionID: id,
                        savedTurns: historyByID[id]?.turns,
                        liveHost: liveHost,
                        rowTurns: rowTurns,
                        unseenIDs: &unseenIDs,
                        lastSeenTurns: &lastSeenTurns,
                        dismissedHostTurns: &hostUnseenDismissed
                    )
                }
                persist()
            }

            func tasks(for projectPath: String) -> [PCodeTask] {
                tasksByProject[PCodeWorkspace.normalizePath(projectPath)] ?? []
            }

            func setTaskDone(_ done: Bool, id: String, projectPath: String) {
                let key = PCodeWorkspace.normalizePath(projectPath)
                guard var list = tasksByProject[key],
                      let idx = list.firstIndex(where: { $0.id == id })
                else { return }
                list[idx].done = done
                tasksByProject[key] = list
            }

            func statusResolution(for row: PCodeSidebarRow) -> PCodeSidebarStatus.Resolution {
                PCodeSidebarStatus.Resolution(
                    activity: .idle,
                    hasUnderlyingFailure: false,
                    isFailureAcknowledged: false,
                    failureReason: nil
                )
            }

            func close(_ pane: PCodeSessionPane, stopHost: Bool) {}
            func info(for pane: PCodeSessionPane) -> PCodeSessionInfo? { nil }
            func displayTitle(for pane: PCodeSessionPane) -> String { "" }
            func isStarred(_ sessionID: String?) -> Bool { false }
            func attention(for sessionID: String?) -> PCodeSessionAttention? { nil }

            func simulateHostUpdate(_ statuses: [String: PCodeHostStatus]) {
                allHostStatuses = statuses
                for (id, host) in statuses
                where PCodeUnread.hostReportsUnseen(host, dismissedHostTurns: hostUnseenDismissed)
                    && !unseenIDs.contains(id)
                {
                    unseenIDs.insert(id)
                }
                hostUnseenDismissed = PCodeUnread.pruneDismissedHosts(
                    hostUnseenDismissed, liveStatuses: statuses
                )
                persist()
            }

            func simulateHistoryReload(
                diskSessions: [(id: String, turns: Int)],
                stoppedEntries: [String: PCodeHostStatus.StoppedUnseenEntry] = [:]
            ) {
                let reconciled = PCodeUnread.reconcileTurnCounts(
                    sessions: diskSessions,
                    lastSeenTurns: lastSeenTurns,
                    seeded: true,
                    currentUnseen: unseenIDs,
                    viewedSessionID: nil,
                    stoppedUnseen: stoppedEntries.mapValues(\.updated),
                    stoppedAbsorbed: stoppedUnseenAbsorbed,
                    stoppedUnseenTurns: stoppedEntries.mapValues(\.turns),
                    dismissedHostTurns: hostUnseenDismissed
                )
                lastSeenTurns = reconciled.lastSeenTurns
                stoppedUnseenAbsorbed = reconciled.stoppedAbsorbed
                for id in reconciled.newlyUnseen {
                    unseenIDs.insert(id)
                }
                persist()
            }
        }

        let recentA = try makeInfo(id: "31c0689b-0000-0000-0000-000000000001", title: "Session A", turns: 3)
        let recentB = try makeInfo(id: "1d9dd8af-0000-0000-0000-000000000002", title: "Session B", turns: 2)
        // Hosted session whose cached disk info (turns: 2) lags behind its live host (turns: 3, unseen: true).
        let hostedStaleInfo = try makeInfo(id: "74fdbfe9-0000-0000-0000-000000000003", title: "Hosted C", turns: 2)
        let hostedStatus = PCodeHostStatus(
            hostID: "cafe1234", pid: 99, sessionID: hostedStaleInfo.id,
            state: "idle", title: "Hosted C", outcome: "done",
            turns: 3, unseen: true, updated: 500
        )
        let hostedRow = PCodeHostedSession(info: hostedStaleInfo, host: hostedStatus)

        defaults.set([recentA.id, recentB.id, hostedStaleInfo.id], forKey: "unseen")
        defaults.set([recentA.id: 2, recentB.id: 1, hostedStaleInfo.id: 2], forKey: "lastSeenTurns")

        let store = FakeSessionStore(
            defaults: defaults,
            projectPath: projectPath,
            recentInfos: [recentA, recentB],
            hostedSessions: [hostedRow]
        )

        // Before mark_done: all 3 show up in list_sessions(unread_only: true).
        let before = PCodeConductorWorkspaceRPC.listSessions(
            params: ["unread_only": true],
            workspace: store
        )
        #expect((before["count"] as? Int) == 3)

        // Call mark_done on sessions with no linked board tasks.
        let doneRes = PCodeConductorWorkspaceRPC.markDone(
            params: [
                "session_ids": [recentA.id, recentB.id, hostedStaleInfo.id],
                "done": true,
                "mark_read": true,
            ],
            workspace: store
        )
        #expect((doneRes["ok"] as? Bool) == true)
        #expect((doneRes["marked_read"] as? [String]) == [recentA.id, recentB.id, hostedStaleInfo.id])
        #expect((doneRes["no_linked_task"] as? [String]) == [recentA.id, recentB.id, hostedStaleInfo.id])

        // Immediately after mark_done: unread_only is empty.
        let after = PCodeConductorWorkspaceRPC.listSessions(
            params: ["unread_only": true],
            workspace: store
        )
        #expect((after["count"] as? Int) == 0)

        // Simulate app restart reading back from the same persisted UserDefaults, including:
        // 1) Startup empty host snapshot before PCodeHostWatcher's first scan finishes
        // 2) Live host still advertising unseen: true at turn 3
        // 3) History reload once disk session.json catches up to turn 3 AND host idle-stops
        let hostedUpdatedInfo = try makeInfo(id: hostedStaleInfo.id, title: "Hosted C", turns: 3)
        let restarted = FakeSessionStore(
            defaults: defaults,
            projectPath: projectPath,
            recentInfos: [recentA, recentB],
            hostedSessions: [PCodeHostedSession(info: hostedUpdatedInfo, host: hostedStatus)]
        )
        restarted.simulateHostUpdate([:])
        restarted.simulateHostUpdate([hostedStaleInfo.id: hostedStatus])
        restarted.simulateHistoryReload(
            diskSessions: [(recentA.id, 3), (recentB.id, 2), (hostedStaleInfo.id, 3)],
            stoppedEntries: [
                recentA.id: PCodeHostStatus.StoppedUnseenEntry(updated: 550, turns: 3),
                hostedStaleInfo.id: PCodeHostStatus.StoppedUnseenEntry(updated: 600, turns: 3),
            ]
        )

        let afterRestart = PCodeConductorWorkspaceRPC.listSessions(
            params: ["unread_only": true],
            workspace: restarted
        )
        #expect((afterRestart["count"] as? Int) == 0)
        #expect(restarted.unseenIDs.isEmpty)
        #expect(restarted.lastSeenTurns[hostedStaleInfo.id] == 3)
    }
}
