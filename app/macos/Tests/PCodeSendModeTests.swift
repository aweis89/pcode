import AppKit
import Testing
@testable import Pcode

/// The Send button's modes: its symbol, hold and right-click menu, and the placeholder.
@MainActor
struct PCodeSendModeTests {
    @Test func everyModeSaysWhatEnterDoes() {
        #expect(PCodeSendMode.allCases.map(\.rawValue) == ["steering", "queue", "interrupt"])
        #expect(Set(PCodeSendMode.allCases.map(\.symbol)).count == 3)
        #expect(PCodeSendMode.steering.symbol == "arrow.up")
        #expect(PCodeSendMode(named: "from the future") == .steering)
        #expect(PCodeSendMode.steering.placeholder() == "Steer the reply… ⌃S to queue or interrupt")
        #expect(PCodeSendMode.queue.placeholder() == "Queue for after this reply… ⌃S to interrupt or steer")
        #expect(PCodeSendMode.steering.placeholder(offering: PCodeSendMode.sideModes) == "Steer the reply… ⌃S to queue")
        #expect(PCodeSendMode.queue.next(in: PCodeSendMode.sideModes) == .steering)
    }

    @Test func aNarrowEditorDropsTheHintWhole() {
        let font = NSFont.systemFont(ofSize: 15)
        let text = PCodeSendMode.steering.placeholder()
        #expect(PCodeComposerTextView.fittedPlaceholder(text, width: 600, font: font) == text)
        #expect(PCodeComposerTextView.fittedPlaceholder(text, width: 180, font: font) == "Steer the reply…")
        #expect(PCodeComposerTextView.fittedPlaceholder("Reply", width: 5, font: font) == "Reply")
    }

    @Test func theComposerHintGoesOnePartAtATime() {
        let font = NSFont.systemFont(ofSize: 15)
        let text = PCodeComposerEditorView.placeholder
        let forms = [text, "Message pcode… / for commands and skills", "Message pcode…"]
        #expect(PCodeComposerTextView.placeholderForms(text) == forms)
        for form in forms {
            let width = (form as NSString).size(withAttributes: [.font: font]).width
            #expect(PCodeComposerTextView.fittedPlaceholder(text, width: width + 1, font: font) == form)
        }
    }

    private final class Log {
        var clicks = 0
        var menus: [NSMenu] = []
        var picked: PCodeSendMode?
    }

    private func button(_ log: Log) -> PCodeSendModeMenuView {
        let view = PCodeSendModeMenuView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
        view.mode = .queue
        view.onClick = { log.clicks += 1 }
        view.onSelect = { log.picked = $0 }
        view.present = { menu, _ in log.menus.append(menu) }
        return view
    }

    private func event(_ type: NSEvent.EventType, x: CGFloat = 12, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 12), modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func aClickSendsAndADragOffDoesNot() throws {
        let log = Log(), view = button(log)
        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseUp(with: try event(.leftMouseUp))
        #expect(log.clicks == 1)
        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 80))
        view.mouseUp(with: try event(.leftMouseUp, x: 80))
        #expect(log.clicks == 1 && log.menus.isEmpty)
    }

    @Test func holdingOpensTheMenuInsteadOfSending() throws {
        let log = Log(), view = button(log)
        view.mouseDown(with: try event(.leftMouseDown))
        RunLoop.main.run(until: Date().addingTimeInterval(PCodeSendModeMenuView.holdDelay + 0.15))
        view.mouseUp(with: try event(.leftMouseUp))
        #expect(log.menus.count == 1 && log.clicks == 0)
    }

    @Test func rightClickAndControlClickOfferTheModesWithExplanations() throws {
        let log = Log(), view = button(log)
        view.rightMouseDown(with: try event(.rightMouseDown))
        view.mouseDown(with: try event(.leftMouseDown, flags: .control))
        #expect(log.menus.count == 2)
        let items = try #require(log.menus.first).items.filter { $0.action != nil }
        #expect(items.map(\.title) == ["Steer", "Queue", "Interrupt"])
        #expect(items.map(\.subtitle) == PCodeSendMode.allCases.map(\.explanation))
        #expect(items.map(\.state) == [.off, .on, .off])
        let menu = try #require(log.menus.first)
        menu.performActionForItem(at: menu.index(of: items[2]))
        #expect(log.picked == .interrupt)
    }

    @Test func aSideModelPickCanOnlyQueue() {
        let session = PCodeComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let input = session.btwInput
        #expect(input.sendMode == .steering && input.sendModes == PCodeSendMode.sideModes)
        input.targetEffort = "high"
        #expect(input.sendMode == .queue && input.sendModes == [.queue])
        input.sendMode = .steering
        #expect(input.sendMode == .queue)
        #expect(input.sendMode.placeholder(offering: input.sendModes) == "Queue for after this reply…")
        input.targetEffort = nil
        #expect(input.sendMode == .steering)
    }

    @Test func aSideAnswerShowsWhatWaitsForIt() throws {
        let state = try #require(PCodeAsideState(json: [
            "id": "a", "question": "Why?", "steers": ["only tests"], "queued": ["then docs"],
        ]))
        #expect(state.pendingPrompts.map(\.text) == ["only tests", "then docs"])
        #expect(state.pendingPrompts.map(\.mode) == [.steering, .queued])
    }

    @Test func aPickLastsForOneSendAndTheDefaultNeedsNone() {
        let session = PCodeComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let standard = session.nextSendMode
        let other = standard == "queue" ? "interrupt" : "queue"
        session.selectSendMode(other)
        #expect(session.nextSendMode == other && session.sendModeOnce == other)
        session.selectSendMode(standard)
        #expect(session.sendModeOnce == nil)
    }
}
