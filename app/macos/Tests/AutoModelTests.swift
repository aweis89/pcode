import Foundation
import Testing
@testable import Pcode

/// Auto in the app: what new sessions start on, and how its pick shows and is overridden.
@MainActor
struct AutoModelTests {
    private static let opus = "claude:claude-opus-5-6"
    private static let astra = "openai-codex:gpt-6.3-astra"
    private static let pick = ["model": astra, "reason": "Codex: 70% left (5h)"]

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-auto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func seed(preferences: [String: Any], in dir: URL) throws -> SessionSeed {
        let data = try JSONSerialization.data(withJSONObject: preferences)
        try data.write(to: dir.appendingPathComponent("preferences.json"))
        return SessionSeed.load(directory: dir.path, configDir: dir, isFolderTrusted: { _ in true })
    }

    private func session(_ dir: URL, seed: SessionSeed, isConductor: Bool = false) -> ComposerSession {
        ComposerSession(
            directory: dir.path, resumeSessionID: nil, launchHostID: "deadbeef", seed: seed,
            catalogStore: CatalogStore(directory: dir.appendingPathComponent("catalogs")),
            history: PromptHistory(drafts: nil), isConductor: isConductor, loadDiskTeams: { [] })
    }

    @Test func aSavedAutoSeedsNewSessionsUntilTheHostHasPicked() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let auto = try seed(preferences: ["model": Self.opus, "auto_model": "on"], in: dir)
        #expect(auto.model == "auto")
        #expect(auto.auto == .undecided)
        let off = try seed(preferences: ["model": Self.opus, "auto_model": "off"], in: dir)
        #expect(off.model == Self.opus)
        #expect(off.auto == nil)
    }

    @Test func thePillSaysAutoChoseTheModelAndWhy() throws {
        let auto = try #require(AutoPickInfo.decode(Self.pick))
        let display = try #require(NativeSessionPaneContent.modelPillDisplay(model: Self.astra, team: nil, auto: auto))
        #expect(display.isAuto)
        #expect(display.model == "GPT-6.3 Astra")
        let plain = try #require(NativeSessionPaneContent.modelPillDisplay(model: Self.astra, team: nil))
        #expect(!plain.isAuto)
        #expect(ComposerToolbarLayout.modelWidth(
            display, showsProvider: true, showsWorker: true, isFallback: false, showsChevron: true)
            > ComposerToolbarLayout.modelWidth(
                plain, showsProvider: true, showsWorker: true, isFallback: false, showsChevron: true))
        let tooltip = NativeSessionPaneContent.modelPillTooltip(
            model: Self.astra, team: nil, rateLimitFallbackFrom: "", interactive: true, auto: auto)
        #expect(tooltip.hasPrefix("Auto picked \(Self.astra).\nCodex: 70% left (5h)."))
        #expect(tooltip.contains("for this session"))
        // Before the host has picked.
        #expect(NativeSessionPaneContent.modelPillDisplay(model: "auto", team: nil)?.model == "Auto")
    }

    @Test func thePickerRowSaysWhatItWouldChoose() throws {
        let list = NativeCommands.modelList(
            ["auto", Self.opus], providers: ["claude"], current: "auto", auto: AutoPickInfo.decode(Self.pick))
        let row = try #require((list["items"] as? [[String: Any]])?.first)
        #expect(row["label"] as? String == "Auto")
        #expect(row["detail"] as? String == "Now GPT-6.3 Astra · Codex: 70% left (5h)")
        #expect(row["marker"] as? String == "current")
    }

    @Test func pickingAModelOverridesAutoAndPickingAutoHandsItBack() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = session(dir, seed: SessionSeed(model: "auto", auto: .undecided))
        defer { session.stop() }
        #expect(session.cachedModelChoices().first == "auto")
        #expect(session.modelChoice == "auto")

        session.receive("session_state", [[
            "model": Self.astra, "auto": Self.pick, "auto_choice": Self.pick, "commands": [], "models": [Self.opus],
        ]], [:])
        #expect(session.state.model == Self.astra)
        #expect(session.modelChoice == "auto")

        // The model Auto chose, picked by name: the user's own now, so not a no-op.
        session.selectModel(Self.astra)
        #expect(session.state.auto == nil)
        #expect(session.pendingModel == Self.astra)
        #expect(session.modelChoice == Self.astra)

        session.selectModel("auto")
        #expect(session.pendingModel == "auto")
        #expect(session.state.auto != nil)
        #expect(session.modelChoice == "auto")
    }

    @Test func conductorKeepsASingleModel() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = session(dir, seed: SessionSeed(model: Self.opus, auto: .undecided), isConductor: true)
        defer { session.stop() }
        #expect(session.state.auto == nil)
        #expect(!session.cachedModelChoices().contains("auto"))
        session.selectModel("auto")
        #expect(session.state.model == Self.opus)
    }

    @Test func onlyWhetherAutoChoosesIsADefaultToSave() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = session(dir, seed: SessionSeed(model: Self.astra, auto: AutoPickInfo.decode(Self.pick)))
        defer { session.stop() }
        var defaults = NewSessionDefaults(auto: true, model: "auto")
        #expect(!defaults.differ(from: session, role: .lead))
        #expect(defaults.summary(.lead) == "Auto")
        session.selectModel(Self.opus)
        #expect(defaults.differ(from: session, role: .lead))
        defaults.take(from: session, role: .lead)
        #expect(!defaults.differ(from: session, role: .lead))
    }
}
