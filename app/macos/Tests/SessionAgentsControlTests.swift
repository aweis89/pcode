import Foundation
import Testing
@testable import Pcode

/// Focused tests for sub-agent worker selection in the composer: policy resolution order,
/// the model pill's worker label, the status-only Agents pill,
/// the ⌘L card's Workers list, saved session directory safety, and host decoding.
extension ComposerTests {
    private func io(global: [String: Any] = [:], sessions: [URL: [String: Any]] = [:]) -> SessionAgentSettingsIO {
        SessionAgentSettingsIO(read: { directory in
            guard let directory else { return global }
            return sessions[directory.standardizedFileURL] ?? [:]
        })
    }

    private func makeTempDirectory(prefix: String = "pcode-agents-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let fable = "claude:claude-fable-5-2"
    private static let opus = "claude:claude-opus-5-5"
    private static let neon = "antigravity:gemini-4-neon"

    @Test func workerResolutionIsTheSessionsPickThenSpillThenLead() {
        let lead = Self.fable
        for same in [[:], ["model": "same"], ["model": "auto"]] {
            let policy = SessionAgentPolicySnapshot.resolve(globalRaw: same, sessionRaw: [:])
            #expect(policy.effectiveWorker(lead: lead) == EffectiveWorker(spec: lead, source: .lead))
            #expect(policy.effectiveWorker(lead: lead, spillRoute: Self.neon)
                == EffectiveWorker(spec: Self.neon, source: .quotaSpill))
        }
        // A fixed default beats spill, whatever leads.
        let global = SessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "worker_effort": "low"], sessionRaw: [:])
        for lead in [Self.fable, Self.opus] {
            #expect(global.effectiveWorker(lead: lead, spillRoute: "google:x")
                == EffectiveWorker(spec: Self.neon, source: .globalDefault))
        }
        #expect(global.workers == WorkerChoice(model: .fixed(Self.neon), effort: "low"))
        // The session's own beats the default, and doesn't borrow the default model's effort.
        let session = SessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "worker_effort": "low"], sessionRaw: ["model": Self.opus])
        #expect(session.effectiveWorker(lead: lead) == EffectiveWorker(spec: Self.opus, source: .session))
        #expect(session.workers.effort == "default")
        let sessionSame = SessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon], sessionRaw: ["model": "same"])
        #expect(sessionSame.effectiveWorker(lead: lead).source == .lead)
        // A pick shows before the host has saved it.
        let picked = global.with(WorkerChoice(model: .fixed(Self.opus), effort: "high"))
        #expect(picked.effectiveWorker(lead: lead) == EffectiveWorker(spec: Self.opus, source: .session))
        #expect(global.with(nil) == global)
    }

    @Test func loadPolicyReadsSessionOverridesOnlyFromSavedSessionDirectory() throws {
        let sessionDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let reader = io(
            global: ["usage": "prefer", "model": Self.opus, "max_concurrent": 5],
            sessions: [sessionDir.standardizedFileURL: ["model": "same", "usage": "off"]])
        let loaded = SessionAgents.loadPolicy(sessionDirectory: sessionDir, io: reader)
        #expect(loaded.effectiveUsage == .off)
        #expect(loaded.workers.model == .same && loaded.workersAreOwn)
        #expect(loaded.maxConcurrent == 5)

        let missing = sessionDir.appendingPathComponent("missing", isDirectory: true)
        let global = SessionAgents.loadPolicy(sessionDirectory: missing, io: reader)
        #expect(global.effectiveUsage == .prefer)
        #expect(global.workers.model == .fixed(Self.opus) && !global.workersAreOwn)
    }

    @Test func modelPillShowsLeadArrowWorkerOnlyWhenWorkerDiffers() {
        let fixed = SessionAgentPolicySnapshot.resolve(globalRaw: ["model": Self.opus], sessionRaw: [:])
        let worker = SessionAgents.pillWorker(policy: fixed, lead: Self.fable, team: nil, spillRoute: nil)
        #expect(worker == EffectiveWorker(spec: Self.opus, source: .globalDefault))
        #expect(
            NativeSessionPaneContent.modelPillDisplay(model: Self.fable, team: nil, worker: worker)
                == ComposerModelPillDisplay(provider: "claude", model: "Fable 5.2", isTeam: false, worker: "Opus 5.5"))
        let tooltip = NativeSessionPaneContent.modelPillTooltip(
            model: Self.fable, team: nil, rateLimitFallbackFrom: "", interactive: false, worker: worker)
        #expect(tooltip.contains("Workers: \(Self.opus)"))
        #expect(tooltip.contains("your default for new sessions"))

        // Same as lead: no worker label, the plain provider pill.
        let bare = SessionAgentPolicySnapshot.default
        #expect(SessionAgents.pillWorker(policy: bare, lead: Self.fable, team: nil, spillRoute: nil) == nil)
        // Workers set to the lead's own model show nothing either.
        #expect(SessionAgents.pillWorker(policy: fixed, lead: Self.opus, team: nil, spillRoute: nil) == nil)

        // Quota spill and session overrides say where they came from.
        let spill = SessionAgents.pillWorker(policy: bare, lead: Self.fable, team: nil, spillRoute: Self.neon)
        #expect(spill?.source == .quotaSpill)
        #expect(SessionAgents.sourceDescription(spill!).contains("Quota spill"))
        let session = SessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: ["model": Self.neon])
        let sessionWorker = SessionAgents.pillWorker(policy: session, lead: Self.fable, team: nil, spillRoute: nil)
        #expect(sessionWorker?.source == .session)
        #expect(SessionAgents.sourceDescription(sessionWorker!).contains("this session"))

        // A model team names its own worker; the worker label never replaces it.
        let team = ModelTeamInfo(name: "duo", lead: Self.fable, worker: Self.neon)
        #expect(SessionAgents.pillWorker(policy: fixed, lead: Self.fable, team: team, spillRoute: nil) == nil)
    }

    @Test func agentsPillIsHiddenWhenIdleAndCountsActiveWorkers() {
        #expect(SessionAgentsPillDisplay.make(activeCount: 0) == nil)
        #expect(SessionAgentsPillDisplay.make(activeCount: -1, waitingCount: 2) == nil)

        let one = SessionAgentsPillDisplay.make(activeCount: 1)
        #expect(one?.label == "1 agent")
        #expect(one?.tone == .active)
        #expect(one?.tooltip.contains("Sub-agent Overview") == true)

        let waiting = SessionAgentsPillDisplay.make(activeCount: 2, waitingCount: 5)
        #expect(waiting?.label == "2 agents")
        #expect(waiting?.tone == .waiting)
        #expect(waiting?.waitingCount == 2)
        #expect(waiting?.icon == "questionmark.circle.fill")

        let passive = SessionAgentsPillDisplay.make(activeCount: 3, interactive: false)
        #expect(passive?.tooltip.contains("click") == false)
    }

    @MainActor private func openCard(on model: String, team: ModelTeamInfo? = nil)
        -> (TerminalPicker, ComposerSession, () -> [String?])
    {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "test-workers-list",
            seed: SessionSeed(model: model, team: team, effort: "medium"))
        final class Box { var answers: [String?] = [] }
        let box = Box()
        let picker = NativeCommands.chooseModel(
            values: ["team:duo", Self.fable, Self.neon, Self.opus], providers: ["claude", "antigravity", "team"],
            current: model,
            context: NativeCommandsTests.context(NativeCommandsTests.Recorder())) { box.answers.append($0) }
        return (picker, session, { box.answers })
    }

    @MainActor @Test func workersListSetsTheSessionsWorkersWhateverIsHighlighted() {
        let (picker, session, answers) = openCard(on: Self.fable)
        defer { session.stop() }
        picker.query = "opus"
        #expect(picker.current?.id == Self.opus)

        // Same as lead means the session's lead, not the row that was highlighted.
        ModelPickerWorkers.toggle(picker: picker, session: session)
        #expect(picker.layerTag == ModelPickerWorkers.tag && picker.query.isEmpty)
        #expect(picker.rows.map(\.id) == [ModelPickerWorkers.sameID, Self.fable, Self.neon, Self.opus])
        #expect(picker.current?.id == ModelPickerWorkers.sameID && picker.current?.marker == "current")
        #expect(picker.current?.detail == "Now Fable 5.2")

        // A team typed in is refused and the list stays.
        picker.query = "team:other"
        picker.accept()
        #expect(picker.layerTag != nil && picker.status.contains("can't run workers"))

        // A pick sets this session's workers, leaves its lead alone and closes the card.
        picker.query = "neon"
        picker.accept()
        #expect(session.workers == WorkerChoice(model: .fixed(Self.neon)))
        #expect(session.state.model == Self.fable && session.pendingModel == nil)
        #expect(session.pendingChoiceCommands == ["/agents model \(Self.neon)"])
        #expect(answers() == [nil])
    }

    @MainActor @Test func escapeGoesBackToTheLeadListAsItWas() {
        let (picker, session, answers) = openCard(on: Self.fable)
        defer {
            picker.cancel()
            session.stop()
        }
        picker.query = "opus"
        ModelPickerWorkers.toggle(picker: picker, session: session)
        picker.escape()
        #expect(picker.layerTag == nil && picker.query == "opus" && picker.current?.id == Self.opus)
        #expect(answers().isEmpty)
    }

    @MainActor @Test func aTeamHasNoWorkersToSet() {
        let (picker, session, _) = openCard(
            on: Self.fable, team: ModelTeamInfo(name: "duo", lead: Self.fable, worker: Self.neon))
        defer {
            picker.cancel()
            session.stop()
        }
        ModelPickerWorkers.toggle(picker: picker, session: session)
        #expect(picker.layerTag == nil)
        #expect(ModelPickerRoles.value(.workers, session: session) == SessionAgents.shortModelName(Self.neon))
    }

    @MainActor @Test func optionReturnAlsoSavesTheWorkersForNewSessions() {
        let (picker, session, _) = openCard(on: Self.fable)
        defer { session.stop() }
        ModelPickerWorkers.toggle(picker: picker, session: session)
        picker.query = "neon"
        session.acceptForNewSessions(picker)
        #expect(session.pendingChoiceCommands == ["/agents model \(Self.neon) --save"])
        // An ordinary pick after it is the session's alone again.
        session.selectWorkers(.same)
        #expect(session.pendingChoiceCommands.last == "/agents model same")
        session.saveForNewSessions(.lead)
        #expect(session.pendingChoiceCommands.last == "/model --save")
    }

    @MainActor @Test func aSavedLeadPickedBeforeTheHostAttachesKeepsItsName() {
        let (picker, session, _) = openCard(on: Self.fable)
        defer {
            picker.cancel()
            session.stop()
        }
        session.savesPick = true
        session.selectModel(Self.opus)
        session.savesPick = false
        // Another pick for this session alone must not become the default in its place.
        session.selectModel(Self.neon)
        #expect(session.pendingSavedModel == Self.opus && session.pendingModel == Self.neon)
        session.saveForNewSessions(.lead)
        #expect(session.pendingSavedModel == Self.neon && session.pendingChoiceCommands.isEmpty)
    }

    @MainActor @Test func aNewWorkerModelDropsTheOldOnesEffort() {
        let (picker, session, _) = openCard(on: Self.fable)
        defer {
            picker.cancel()
            session.stop()
        }
        session.selectWorkers(.fixed(Self.opus))
        session.setWorkerEffort("high")
        #expect(ModelPickerRoles.value(.workers, session: session) == "Opus 5.5 · High")
        #expect(ModelPickerRoles.value(.lead, session: session) == "Fable 5.2 · Medium")
        session.selectWorkers(.fixed(Self.neon))
        #expect(session.workers.effort == "default")
        // Once the host has saved the pick, the file is what shows.
        let saved = SessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: ["model": Self.neon])
        session.takeAgentsPolicy(saved)
        #expect(session.pickedWorkers == nil && session.workers.model == .fixed(Self.neon))
    }

    @MainActor @Test func defaultsRowComparesTheSessionWithNewOnes() {
        let (picker, session, _) = openCard(on: Self.fable)
        defer {
            picker.cancel()
            session.stop()
        }
        var defaults = NewSessionDefaults(model: Self.opus, effort: "medium")
        #expect(defaults.differ(from: session, role: .lead))
        #expect(defaults.summary(.lead) == "Opus 5.5 · Medium")
        defaults.take(from: session, role: .lead)
        #expect(!defaults.differ(from: session, role: .lead))
        #expect(!defaults.differ(from: session, role: .workers))
        session.selectWorkers(.fixed(Self.neon))
        #expect(defaults.differ(from: session, role: .workers))
        #expect(defaults.summary(.workers) == "Same as lead")
    }

    @Test func savedSessionDirectoryResolutionRejectsUnsavedSymlinksAndTraversal() throws {
        let root = try makeTempDirectory(prefix: "pcode-sessions-root")
        defer { try? FileManager.default.removeItem(at: root) }

        let savedDir = root.appendingPathComponent("sess-123", isDirectory: true)
        try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)

        let customDir = try makeTempDirectory(prefix: "pcode-custom-session")
        defer { try? FileManager.default.removeItem(at: customDir) }

        // Prefers explicit host-reported session_directory over sessionsRoot/sessionID.
        let resolvedReported = SavedSessionDirectory.resolve(
            reportedDirectory: customDir.path,
            sessionID: "sess-123",
            sessionsRoot: root
        )
        #expect(resolvedReported == customDir.standardizedFileURL)

        // Falls back to sessionsRoot/<sessionID> when reportedDirectory is empty.
        let resolvedByID = SavedSessionDirectory.resolve(
            reportedDirectory: "",
            sessionID: "sess-123",
            sessionsRoot: root
        )
        #expect(resolvedByID == savedDir.standardizedFileURL)

        // Unsaved sessions return nil (never a global or workspace directory).
        #expect(
            SavedSessionDirectory.resolve(reportedDirectory: "", sessionID: nil, sessionsRoot: root) == nil
        )
        #expect(
            SavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "nonexistent", sessionsRoot: root) == nil
        )

        // Path traversal in sessionID is rejected even if parent directory exists.
        #expect(
            SavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "../etc", sessionsRoot: root) == nil
        )
        #expect(
            SavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "a/b", sessionsRoot: root) == nil
        )

        // Symlinked session directories are rejected.
        let linkURL = root.appendingPathComponent("sess-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: savedDir)
        #expect(
            SavedSessionDirectory.resolve(reportedDirectory: linkURL.path, sessionID: nil, sessionsRoot: root) == nil
        )
        #expect(
            SavedSessionDirectory.resolve(reportedDirectory: nil, sessionID: "sess-link", sessionsRoot: root) == nil
        )
    }

    @Test func hostClientStateDecodesSessionDirectoryAndSavingFlag() {
        var state = HostClientState()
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
}
