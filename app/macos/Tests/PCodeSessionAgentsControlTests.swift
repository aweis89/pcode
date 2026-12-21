import Foundation
import Testing
@testable import Ghostty

/// Focused tests for sub-agent worker selection in the composer: policy resolution order,
/// lead → worker pairings, the model pill's worker label, the status-only Agents pill,
/// the ⌘L Workers tab helpers, saved session directory safety, and host decoding.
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

    @Test func workerResolutionFollowsSessionPairingGlobalSpillLeadOrder() {
        let lead = Self.fable
        // (d) Nothing chose: quota spill when it has a route, else the lead.
        let bare = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: [:])
        #expect(bare.effectiveWorker(lead: lead) == PCodeEffectiveWorker(spec: lead, source: .lead))
        #expect(bare.effectiveWorker(lead: lead, spillRoute: Self.neon)
            == PCodeEffectiveWorker(spec: Self.neon, source: .quotaSpill))
        // Global `auto` is no choice, so it falls through to spill too.
        let globalAuto = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: ["model": "auto"], sessionRaw: [:])
        #expect(globalAuto.effectiveWorker(lead: lead, spillRoute: Self.neon).source == .quotaSpill)
        // An explicit global `same` is a choice: the lead, never spill.
        let globalSame = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: ["model": "same"], sessionRaw: [:])
        #expect(globalSame.effectiveWorker(lead: lead, spillRoute: Self.neon)
            == PCodeEffectiveWorker(spec: lead, source: .globalDefault))
        #expect(PCodeSessionAgents.pillWorker(policy: globalSame, lead: lead, team: nil, spillRoute: Self.neon) == nil)

        // A pairing back to the lead itself acts like `same`: the lead, beating global and spill.
        let selfPinned = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "workers": [lead: lead]], sessionRaw: [:])
        #expect(selfPinned.effectiveWorker(lead: lead, spillRoute: "google:x")
            == PCodeEffectiveWorker(spec: lead, source: .lead))
        // ...but only for that exact lead: another provider's same model still gets a real worker.
        let agLead = "antigravity:claude-fable-5-2"
        #expect(selfPinned.effectiveWorker(lead: agLead)
            == PCodeEffectiveWorker(spec: lead, source: .pairing(lead: lead)))

        // (c) A global spec beats spill.
        let global = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: ["model": Self.neon], sessionRaw: [:])
        #expect(global.effectiveWorker(lead: lead, spillRoute: "google:x")
            == PCodeEffectiveWorker(spec: Self.neon, source: .globalDefault))

        // (b) A pairing beats the global spec.
        let paired = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "workers": [lead: Self.opus]], sessionRaw: [:])
        #expect(paired.effectiveWorker(lead: lead, spillRoute: "google:x")
            == PCodeEffectiveWorker(spec: Self.opus, source: .pairing(lead: lead)))
        // Another lead doesn't match the pairing.
        #expect(paired.effectiveWorker(lead: Self.opus).source == .globalDefault)

        // (a) A session override beats everything; `same` means the lead; `auto` is no choice.
        let sessionFixed = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["workers": [lead: Self.opus]], sessionRaw: ["model": Self.neon])
        #expect(sessionFixed.effectiveWorker(lead: lead)
            == PCodeEffectiveWorker(spec: Self.neon, source: .sessionOverride))
        let sessionSame = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["workers": [lead: Self.opus]], sessionRaw: ["model": "same"])
        #expect(sessionSame.effectiveWorker(lead: lead)
            == PCodeEffectiveWorker(spec: lead, source: .sessionOverride))
        let sessionAuto = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["workers": [lead: Self.opus]], sessionRaw: ["model": "auto"])
        #expect(sessionAuto.effectiveWorker(lead: lead).source == .pairing(lead: lead))

        // Pairings live only in the global file.
        let sessionPairing = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: [:], sessionRaw: ["workers": [lead: Self.opus]])
        #expect(sessionPairing.workers.isEmpty)
        #expect(sessionPairing.effectiveWorker(lead: lead).source == .lead)
    }

    @Test func pairingMatchesExactSpecFirstThenModelNameAcrossProviders() {
        let workers = [
            "claude:claude-fable-5-2": Self.opus,
            "antigravity:claude-fable-5-2": Self.neon,
            "chain:fast": Self.opus,
        ]
        #expect(PCodeAgentSettings.pairedWorker(for: "claude:claude-fable-5-2", in: workers) == Self.opus)
        #expect(PCodeAgentSettings.pairedWorker(for: "antigravity:claude-fable-5-2", in: workers) == Self.neon)
        // No exact entry: same model from another provider (deterministically the first key).
        #expect(PCodeAgentSettings.pairingKey(for: "claude@work:claude-fable-5-2", in: workers)
            == "antigravity:claude-fable-5-2")
        #expect(PCodeAgentSettings.pairedWorker(for: "claude:claude-opus-5-5", in: workers) == nil)
        // Chains only match exactly.
        #expect(PCodeAgentSettings.pairedWorker(for: "chain:fast", in: workers) == Self.opus)
        #expect(PCodeAgentSettings.pairedWorker(for: "x:fast", in: workers) == nil)
        // Invalid entries are dropped on read.
        let parsed = PCodeAgentSettings.parseWorkers([
            Self.fable: Self.opus, "team:duo": Self.opus, Self.opus: "same", Self.neon: 3,
        ])
        #expect(parsed == [Self.fable: Self.opus])
    }

    @Test func loadPolicyReadsSessionOverridesOnlyFromSavedSessionDirectory() throws {
        let sessionDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: sessionDir) }
        let reader = io(
            global: ["usage": "prefer", "workers": [Self.fable: Self.opus], "max_concurrent": 5],
            sessions: [sessionDir.standardizedFileURL: ["model": "same", "usage": "off"]])
        let loaded = PCodeSessionAgents.loadPolicy(sessionDirectory: sessionDir, io: reader)
        #expect(loaded.effectiveUsage == .off)
        #expect(loaded.sessionModelOverride == .same)
        #expect(loaded.workers == [Self.fable: Self.opus])
        #expect(loaded.maxConcurrent == 5)
        #expect(loaded.hasSessionOverride)

        let missing = sessionDir.appendingPathComponent("missing", isDirectory: true)
        let global = PCodeSessionAgents.loadPolicy(sessionDirectory: missing, io: reader)
        #expect(global.effectiveUsage == .prefer)
        #expect(global.sessionModelOverride == nil)
        #expect(!global.hasSessionOverride)
    }

    @Test func modelPillShowsLeadArrowWorkerOnlyWhenWorkerDiffers() {
        let paired = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["workers": [Self.fable: Self.opus]], sessionRaw: [:])
        let worker = PCodeSessionAgents.pillWorker(policy: paired, lead: Self.fable, team: nil, spillRoute: nil)
        #expect(worker == PCodeEffectiveWorker(spec: Self.opus, source: .pairing(lead: Self.fable)))
        #expect(
            PCodeNativeSessionPaneContent.modelPillDisplay(model: Self.fable, team: nil, worker: worker)
                == PCodeComposerModelPillDisplay(provider: "claude", model: "Fable 5.2", isTeam: false, worker: "Opus 5.5"))
        let tooltip = PCodeNativeSessionPaneContent.modelPillTooltip(
            model: Self.fable, team: nil, rateLimitFallbackFrom: "", interactive: false, worker: worker)
        #expect(tooltip.contains("Workers: \(Self.opus)"))
        #expect(tooltip.contains("paired with Fable 5.2"))

        // Same as lead: no worker label, the plain provider pill.
        let bare = PCodeSessionAgentPolicySnapshot.default
        #expect(PCodeSessionAgents.pillWorker(policy: bare, lead: Self.fable, team: nil, spillRoute: nil) == nil)
        let sessionSame = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["workers": [Self.fable: Self.opus]], sessionRaw: ["model": "same"])
        #expect(PCodeSessionAgents.pillWorker(policy: sessionSame, lead: Self.fable, team: nil, spillRoute: nil) == nil)
        // A pairing back to the lead itself shows nothing either.
        let selfPaired = PCodeSessionAgentPolicySnapshot.resolve(
            globalRaw: ["model": Self.neon, "workers": [Self.fable: Self.fable]], sessionRaw: [:])
        #expect(PCodeSessionAgents.pillWorker(policy: selfPaired, lead: Self.fable, team: nil, spillRoute: nil) == nil)

        // Quota spill and session overrides say where they came from.
        let spill = PCodeSessionAgents.pillWorker(policy: bare, lead: Self.fable, team: nil, spillRoute: Self.neon)
        #expect(spill?.source == .quotaSpill)
        #expect(PCodeSessionAgents.sourceDescription(spill!).contains("Quota spill"))
        let session = PCodeSessionAgentPolicySnapshot.resolve(globalRaw: [:], sessionRaw: ["model": Self.neon])
        let sessionWorker = PCodeSessionAgents.pillWorker(policy: session, lead: Self.fable, team: nil, spillRoute: nil)
        #expect(sessionWorker?.source == .sessionOverride)
        #expect(PCodeSessionAgents.sourceDescription(sessionWorker!).contains("/agents"))

        // A model team names its own worker; the pairing label never replaces it.
        let team = PCodeModelTeamInfo(name: "duo", lead: Self.fable, worker: Self.neon)
        #expect(PCodeSessionAgents.pillWorker(policy: paired, lead: Self.fable, team: team, spillRoute: nil) == nil)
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

    @Test func modelPickerWorkersRowHelpers() {
        // Lead: the highlighted plain spec, else the current model; teams have no Workers choice.
        #expect(PCodeModelPickerWorkers.lead(highlighted: Self.opus, current: Self.fable) == Self.opus)
        #expect(PCodeModelPickerWorkers.lead(highlighted: nil, current: Self.fable) == Self.fable)
        #expect(PCodeModelPickerWorkers.lead(highlighted: "team:duo", current: Self.fable) == nil)

        // Choices: same provider first, catalog order kept, no lead, no teams, no duplicates.
        let catalog = ["team:duo", Self.neon, Self.fable, "claude:claude-sonnet-5", Self.opus, Self.neon]
        #expect(PCodeModelPickerWorkers.choices(lead: Self.fable, catalog: catalog)
            == ["claude:claude-sonnet-5", Self.opus, Self.neon])
        #expect(PCodeModelPickerWorkers.provider("claude@work:claude-opus-5-5") == "claude")

        // Current: nil (Same) unless a pairing applies and differs from the lead.
        #expect(PCodeModelPickerWorkers.current(lead: Self.fable, workers: [:]) == nil)
        #expect(PCodeModelPickerWorkers.current(lead: Self.fable, workers: [Self.fable: Self.fable]) == nil)
        #expect(PCodeModelPickerWorkers.current(lead: Self.fable, workers: [Self.fable: Self.opus]) == Self.opus)

        // A pick saves nil for Same (or the lead typed), a spec for a model or chain; teams can't.
        #expect(PCodeModelPickerWorkers.worker(picked: PCodeModelPickerWorkers.sameID, lead: Self.fable) == .success(nil))
        #expect(PCodeModelPickerWorkers.worker(picked: Self.fable, lead: Self.fable) == .success(nil))
        #expect(PCodeModelPickerWorkers.worker(picked: Self.opus, lead: Self.fable) == .success(Self.opus))
        #expect(PCodeModelPickerWorkers.worker(picked: "chain:fast", lead: Self.fable) == .success("chain:fast"))
        #expect(PCodeModelPickerWorkers.worker(picked: "team:duo", lead: Self.fable)
            == .failure(.init(spec: "team:duo")))
    }

    @MainActor @Test func modelPickerWorkersTabListsSearchesAndSaves() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PCodeAgentSettingsStore(directory: dir, environment: [:])
        let models = ["team:duo", Self.fable, Self.neon, Self.opus]
        var answers: [String?] = []
        let picker = PCodeNativeCommands.chooseModel(
            values: models, providers: ["claude", "antigravity", "team"], current: Self.fable,
            context: PCodeNativeCommandsTests.context(PCodeNativeCommandsTests.Recorder())) { answers.append($0) }
        defer { picker.cancel() }
        picker.query = "opus"
        #expect(picker.current?.id == Self.opus)

        // Workers for the highlighted lead: Same (checked, as nothing is paired) first, then the
        // lead's provider, never the lead or a team; a fresh search.
        PCodeModelPickerWorkers.toggle(picker: picker, store: store)
        #expect(picker.layerTag == Self.opus)
        #expect(picker.query.isEmpty)
        #expect(picker.rows.map(\.id) == [PCodeModelPickerWorkers.sameID, Self.fable, Self.neon])
        #expect(picker.rows.map(\.marker) == ["current", "", ""])
        #expect(picker.current?.id == PCodeModelPickerWorkers.sameID)

        // Search works as on the Model tab; a team typed in is refused and the tab stays.
        picker.query = "neon"
        #expect(picker.rows.map(\.id) == [Self.neon])
        picker.query = "team:other"
        picker.accept()
        #expect(picker.layerTag == Self.opus && picker.status.contains("can't run workers"))

        // A pick saves the pairing and goes back to the Model tab as it was, picking no lead.
        picker.query = "neon"
        picker.accept()
        #expect(store.settings.workers[Self.opus] == Self.neon)
        #expect(picker.layerTag == nil)
        #expect(picker.query == "opus" && picker.current?.id == Self.opus)
        #expect(answers.isEmpty)

        // Back on Workers the saved one is checked and highlighted; Esc goes back, then closes.
        PCodeModelPickerWorkers.toggle(picker: picker, store: store)
        #expect(picker.current?.id == Self.neon && picker.current?.marker == "current")
        #expect(picker.rows.first?.marker == "")
        picker.escape()
        #expect(picker.layerTag == nil && answers.isEmpty)

        // A team names its own worker: no Workers tab for it.
        picker.query = "duo"
        PCodeModelPickerWorkers.toggle(picker: picker, store: store)
        #expect(picker.layerTag == nil)
    }

    @MainActor @Test func modelPickerWorkersSearchKeepsTheLeadsProviderFirst() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PCodeAgentSettingsStore(directory: dir, environment: [:])
        let agyOpus = "antigravity:claude-opus-5-5"
        let picker = PCodeNativeCommands.chooseModel(
            values: [Self.fable, Self.opus, Self.neon, agyOpus], providers: ["claude", "antigravity", "team"],
            current: Self.fable,
            context: PCodeNativeCommandsTests.context(PCodeNativeCommandsTests.Recorder())) { _ in }
        defer { picker.cancel() }
        // The session is on Claude, but the lead being paired is on Antigravity.
        picker.query = "neon"
        PCodeModelPickerWorkers.toggle(picker: picker, store: store)
        #expect(picker.layerTag == Self.neon)
        picker.query = "opus"
        #expect(picker.rows.map(\.id) == [agyOpus, Self.opus])
        // The effort chords' path: the effort shows on the checked row and footer value, the
        // search and highlighted row stay, and it is saved for the lead.
        PCodeModelPickerWorkers.stepEffort(up: true, picker: picker, store: store)
        #expect(store.settings.workerEfforts[Self.neon] == "high")
        #expect(picker.query == "opus" && picker.current?.id == agyOpus)
        picker.query = "same"
        #expect(picker.current?.detail.contains("High effort") == true)
        PCodeModelPickerWorkers.setEffort(nil, picker: picker, store: store)
        #expect(store.settings.workerEfforts[Self.neon] == nil)
        #expect(picker.current?.detail.contains("effort") == false)
        // A refused pick's message goes once the search changes.
        picker.query = "team:x"
        picker.accept()
        #expect(!picker.status.isEmpty)
        picker.query = "team:"
        #expect(picker.status.isEmpty)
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
