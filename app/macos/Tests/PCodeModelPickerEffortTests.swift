import AppKit
import SwiftUI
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

    private func open(model: String, effort: String)
        -> (PCodeModelPickerEffort, Answers)
    {
        let session = PCodeComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "test-effort-column", seed: PCodeSessionSeed(model: model, effort: effort))
        let answers = Answers()
        let picker = PCodeNativeCommands.chooseModel(
            values: [Self.opus, Self.fable, Self.haiku, "chain:fast"], providers: ["claude", "chain"], current: model,
            context: PCodeNativeCommandsTests.context(PCodeNativeCommandsTests.Recorder())) { answers.all.append($0) }
        return (PCodeModelPickerEffort(picker: picker, session: session), answers)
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

    /// The same through the real card: AppKit's key events, from the search field's editor.
    @Test func arrowKeysInTheSearchFieldReachTheColumn() async throws {
        let (effort, answers) = open(model: Self.opus, effort: "medium")
        let picker = effort.picker
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 500), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PCodeNativePickerView(
            picker: picker, title: "Model", icon: "cpu", rowText: PCodeNativePickerView.modelText,
            column: AnyView(PCodeModelPickerEffortColumn(picker: picker, session: effort.session)))
            .frame(width: 450))
        defer {
            picker.cancel()
            effort.session.stop()
            window.close()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        for _ in 0..<100 where picker.onCommand == nil || picker.field?.window == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        window.makeFirstResponder(try #require(picker.field))
        func press(_ key: Int, code: UInt16) throws {
            let characters = String(UnicodeScalar(UInt32(key))!)
            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        let selected = picker.selected
        try press(NSRightArrowFunctionKey, code: 124)
        #expect(picker.columnIndex == 2)
        try press(NSDownArrowFunctionKey, code: 125)
        #expect(picker.columnIndex == 3 && picker.selected == selected)
        try press(NSLeftArrowFunctionKey, code: 123)
        #expect(picker.columnIndex == nil)
        try press(NSDownArrowFunctionKey, code: 125)
        #expect(picker.selected == selected + 1 && picker.columnIndex == nil)
        #expect(answers.all.isEmpty)
    }

    @Test func aChordTakesTheColumnsHighlightAlong() {
        let (effort, answers) = open(model: Self.opus, effort: "medium")
        defer {
            effort.picker.cancel()
            effort.session.stop()
        }
        _ = effort.handle(right, caretAtEnd: true)
        effort.step(up: true)
        #expect(effort.current == "high" && effort.picker.columnIndex == 3)
        #expect(answers.all.isEmpty)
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

    @Test func optionReturnInTheSearchFieldPicksAndSaves() {
        let (effort, _) = open(model: Self.opus, effort: "medium")
        defer { effort.session.stop() }
        PCodeModelPickerWorkers.toggle(picker: effort.picker, session: effort.session)
        effort.picker.query = "fable"
        #expect(effort.handle(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), caretAtEnd: true))
        #expect(effort.session.pendingChoiceCommands == ["/agents model \(Self.fable) --save"])
        #expect(effort.picker.isStopped)
    }

    @Test func theWorkersListSetsTheWorkersEffort() {
        let (effort, answers) = open(model: Self.opus, effort: "medium")
        defer { effort.session.stop() }
        effort.session.selectWorkers(.fixed(Self.fable))
        PCodeModelPickerWorkers.toggle(picker: effort.picker, session: effort.session)
        #expect(effort.model == Self.fable && effort.current == "default")
        #expect(effort.levels == PCodeAgentSettings.workerEffortLevels)

        // The chords leave the card open and the lead's effort alone.
        effort.step(up: true)
        #expect(effort.current == "high" && effort.picker.columnIndex == nil && answers.all.isEmpty)
        #expect(effort.session.pendingEffort == nil)

        // From the column, Return sets it and closes the card, as for the lead.
        _ = effort.handle(right, caretAtEnd: true)
        _ = effort.handle(down, caretAtEnd: true)
        _ = effort.handle(enter, caretAtEnd: true)
        #expect(effort.session.workers.effort == "xhigh" && answers.all == [nil])
        #expect(effort.session.pendingEffort == nil)
    }
}
