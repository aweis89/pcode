import AppKit
import Testing
@testable import Pcode

/// The Send button's modes: its symbol, hold and right-click menu, and the placeholder.
@MainActor
struct SendModeTests {
    @Test func everyModeSaysWhatEnterDoes() {
        #expect(SendMode.allCases.map(\.rawValue) == ["steering", "queue", "interrupt"])
        #expect(Set(SendMode.allCases.map(\.symbol)).count == 3)
        #expect(SendMode.steering.symbol == "arrow.up")
        #expect(SendMode(named: "from the future") == .steering)
        #expect(SendMode.steering.placeholder() == "Steer the reply… ⌃s to queue or interrupt")
        #expect(SendMode.queue.placeholder() == "Queue for after this reply… ⌃s to interrupt or steer")
        #expect(SendMode.steering.placeholder(offering: SendMode.sideModes) == "Steer the reply… ⌃s to queue")
        #expect(SendMode.queue.next(in: SendMode.sideModes) == .steering)
    }

    @Test func aNarrowEditorDropsTheHintWhole() {
        let font = NSFont.systemFont(ofSize: 15)
        let text = SendMode.steering.placeholder()
        #expect(ComposerTextView.fittedPlaceholder(text, width: 600, font: font) == text)
        #expect(ComposerTextView.fittedPlaceholder(text, width: 180, font: font) == "Steer the reply…")
        #expect(ComposerTextView.fittedPlaceholder("Reply", width: 5, font: font) == "Reply")
    }

    @Test func theComposerHintGoesOnePartAtATime() {
        let font = NSFont.systemFont(ofSize: 15)
        let text = ComposerEditorView.placeholder
        let forms = [text, "Message pcode… / for commands and skills", "Message pcode…"]
        #expect(ComposerTextView.placeholderForms(text) == forms)
        for form in forms {
            let width = (form as NSString).size(withAttributes: [.font: font]).width
            #expect(ComposerTextView.fittedPlaceholder(text, width: width + 1, font: font) == form)
        }
    }

    @Test func theHintsShortcutIsSmallerThanItsWords() {
        let font = NSFont.systemFont(ofSize: 20)
        func size(_ text: String, at word: String) -> CGFloat? {
            let at = (text as NSString).range(of: word).location
            let drawn = ComposerTextView.styledPlaceholder(text, font: font)
            return (drawn.attribute(.font, at: at, effectiveRange: nil) as? NSFont)?.pointSize
        }
        let text = SendMode.steering.placeholder()
        #expect(size(text, at: "⌃") == 16 && size(text, at: "s to") == 16)
        #expect(size(text, at: "Steer") == 20 && size(text, at: " to queue") == 20)
        #expect(ComposerTextView.shortcutRanges(in: ComposerEditorView.placeholder).isEmpty)
    }

    private final class Log {
        var clicks = 0
        var menus: [NSMenu] = []
        var picked: SendMode?
    }

    private func button(_ log: Log) -> SendModeMenuView {
        let view = SendModeMenuView(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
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
        RunLoop.main.run(until: Date().addingTimeInterval(SendModeMenuView.holdDelay + 0.15))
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
        #expect(items.map(\.subtitle) == SendMode.allCases.map(\.explanation))
        #expect(items.map(\.state) == [.off, .on, .off])
        let menu = try #require(log.menus.first)
        menu.performActionForItem(at: menu.index(of: items[2]))
        #expect(log.picked == .interrupt)
    }

    @Test func aSideModelPickCanOnlyQueue() {
        let session = ComposerSession(
            directory: FileManager.default.temporaryDirectory.path, resumeSessionID: nil,
            launchHostID: "deadbeef", existingHostID: "deadbeef")
        defer { session.stop() }
        let input = session.btwInput
        #expect(input.sendMode == .steering && input.sendModes == SendMode.sideModes)
        input.targetEffort = "high"
        #expect(input.sendMode == .queue && input.sendModes == [.queue])
        input.sendMode = .steering
        #expect(input.sendMode == .queue)
        #expect(input.sendMode.placeholder(offering: input.sendModes) == "Queue for after this reply…")
        input.targetEffort = nil
        #expect(input.sendMode == .steering)
    }

    @Test func aSideAnswerShowsWhatWaitsForIt() throws {
        let state = try #require(AsideState(json: [
            "id": "a", "question": "Why?", "steers": ["only tests"], "queued": ["then docs"],
        ]))
        #expect(state.pendingPrompts.map(\.text) == ["only tests", "then docs"])
        #expect(state.pendingPrompts.map(\.mode) == [.steering, .queued])
    }

    @Test func aPickLastsForOneSendAndTheDefaultNeedsNone() {
        let session = ComposerSession(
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
