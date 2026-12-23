import AppKit
import Testing
@testable import Pcode

/// The effort column beside the models in the composer's model card.
@MainActor
struct PCodeModelPickerEffortTests {
    private static let opus = "claude:claude-opus-5-5"
    private static let fable = "claude:claude-fable-5-2"
    private static let haiku = "claude:claude-haiku-5-5"

    private let right = #selector(NSResponder.moveRight(_:))
    private let left = #selector(NSResponder.moveLeft(_:))
    private let down = #selector(NSResponder.moveDown(_:))
    private let enter = #selector(NSResponder.insertNewline(_:))
    private let escape = #selector(NSResponder.cancelOperation(_:))

    private final class Answers { var all: [String?] = [] }

    private func open(model: String, effort: String, store: PCodeAgentSettingsStore? = nil)
        -> (PCodeModelPickerEffort, Answers)
    {
        let session = PCodeComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "test-effort-column", seed: PCodeSessionSeed(model: model, effort: effort))
        let answers = Answers()
        let picker = PCodeNativeCommands.chooseModel(
            values: [Self.opus, Self.fable, Self.haiku, "chain:fast"], providers: ["claude", "chain"], current: model,
            context: PCodeNativeCommandsTests.context(PCodeNativeCommandsTests.Recorder())) { answers.all.append($0) }
        return (PCodeModelPickerEffort(picker: picker, session: session, store: store ?? .shared), answers)
    }

    @Test func effortIsTheCheckedModelsWhateverIsHighlighted() {
        let (effort, answers) = open(model: Self.opus, effort: "medium")
        defer { effort.session.stop() }
        effort.picker.query = "fable"
        #expect(effort.picker.current?.id == Self.fable)
        #expect(effort.model == Self.opus && effort.current == "medium")
        #expect(effort.levels == PCodeComposerSession.effortLevels)

        effort.select("high")
        // The card closes without picking the highlighted model.
        #expect(answers.all == [nil])
        #expect(effort.session.state.model == Self.opus)
        #expect(effort.session.pendingEffort == "high")
    }

    @Test func pickingTheCurrentLevelOnlyCloses() {
        let (effort, answers) = open(model: Self.opus, effort: "medium")
        defer { effort.session.stop() }
        effort.select("medium")
        #expect(answers.all == [nil])
        #expect(effort.session.pendingEffort == nil)
    }

    @Test func arrowsMoveIntoTheColumnAndBack() {
        let (effort, answers) = open(model: Self.opus, effort: "medium")
        defer { effort.session.stop() }
        let picker = effort.picker
        // Mid-search, → moves the caret; ↓ and Return stay the list's.
        #expect(!effort.handle(right, caretAtEnd: false))
        #expect(!effort.handle(down, caretAtEnd: true) && !effort.handle(enter, caretAtEnd: true))
        #expect(picker.columnIndex == nil)

        #expect(effort.handle(right, caretAtEnd: true))
        #expect(picker.columnIndex == 2)
        #expect(effort.handle(left, caretAtEnd: true) && picker.columnIndex == nil)
        _ = effort.handle(right, caretAtEnd: true)
        #expect(effort.handle(escape, caretAtEnd: true) && picker.columnIndex == nil)
        #expect(answers.all.isEmpty)

        // Typing goes back to the list.
        _ = effort.handle(right, caretAtEnd: true)
        picker.query = "f"
        #expect(picker.columnIndex == nil)

        _ = effort.handle(right, caretAtEnd: true)
        for _ in 0..<9 { _ = effort.handle(down, caretAtEnd: true) }
        #expect(picker.columnIndex == effort.levels.count - 1)
        #expect(effort.handle(enter, caretAtEnd: true))
        #expect(effort.session.pendingEffort == "xhigh" && answers.all == [nil])
    }

    @Test func aModelWithoutEffortHasNoColumnToEnter() {
        let (effort, _) = open(model: Self.haiku, effort: "n/a")
        defer {
            effort.picker.cancel()
            effort.session.stop()
        }
        #expect(effort.levels.isEmpty)
        #expect(!effort.handle(right, caretAtEnd: true))
        #expect(effort.picker.columnIndex == nil)
    }

    @Test func theWorkersTabSetsItsLeadsWorkerEffort() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PCodeAgentSettingsStore(directory: dir, environment: [:])
        let (effort, answers) = open(model: Self.opus, effort: "medium", store: store)
        defer {
            effort.picker.cancel()
            effort.session.stop()
        }
        effort.picker.query = "fable"
        PCodeModelPickerWorkers.toggle(picker: effort.picker, store: store)
        #expect(effort.model == Self.fable && effort.current == "default")
        #expect(effort.levels == ["default"] + PCodeAgentSettings.workerEffortLevels)

        effort.select("low")
        #expect(store.settings.workerEfforts[Self.fable] == "low" && effort.current == "low")
        effort.select("default")
        #expect(store.settings.workerEfforts[Self.fable] == nil)
        // The card stays open, and the session's own effort is untouched.
        #expect(answers.all.isEmpty && effort.picker.layerTag == Self.fable)
        #expect(effort.session.pendingEffort == nil)

        store.setPairing(lead: Self.fable, worker: "chain:fast")
        #expect(effort.levels.isEmpty)
    }
}
