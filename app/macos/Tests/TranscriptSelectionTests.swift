import AppKit
import Testing
@testable import Pcode

/// Selecting, copying and finding text in the transcript with the mouse, the keyboard and
/// the find bar's client calls, and what becomes of a selection as rows come and go.
struct TranscriptSelectionTests {
    /// A prompt and three answers in a window, with a count of returns to the composer.
    @MainActor private final class Fixture {
        let window: NSWindow
        let scrollView: TranscriptScrollView
        var doc: TranscriptDocumentView { scrollView.transcriptDocumentView }
        private(set) var focusReturns = 0

        init(grouped: Bool = true) {
            let theme = TranscriptTheme.make(background: .black, foreground: .white)
            scrollView = TranscriptScrollView(typography: .shared, theme: theme)
            scrollView.frame = CGRect(x: 0, y: 0, width: 680, height: 600)
            window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scrollView
            scrollView.layoutSubtreeIfNeeded()
            doc.foldsFinishedWork = false
            doc.demoteNotes = false
            doc.groupTools = grouped
            doc.onReturnFocusToComposer = { [unowned self] in focusReturns += 1 }
            doc.setItems(
                [TranscriptItem(
                    id: "p", payload: .prompt(label: "", text: "A question", isSide: false),
                    spacingAfter: 10, turnID: "p"),
                 TranscriptSelectionTests.prose("one"), TranscriptSelectionTests.prose("two"),
                 TranscriptSelectionTests.prose("three")],
                pinToBottom: false)
            scrollView.layoutSubtreeIfNeeded()
        }

        /// The middle of character `offset` in row `id`.
        func point(_ id: String, _ offset: Int) throws -> CGPoint {
            let index = try #require(doc.indexOfItem(id: id))
            let rect = try #require(
                doc.characterRects(forItemAt: index, localRange: NSRange(location: offset, length: 1)).first)
            return CGPoint(x: rect.minX + 1, y: rect.midY)
        }

        func send(
            _ type: NSEvent.EventType, _ point: CGPoint, clickCount: Int = 1,
            modifiers: NSEvent.ModifierFlags = []
        ) throws {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: doc.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount,
                pressure: 1))
            switch type {
            case .leftMouseDown: doc.mouseDown(with: event)
            case .leftMouseDragged: doc.mouseDragged(with: event)
            default: doc.mouseUp(with: event)
            }
        }

        func drag(from start: CGPoint, to end: CGPoint) throws {
            try send(.leftMouseDown, start)
            try send(.leftMouseDragged, end)
            try send(.leftMouseUp, end)
        }

        func click(_ point: CGPoint, clickCount: Int = 1) throws {
            try send(.leftMouseDown, point, clickCount: clickCount)
            try send(.leftMouseUp, point, clickCount: clickCount)
        }

        func press(_ characters: String, keyCode: UInt16) throws {
            doc.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
        }

        /// The part of row `id` drawn as selected.
        func highlight(_ id: String) -> NSRange? {
            doc.mountedRow(forItemID: id)?.primaryTextView?.selectedRange
        }

        /// Select `length` characters of row `id` from `offset`, the way the find bar does.
        func find(_ id: String, _ offset: Int, _ length: Int) throws {
            let index = try #require(doc.indexOfItem(id: id))
            let start = doc.currentSearchIndex().entries[index].utf16Location + offset
            doc.selectedRanges = [NSValue(range: NSRange(location: start, length: length))]
        }
    }

    private static func prose(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prose(markdown: "Row \(id) text", referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
    }

    // MARK: Mouse and keyboard

    @Test @MainActor func draggingAcrossRowsSelectsBetweenThePointersInEitherDirection() throws {
        let fixture = Fixture()
        let start = try fixture.point("one", 4)
        let end = try fixture.point("three", 3)
        for (from, to) in [(start, end), (end, start)] {
            try fixture.drag(from: from, to: to)
            #expect(fixture.doc.selectedPlainText() == "one text\n\nRow two text\n\nRow")
            #expect(fixture.highlight("p") == nil)
            #expect(fixture.highlight("one") == NSRange(location: 4, length: 8))
            #expect(fixture.highlight("two") == NSRange(location: 0, length: 12))
            #expect(fixture.highlight("three") == NSRange(location: 0, length: 3))
        }
        #expect(fixture.focusReturns == 0)

        // The button is up: moving on selects no more.
        try fixture.send(.leftMouseDragged, fixture.point("two", 0))
        #expect(fixture.doc.selectedPlainText() == "one text\n\nRow two text\n\nRow")
    }

    @Test @MainActor func aPlainClickClearsTheSelectionAndReturnsFocus() throws {
        let fixture = Fixture()
        try fixture.drag(from: fixture.point("one", 0), to: fixture.point("two", 3))
        #expect(fixture.doc.selectedPlainText() == "Row one text\n\nRow")

        let point = try fixture.point("two", 1)
        try fixture.send(.leftMouseDown, point)
        #expect(fixture.doc.selectedPlainText() == "")
        #expect(fixture.highlight("one") == nil)
        #expect(fixture.focusReturns == 0)
        try fixture.send(.leftMouseUp, point)
        #expect(fixture.focusReturns == 1)
        #expect(fixture.doc.firstSelectedRange == NSRange(location: 0, length: 0))
    }

    @Test @MainActor func aClickWithNoRowsReturnsFocusAfterAnEarlierDrag() throws {
        let fixture = Fixture()
        try fixture.drag(from: fixture.point("one", 0), to: fixture.point("two", 3))
        fixture.doc.setItems([], pinToBottom: false)
        try fixture.click(CGPoint(x: 40, y: 40))
        #expect(fixture.focusReturns == 1)
    }

    @Test(arguments: [(2, "one"), (3, "Row one text")]) @MainActor
    func repeatedClicksSelectAWordThenTheLine(clickCount: Int, selected: String) throws {
        let fixture = Fixture()
        try fixture.click(fixture.point("one", 5), clickCount: clickCount)
        #expect(fixture.doc.selectedPlainText() == selected)
        #expect(fixture.focusReturns == 0)
    }

    @Test @MainActor func aDoubleClickTakesTheWordUnderEitherHalfOfALetter() throws {
        let fixture = Fixture()
        let index = try #require(fixture.doc.indexOfItem(id: "one"))
        for offset in [4, 6] {
            let letter = try #require(fixture.doc.characterRects(
                forItemAt: index, localRange: NSRange(location: offset, length: 1)).first)
            for x in [letter.minX + 1, letter.maxX - 1] {
                try fixture.click(CGPoint(x: x, y: letter.midY), clickCount: 2)
                #expect(fixture.doc.selectedPlainText() == "one")
            }
        }
    }

    @Test @MainActor func aWordDragGoesOnByWordAfterARowArrivesAboveIt() throws {
        let fixture = Fixture()
        try fixture.send(.leftMouseDown, fixture.point("two", 5), clickCount: 2)
        fixture.doc.upsertItem(Self.prose("new"), insertAt: 1)
        fixture.scrollView.layoutSubtreeIfNeeded()
        let end = try fixture.point("two", 9)
        try fixture.send(.leftMouseDragged, end)
        try fixture.send(.leftMouseUp, end)
        #expect(fixture.doc.selectedPlainText() == "two text")
    }

    @Test @MainActor func draggingADoubleClickGrowsByWordInEitherDirection() throws {
        let fixture = Fixture()
        for (target, selected) in [(("two", 5), "one text\n\nRow two"), (("one", 1), "Row one")] {
            try fixture.send(.leftMouseDown, fixture.point("one", 5), clickCount: 2)
            let end = try fixture.point(target.0, target.1)
            try fixture.send(.leftMouseDragged, end)
            try fixture.send(.leftMouseUp, end)
            #expect(fixture.doc.selectedPlainText() == selected)
        }
    }

    @Test @MainActor func shiftClickMovesTheEndOfTheSelection() throws {
        let fixture = Fixture()
        try fixture.drag(from: fixture.point("one", 4), to: fixture.point("one", 7))
        let end = try fixture.point("two", 3)
        try fixture.send(.leftMouseDown, end, modifiers: .shift)
        try fixture.send(.leftMouseUp, end, modifiers: .shift)
        #expect(fixture.doc.selectedPlainText() == "one text\n\nRow")
        #expect(fixture.focusReturns == 0)
    }

    /// Copied text has the line breaks that were written, never those of the pane's width.
    @Test @MainActor func copyingWrappedTextAddsNoLineBreaks() throws {
        let fixture = Fixture()
        let words = Array(repeating: "wrapping", count: 80).joined(separator: " ")
        fixture.doc.setItems(
            [TranscriptItem(
                id: "p", payload: .prompt(label: "", text: words, isSide: false), spacingAfter: 10, turnID: "p"),
             TranscriptItem(
                id: "a", payload: .prose(
                    markdown: words.replacingOccurrences(of: "wrapping wrapping", with: "wrapping\nwrapping"),
                    referenceDefinitions: "", copyMarkdown: nil),
                spacingAfter: 10)],
            pinToBottom: false)
        fixture.scrollView.layoutSubtreeIfNeeded()
        let length = (words as NSString).length
        let answer = try #require(fixture.doc.indexOfItem(id: "a"))
        #expect(fixture.doc.characterRects(
            forItemAt: answer, localRange: NSRange(location: 0, length: length)).count > 1)
        fixture.doc.selectAll(nil)
        #expect(fixture.doc.selectedPlainText() == words + "\n\n" + words)
    }

    // MARK: Asking about the selection

    @Test @MainActor func aMouseSelectionOffersToAskAndHandsOverTheQuote() throws {
        let fixture = Fixture()
        var asked: [ComposerQuote] = []
        fixture.doc.onAskAbout = { asked.append($0) }
        try fixture.drag(from: fixture.point("one", 4), to: fixture.point("one", 7))
        let button = try #require(fixture.doc.askButton)
        #expect(button.superview === fixture.doc && !button.isHidden)
        // It stays while rows arrive, and is what a click on it reaches.
        fixture.doc.upsertItem(Self.prose("four"))
        fixture.scrollView.layoutSubtreeIfNeeded()
        #expect(button.superview === fixture.doc)
        #expect(fixture.doc.subviews.last === button)

        let middle = fixture.doc.convert(CGPoint(x: button.frame.midX, y: button.frame.midY), to: nil)
        #expect(fixture.doc.hitTest(CGPoint(x: button.frame.midX, y: button.frame.midY)) === button)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: middle, modifierFlags: [], timestamp: 0,
                windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
            if type == .leftMouseDown { button.mouseDown(with: event) } else { button.mouseUp(with: event) }
        }
        #expect(asked.map(\.text) == ["one"])
        #expect(asked.first?.origin == .reply)
        #expect(asked.first?.turnPrompt == "A question")
        #expect(fixture.doc.askButton == nil && button.superview == nil)
        #expect(fixture.doc.selectedPlainText() == "")
    }

    @Test @MainActor func theRightClickMenuAsksAboutASelection() throws {
        let fixture = Fixture()
        var asked: [ComposerQuote] = []
        fixture.doc.onAskAbout = { asked.append($0) }
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: fixture.doc.convert(fixture.point("one", 5), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: fixture.window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(fixture.doc.menu(for: event)?.item(withTitle: "Ask About This") == nil)
        try fixture.find("one", 4, 3)
        let item = try #require(fixture.doc.menu(for: event)?.item(withTitle: "Ask About This"))
        #expect(fixture.doc.menus.validateUserInterfaceItem(item))
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        #expect(asked.map(\.text) == ["one"])
    }

    @Test @MainActor func aSelectionOffersNothingWhereNoComposerTakesIt() throws {
        let fixture = Fixture()
        try fixture.drag(from: fixture.point("one", 4), to: fixture.point("one", 7))
        #expect(fixture.doc.askButton == nil)
    }

    @Test @MainActor func aQuoteSaysWhoseTextItIs() throws {
        let fixture = Fixture()
        try fixture.find("p", 2, 8)
        #expect(fixture.doc.selectedQuote()?.origin == .prompt)
        fixture.doc.selectAll(nil)
        #expect(fixture.doc.selectedQuote()?.origin == .mixed)
    }

    @Test @MainActor func escapeClearsTheSelectionAndReturnsFocus() throws {
        let fixture = Fixture()
        fixture.doc.selectAll(nil)
        #expect(fixture.highlight("two") == NSRange(location: 0, length: 12))
        try fixture.press("\u{1B}", keyCode: 53)
        #expect(fixture.doc.selectedPlainText() == "")
        #expect(fixture.highlight("two") == nil)
        #expect(fixture.focusReturns == 1)
    }

    @Test @MainActor func copyIsOfferedOnlyWithTextSelected() throws {
        let fixture = Fixture()
        let copy = NSMenuItem(title: "", action: #selector(TranscriptDocumentView.copy(_:)), keyEquivalent: "")
        #expect(!fixture.doc.validateUserInterfaceItem(copy))
        // Pressing the button alone selects nothing yet.
        try fixture.send(.leftMouseDown, fixture.point("one", 2))
        #expect(!fixture.doc.validateUserInterfaceItem(copy))
        try fixture.send(.leftMouseDragged, fixture.point("one", 6))
        #expect(fixture.doc.validateUserInterfaceItem(copy))
    }

    // MARK: Rows changing under a selection

    /// Without tool grouping rows are inserted and removed directly, not by projecting again.
    @Test(arguments: [true, false]) @MainActor
    func theSelectionStaysOnItsTextWhenRowsAboveComeAndGo(grouped: Bool) throws {
        let fixture = Fixture(grouped: grouped)
        try fixture.find("two", 4, 3)
        #expect(fixture.doc.selectedPlainText() == "two")

        fixture.doc.upsertItem(Self.prose("new"), insertAt: 1)
        #expect(fixture.doc.indexOfItem(id: "two") == 3)
        #expect(fixture.doc.selectedPlainText() == "two")
        #expect(fixture.highlight("two") == NSRange(location: 4, length: 3))
        #expect(fixture.highlight("one") == nil)

        fixture.doc.removeItem(id: "new")
        fixture.doc.removeItem(id: "one")
        #expect(fixture.doc.indexOfItem(id: "two") == 1)
        #expect(fixture.doc.selectedPlainText() == "two")
    }

    @Test @MainActor func theSelectionGoesWithARowAtEitherEnd() throws {
        for id in ["one", "three"] {
            let fixture = Fixture()
            try fixture.drag(from: fixture.point("one", 4), to: fixture.point("three", 3))
            fixture.doc.removeItem(id: id)
            #expect(fixture.doc.selectedPlainText() == "")
            #expect(fixture.highlight("two") == nil)
        }
    }

    /// Without grouping, moving a row takes it out and puts it back, as `/btw` does with its
    /// status row while an answer streams above it.
    @Test @MainActor func selectingEverythingOutlastsTheLastRowMoving() {
        let fixture = Fixture(grouped: false)
        let doc = fixture.doc
        doc.selectAll(nil)
        doc.removeItem(id: "three")
        doc.upsertItem(Self.prose("three"))
        #expect(doc.selectedPlainText().hasPrefix("A question\n\nRow one text\n\nRow two text"))
    }

    @Test(arguments: [true, false]) @MainActor
    func aPressStillDragsAfterARowArrivesAboveIt(grouped: Bool) throws {
        let fixture = Fixture(grouped: grouped)
        try fixture.send(.leftMouseDown, fixture.point("two", 4))
        fixture.doc.upsertItem(Self.prose("new"), insertAt: 1)
        fixture.scrollView.layoutSubtreeIfNeeded()
        let end = try fixture.point("three", 3)
        try fixture.send(.leftMouseDragged, end)
        try fixture.send(.leftMouseUp, end)
        #expect(fixture.doc.selectedPlainText() == "two text\n\nRow")
        #expect(fixture.focusReturns == 0)
    }

    @Test @MainActor func aSelectionShrinksWithItsRowsText() throws {
        let fixture = Fixture()
        try fixture.find("two", 4, 8)
        fixture.doc.upsertItem(TranscriptItem(
            id: "two", payload: .prose(markdown: "Row two", referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10, revision: 1))
        #expect(fixture.doc.selectedPlainText() == "two")
    }

    @Test @MainActor func replacingEveryRowDropsTheSelection() {
        let fixture = Fixture()
        fixture.doc.selectAll(nil)
        fixture.doc.setItems([Self.prose("one"), Self.prose("two")], pinToBottom: false)
        #expect(fixture.doc.selectedPlainText() == "")
        fixture.scrollView.layoutSubtreeIfNeeded()
        #expect(fixture.highlight("one") == nil)
    }

    // MARK: Find

    /// What the find bar reads: every row's text with a newline between rows.
    @MainActor private static func searchedText(of doc: TranscriptDocumentView) -> String {
        var text = ""
        var offset = 0
        while offset < doc.stringLength() {
            var range = NSRange(location: 0, length: 0)
            var boundary: ObjCBool = false
            let piece = doc.string(at: offset, effectiveRange: &range, endsWithSearchBoundary: &boundary)
            #expect(boundary.boolValue)
            #expect(range == NSRange(location: offset, length: (piece as NSString).length))
            guard range.length > 0 else { break }
            text += piece
            offset = NSMaxRange(range)
        }
        return text
    }

    @Test @MainActor func findSearchesTheRowsAsTheyAreNow() throws {
        let fixture = Fixture()
        let doc = fixture.doc
        #expect(Self.searchedText(of: doc) == "A question\nRow one text\nRow two text\nRow three text")

        doc.upsertItem(Self.prose("four"))
        #expect(Self.searchedText(of: doc).hasSuffix("Row three text\nRow four text"))
        doc.removeItem(id: "one")
        #expect(Self.searchedText(of: doc) == "A question\nRow two text\nRow three text\nRow four text")
        doc.setItems([Self.prose("last")], pinToBottom: false)
        #expect(Self.searchedText(of: doc) == "Row last text")
        doc.setItems([], pinToBottom: false)
        #expect(doc.stringLength() == 0)
        #expect(Self.searchedText(of: doc) == "")
    }

    @Test @MainActor func aFoundRangeAcrossRowsIsMarkedOnEachAndClearedByAnEmptyOne() throws {
        let fixture = Fixture()
        let doc = fixture.doc
        // "text\nRow" from row one into row two.
        try fixture.find("one", 8, 8)
        #expect(doc.selectedPlainText() == "text\n\nRow")
        let range = doc.firstSelectedRange
        #expect(range.length == 8)
        let rects = try #require(doc.rects(forCharacterRange: range))
        #expect(rects.count == 2)
        #expect(rects.map(\.rectValue.midY) == [try fixture.point("one", 8).y, try fixture.point("two", 0).y])

        doc.selectedRanges = [NSValue(range: NSRange(location: 3, length: 0))]
        #expect(doc.selectedPlainText() == "")
        #expect(fixture.highlight("one") == nil)
    }
}
