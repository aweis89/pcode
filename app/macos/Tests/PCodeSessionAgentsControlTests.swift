import Foundation
import Testing
@testable import Pcode

/// Focused tests for sub-agent worker selection in the composer: policy resolution order,
/// the model pill's worker label, the status-only Agents pill,
/// the ⌘L card's Workers list, saved session directory safety, and host decoding.
extension PCodeComposerTests {
    private func io(global: [String: Any] = [:], sessions: [URL: [String: Any]] = [:]) -> PCodeSessionAgentSettingsIO {
        PCodeSessionAgentSettingsIO(read: { directory in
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
            let policy = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: same, sessionRaw: [:])
            #expect(policy.effectiveWorker(lead: lead) == PCodeEffectiveWorker(spec: lead, source: .lead))
            #expect(policy.effectiveWorker(lead: lead, spillRoute: Self.neon)
                == PCodeEffectiveWorker(spec: Self.neon, source: .quotaSpill))
        }
        // A fixed default beats spill, whatever leads.
        let global = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "worker_effort": "low"], sessionRaw: [:])
        for lead in [Self.fable, Self.opus] {
            #expect(global.effectiveWorker(lead: lead, spillRoute: "google:x")
                == PCodeEffectiveWorker(spec: Self.neon, source: .globalDefault))
        }
        #expect(global.workers == PCodeWorkerChoice(model: .fixed(Self.neon), effort: "low"))
        // The session's own beats the default, and doesn't borrow the default model's effort.
        let session = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "worker_effort": "low"], sessionRaw: ["model": Self.opus])
        #expect(session.effectiveWorker(lead: lead) == PCodeEffectiveWorker(spec: Self.opus, source: .session))
        #expect(session.workers.effort == "default")
        let sessionSame = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon], sessionRaw: ["model": "same"])
        #expect(sessionSame.effectiveWorker(lead: lead).source == .lead)
        // A pick shows before the host has saved it.
        let picked = global.with(PCodeWorkerChoice(model: .fixed(Self.opus), effort: "high"))
        #expect(picked.effectiveWorker(lead: lead) == PCodeEffectiveWorker(spec: Self.opus, source: .session))
        #expect(global.with(nil) == global)
    }

    @Test func loadPolicyReadsSessionOverridesOnlyFromSavedSessionDirectory() throws {
        let sessionDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let reader = io(
            global: ["usage": "prefer", "model": Self.opus, "max_concurrent": 5],
            sessions: [sessionDir.standardizedFileURL: ["model": "same", "usage": "off"]])
        let loaded = PCodeSessionAgents.loadPolicy(sessionDirectory: sessionDir, io: reader)
        #expect(loaded.effectiveUsage == .off)
        #expect(loaded.workers.model == .same && loaded.workersAreOwn)
        #expect(loaded.maxConcurrent == 5)

        let missing = sessionDir.appendingPathComponent("missing", isDirectory: true)
        let global = PCodeSessionAgents.loadPolicy(sessionDirectory: missing, io: reader)
        #expect(global.effectiveUsage == .prefer)
        #expect(global.workers.model == .fixed(Self.opus) && !global.workersAreOwn)
    }

    @Test func modelPillShowsLeadArrowWorkerOnlyWhenWorkerDiffers() {
        let fixed = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: ["model": Self.opus], sessionRaw: [:])
        let worker = PCodeSessionAgents.pillWorker(policy: fixed, lead: Self.fable, team: nil, spillRoute: nil)
        #expect(worker == PCodeEffectiveWorker(spec: Self.opus, source: .globalDefault))
        #expect(
            PCodeNativeSessionPaneContent.modelPillDisplay(model: Self.fable, team: nil, worker: worker)
                == PCodeComposerModelPillDisplay(provider: "claude", model: "Fable 5.2", isTeam: false, worker: "Opus 5.5"))
        let tooltip = PCodeNativeSessionPaneContent.modelPillTooltip(
            model: Self.fable, team: nil, rateLimitFallbackFrom: "", interactive: false, worker: worker)
        #expect(tooltip.contains("Workers: \(Self.opus)"))
        #expect(tooltip.contains("your default for new sessions"))

        // Same as lead: no worker label, the plain provider pill.
        let bare = PCodeSessionAgentPolicySnapshot.default
        #expect(PCodeSessionAgents.pillWorker(policy: bare, lead: Self.fable, team: nil, spillRoute: nil) == nil)
        // Workers set to the lead's own model show nothing either.
        #expect(PCodeSessionAgents.pillWorker(policy: fixed, lead: Self.opus, team: nil, spillRoute: nil) == nil)

        // Quota spill and session overrides say where they came from.
        let spill = PCodeSessionAgents.pillWorker(policy: bare, lead: Self.fable, team: nil, spillRoute: Self.neon)
        #expect(spill?.source == .quotaSpill)
        #expect(PCodeSessionAgents.sourceDescription(spill!).contains("Quota spill"))
        let session = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: ["model": Self.neon])
        let sessionWorker = PCodeSessionAgents.pillWorker(policy: session, lead: Self.fable, team: nil, spillRoute: nil)
        #expect(sessionWorker?.source == .session)
        #expect(PCodeSessionAgents.sourceDescription(sessionWorker!).contains("this session"))

        // A model team names its own worker; the worker label never replaces it.
        let team = PCodeModelTeamInfo(name: "duo", lead: Self.fable, worker: Self.neon)
        #expect(PCodeSessionAgents.pillWorker(policy: fixed, lead: Self.fable, team: team, spillRoute: nil) == nil)
    }

    @Test func agentsPillIsHiddenWhenIdleAndCountsActiveWorkers() {
        #expect(PCodeSessionAgentsPillDisplay.make(activeCount: 0) == nil)
        #expect(PCodeSessionAgentsPillDisplay.make(activeCount: -1, waitingCount: 2) == nil)

        let one = PCodeSessionAgentsPillDisplay.make(activeCount: 1)
        #expect(one?.label == "1 agent")
        #expect(one?.tone == .active)
        #expect(one?.tooltip.contains("Sub-agent Overview") == true)

        let waiting = PCodeSessionAgentsPillDisplay.make(activeCount: 2, waitingCount: 5)
        #expect(waiting?.label == "2 agents")
        #expect(waiting?.tone == .waiting)
        #expect(waiting?.waitingCount == 2)
        #expect(waiting?.icon == "questionmark.circle.fill")

        let passive = PCodeSessionAgentsPillDisplay.make(activeCount: 3, interactive: false)
        #expect(passive?.tooltip.contains("click") == false)
    }

    @MainActor private func openCard(on model: String, team: PCodeModelTeamInfo? = nil)
        -> (PCodePicker, PCodeComposerSession, () -> [String?])
    {
        let session = PCodeComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "test-workers-list",
            seed: PCodeSessionSeed(model: model, team: team, effort: "medium"))
        final class Box { var answers: [String?] = [] }
        let box = Box()
        let picker = PCodeNativeCommands.chooseModel(
            values: ["team:duo", Self.fable, Self.neon, Self.opus], providers: ["claude", "antigravity", "team"],
            current: model,
            context: PCodeNativeCommandsTests.context(PCodeNativeCommandsTests.Recorder())) { box.answers.append($0) }
        return (picker, session, { box.answers })
    }

    @MainActor @Test func workersListSetsTheSessionsWorkersWhateverIsHighlighted() {
        let (picker, session, answers) = openCard(on: Self.fable)
        defer { session.stop() }
        picker.query = "opus"
        #expect(picker.current?.id == Self.opus)

        // Same as lead means the session's lead, not the row that was highlighted.
        PCodeModelPickerWorkers.toggle(picker: picker, session: session)
        #expect(picker.layerTag == PCodeModelPickerWorkers.tag && picker.query.isEmpty)
        #expect(picker.rows.map(\.id) == [PCodeModelPickerWorkers.sameID, Self.fable, Self.neon, Self.opus])
        #expect(picker.current?.id == PCodeModelPickerWorkers.sameID && picker.current?.marker == "current")
        #expect(picker.current?.detail == "Now Fable 5.2")

        // A team typed in is refused and the list stays.
        picker.query = "team:other"
        picker.accept()
        #expect(picker.layerTag != nil && picker.status.contains("can't run workers"))

        // A pick sets this session's workers, leaves its lead alone and closes the card.
        picker.query = "neon"
        picker.accept()
        #expect(session.workers == PCodeWorkerChoice(model: .fixed(Self.neon)))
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
        PCodeModelPickerWorkers.toggle(picker: picker, session: session)
        picker.escape()
        #expect(picker.layerTag == nil && picker.query == "opus" && picker.current?.id == Self.opus)
        #expect(answers().isEmpty)
    }

    @MainActor @Test func aTeamHasNoWorkersToSet() {
        let (picker, session, _) = openCard(
            on: Self.fable, team: PCodeModelTeamInfo(name: "duo", lead: Self.fable, worker: Self.neon))
        defer {
            picker.cancel()
            session.stop()
        }
        PCodeModelPickerWorkers.toggle(picker: picker, session: session)
        #expect(picker.layerTag == nil)
        #expect(PCodeModelPickerRoles.value(.workers, session: session) == PCodeSessionAgents.shortModelName(Self.neon))
    }

    @MainActor @Test func optionReturnAlsoSavesTheWorkersForNewSessions() {
        let (picker, session, _) = openCard(on: Self.fable)
        defer { session.stop() }
        PCodeModelPickerWorkers.toggle(picker: picker, session: session)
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
        #expect(PCodeModelPickerRoles.value(.workers, session: session) == "Opus 5.5 · High")
        #expect(PCodeModelPickerRoles.value(.lead, session: session) == "Fable 5.2 · Medium")
        session.selectWorkers(.fixed(Self.neon))
        #expect(session.workers.effort == "default")
        // Once the host has saved the pick, the file is what shows.
        let saved = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: ["model": Self.neon])
        session.takeAgentsPolicy(saved)
        #expect(session.pickedWorkers == nil && session.workers.model == .fixed(Self.neon))
    }

    @MainActor @Test func defaultsRowComparesTheSessionWithNewOnes() {
        let (picker, session, _) = openCard(on: Self.fable)
        defer {
            picker.cancel()
            session.stop()
        }
        var defaults = PCodeNewSessionDefaults(model: Self.opus, effort: "medium")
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
}
