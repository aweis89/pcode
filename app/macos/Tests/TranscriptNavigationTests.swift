import AppKit
import Testing
@testable import Pcode

/// Finding your way round a long transcript: what Find looks through, and the pill of prompts beside it.
@MainActor struct TranscriptNavigationTests {
    private final class AlwaysKeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    private func window(
        _ items: [TranscriptItem], dark: Bool = true, width: CGFloat = 900, height: CGFloat = 600
    ) -> (NSWindow, TranscriptScrollView) {
        let scroll = TranscriptScrollView(
            typography: .shared,
            theme: .make(background: dark ? .black : .white, foreground: dark ? .white : .black))
        let window = AlwaysKeyWindow(
            contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        scroll.transcriptDocumentView.setItems(items, pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()
        return (window, scroll)
    }

    private func withRestoredFindPasteboard(_ body: () throws -> Void) rethrows {
        let pb = NSPasteboard(name: .find)
        let saved = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let saved { pb.setString(saved, forType: .string) }
        }
        try body()
    }

    private func keyEvent(
        _ chars: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: chars,
            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }

    private func turns(_ count: Int) -> [TranscriptItem] {
        (0..<count).flatMap { turn in
            [
                TranscriptItem(id: "p\(turn)", payload: .prompt(label: "", text: "Question \(turn) about needle", isSide: false)),
                TranscriptItem(id: "t\(turn)", payload: .tool(PeekToolCall(
                    id: turn, name: "shell", detail: "grep needle", failed: false, elapsedSeconds: 1, command: "grep needle"),
                    isExpanded: false)),
                TranscriptItem(id: "turn-\(turn)-md-0-0", payload: .prose(
                    markdown: String(repeating: "An answer with a needle in it. ", count: 40), referenceDefinitions: "",
                    copyMarkdown: nil)),
            ]
        }
    }

    @Test func findLooksThroughWhatWasSaidUnlessAskedForEverything() {
        let (_, scroll) = window(turns(2))
        let doc = scroll.transcriptDocumentView
        let wasSaved = FindScope.saved
        defer { FindScope.saved = wasSaved }
        doc.findScope = .conversation
        doc.isFinding = true
        doc.find.contentDidChange()
        let tool = doc.items.firstIndex { $0.kind == .tool || $0.kind == .toolGroup }
        let prompt = doc.items.firstIndex { $0.kind == .prompt }
        #expect(doc.currentSearchIndex().entries[tool ?? 0].utf16Length == 0)
        #expect(doc.currentSearchIndex().entries[prompt ?? 0].utf16Length > 0)
        doc.findScope = .everything
        let shown = doc.items.firstIndex { $0.kind == .tool || $0.kind == .toolGroup }
        #expect(doc.currentSearchIndex().entries[shown ?? 0].utf16Length > 0)
    }

    @Test func theFindBarOffersTheScope() throws {
        let (_, scroll) = window(turns(3))
        let wasSaved = FindScope.saved
        defer { FindScope.saved = wasSaved }
        scroll.textFinder.performAction(.showFindInterface)
        scroll.layoutSubtreeIfNeeded()
        let bar = try #require(scroll.findBarView)
        #expect(scroll.isFindBarVisible)
        #expect(bar.frame.maxX <= scroll.findScopeControl.frame.minX && bar.frame.height > 10)
        #expect(scroll.findScopeControl.superview === scroll)
        scroll.textFinder.performAction(.hideFindInterface)
        #expect(!scroll.isFindBarVisible)
        #expect(scroll.findScopeControl.superview == nil)
    }

    @Test func aMarkTakesTheReaderToItsRow() throws {
        let (_, scroll) = window(turns(12), dark: false)
        let doc = scroll.transcriptDocumentView
        var jumps = 0
        doc.onWillJump = { jumps += 1 }
        let marks = scroll.marks
        #expect(marks.shown.stops.count == 12)
        marks.onPick(marks.shown.marks[8])
        #expect(jumps == 1)
        let row = try #require(doc.indexOfItem(id: "p8"))
        #expect(scroll.contentView.bounds.intersects(CGRect(
            x: 0, y: doc.layoutEngine.entries[row].yOffset, width: 10, height: 10)))
        // The pill follows to it.
        #expect(marks.shown.current == 8)
    }

    // MARK: Quick Keys

    @Test func steppingGoesFromPromptToPromptAndThenToTheEnd() throws {
        let (_, scroll) = window(turns(6))
        let doc = scroll.transcriptDocumentView
        func atTop() -> String? {
            let y = TranscriptViewport(scroll).originY + scroll.contentInsets.top + 14
            return doc.layoutEngine.itemIndex(atY: y).map { doc.items[$0].id }
        }
        doc.scrollToBottomAndPin()
        #expect(!doc.stepPrompt(1))
        #expect(doc.stepPrompt(-1))
        let first = try #require(atTop())
        #expect(first.hasPrefix("p"))
        #expect(doc.stepPrompt(-1))
        #expect(atTop() != first && atTop()?.hasPrefix("p") == true)
        #expect(doc.stepPrompt(1))
        #expect(atTop() == first)
        for _ in 0..<10 { _ = doc.stepPrompt(-1) }
        #expect(!doc.stepPrompt(-1))
        var steps = 0
        while doc.stepPrompt(1), steps < 20 { steps += 1 }
        #expect(steps < 20)
        // The end is somewhere to follow from, not just to look at.
        #expect(doc.following.followsBottom)
        #expect(!doc.page(down: true) && doc.following.followsBottom)
        #expect(doc.page(down: false) && !doc.following.followsBottom)
        #expect(doc.page(down: true) && doc.following.followsBottom)
        let viewport = TranscriptViewport(scroll)
        #expect(abs(viewport.originY - viewport.bottomOriginY(documentHeight: doc.frame.height)) < 2)
    }

    @Test func whatAClickActsOnGetsALetter() throws {
        let link = "See [the docs](https://example.com/docs) for more."
        let (_, scroll) = window([
            TranscriptItem(id: "p", payload: .prompt(label: "", text: "Hello", isSide: false)),
            TranscriptItem(id: "t", payload: .diff(DiffPayload(
                callID: "c", path: "a.txt", operation: "edit", patch: "@@ -0,0 +1 @@\n+a", added: 1, removed: 0,
                isPreview: false, truncated: false, depth: 0),
                isExpanded: false)),
            TranscriptItem(id: "a", payload: .prose(markdown: link, referenceDefinitions: "", copyMarkdown: nil)),
        ])
        let doc = scroll.transcriptDocumentView
        let targets = doc.clickTargets()
        #expect(targets.contains { $0.title == "the docs" })
        #expect(!targets.contains { $0.key == "p" })
        let row = try #require(targets.first { $0.title.contains("a.txt") })
        let before = doc.layoutEngine.totalHeight
        row.open()
        #expect(doc.layoutEngine.totalHeight != before)
        // Moved, it is still the same thing to a letter already on it.
        #expect(doc.clickTargets().contains { $0.key == row.key })
    }

    // MARK: Find Scope Re-run, Hidden-Bar Navigation, Use Selection for Find & Seamless Backdrop

    @Test func switchingFindScopeRerunsActiveSearchImmediately() throws {
        try withRestoredFindPasteboard {
            let items = [
                TranscriptItem(id: "p0", payload: .prompt(label: "", text: "Prompt without match", isSide: false)),
                TranscriptItem(id: "t0", payload: .tool(PeekToolCall(
                    id: 1, name: "shell", detail: "onlytoolneedle", failed: false, elapsedSeconds: 1,
                    command: "echo onlytoolneedle"), isExpanded: false)),
                TranscriptItem(id: "m0", payload: .prose(
                    markdown: "Answer without match.", referenceDefinitions: "", copyMarkdown: nil)),
            ]
            let (_, scroll) = window(items)
            let doc = scroll.transcriptDocumentView
            let wasSaved = FindScope.saved
            defer { FindScope.saved = wasSaved }

            // Seed NSTextFinder's search string via Use Selection for Find on the tool row,
            // then switch to Conversation and open Find with no match selected.
            doc.findScope = .everything
            let toolIdx = try #require(doc.indexOfItem(id: "t0"))
            let toolText = doc.plainTextForCopy(at: toolIdx) as NSString
            let toolRange = toolText.range(of: "onlytoolneedle")
            #expect(toolRange.location != NSNotFound)
            doc.textSelection.select(TranscriptSelection(
                anchor: .init(itemIndex: toolIdx, utf16Offset: toolRange.location),
                focus: .init(itemIndex: toolIdx, utf16Offset: NSMaxRange(toolRange))))
            doc.selectionForFind(nil)
            doc.textSelection.select(nil)

            doc.findScope = .conversation
            scroll.find(nil)
            scroll.layoutSubtreeIfNeeded()
            #expect(scroll.isFindBarVisible)
            #expect(doc.selectedPlainText().isEmpty)

            // Switching scope to Everything immediately re-runs the active query and selects the match.
            doc.findScope = .everything
            #expect(doc.selectedPlainText().lowercased() == "onlytoolneedle")

            // Switching back to Conversation clears the out-of-scope match selection.
            doc.findScope = .conversation
            #expect(doc.selectedPlainText().isEmpty)
        }
    }

    @Test func findNextAndPreviousContinueWorkingAfterHidingFindBar() throws {
        try withRestoredFindPasteboard {
            let items = [
                TranscriptItem(id: "p0", payload: .prompt(label: "", text: "First beacon token", isSide: false)),
                TranscriptItem(id: "m0", payload: .prose(
                    markdown: "Second beacon token in answer.", referenceDefinitions: "", copyMarkdown: nil)),
                TranscriptItem(id: "p1", payload: .prompt(label: "", text: "Third beacon token", isSide: false)),
            ]
            let (win, scroll) = window(items)
            let doc = scroll.transcriptDocumentView
            win.makeFirstResponder(doc)
            let wasSaved = FindScope.saved
            defer { FindScope.saved = wasSaved }
            doc.findScope = .conversation

            // Seed Find via ⌘E (Use Selection for Find) on the first "beacon".
            let firstText = doc.plainTextForCopy(at: 0) as NSString
            let range = firstText.range(of: "beacon")
            #expect(range.location != NSNotFound)
            doc.textSelection.select(TranscriptSelection(
                anchor: .init(itemIndex: 0, utf16Offset: range.location),
                focus: .init(itemIndex: 0, utf16Offset: NSMaxRange(range))))
            #expect(scroll.performKeyEquivalent(with: try keyEvent("e", code: 14, modifiers: .command, in: win)))
            #expect(NSPasteboard(name: .find).string(forType: .string) == "beacon")

            // Open then close the Find bar; ⌘G and ⇧⌘G must still step across matches.
            scroll.find(nil)
            scroll.layoutSubtreeIfNeeded()
            #expect(scroll.isFindBarVisible)
            scroll.findHide(nil)
            #expect(!scroll.isFindBarVisible)

            #expect(scroll.performKeyEquivalent(with: try keyEvent("g", code: 5, modifiers: .command, in: win)))
            let afterNext = try #require(doc.textSelection.selection)
            #expect(afterNext.lower.itemIndex == 1)
            #expect(doc.selectedPlainText() == "beacon")

            #expect(scroll.performKeyEquivalent(with: try keyEvent("g", code: 5, modifiers: [.command, .shift], in: win)))
            let afterPrev = try #require(doc.textSelection.selection)
            #expect(afterPrev.lower.itemIndex == 0)
            #expect(doc.selectedPlainText() == "beacon")
        }
    }

    @Test func findScopeBackdropAlignsSeamlesslyWithFindBar() throws {
        let (_, scroll) = window(turns(3))
        let wasSaved = FindScope.saved
        defer { FindScope.saved = wasSaved }

        scroll.find(nil)
        scroll.layoutSubtreeIfNeeded()
        let bar = try #require(scroll.findBarView)
        let backdrop = scroll.findScopeBackdropView
        #expect(backdrop.superview === scroll)
        #expect(abs(backdrop.frame.minX - bar.frame.maxX) <= 0.5)
        #expect(abs(backdrop.frame.maxX - scroll.bounds.maxX) <= 0.5)
        #expect(abs(backdrop.frame.minY - bar.frame.minY) <= 0.5)
        #expect(abs(backdrop.frame.height - bar.frame.height) <= 0.5)

        scroll.findHide(nil)
        #expect(backdrop.superview == nil)
    }

    // MARK: The pill of prompts

    @Test func thePillIsSmallAndCenteredAndHiddenWhenThereIsLittleToFind() {
        let (_, scroll) = window(turns(12))
        let marks = scroll.marks
        #expect(!marks.isHidden && !marks.isOpen)
        #expect(marks.frame == marks.pillFrame)
        #expect(marks.frame.width < 24 && marks.frame.height < 80)
        #expect(abs(marks.frame.midY - scroll.contentView.frame.midY) < 40)
        #expect(marks.frame.maxX < scroll.bounds.maxX)
        // One you can scroll through needs none.
        #expect(window(turns(1)).1.marks.isHidden)
    }

    @Test func theBoldDashFollowsTheReader() {
        let (_, scroll) = window(turns(12))
        let doc = scroll.transcriptDocumentView
        doc.scrollToBottomAndPin()
        scroll.marks.refreshCurrent()
        #expect(scroll.marks.shown.current == 11)
        #expect(doc.stepPrompt(-1) && doc.stepPrompt(-1) && doc.stepPrompt(-1))
        scroll.marks.refreshCurrent()
        #expect((scroll.marks.shown.current ?? 11) < 11)
    }

    @Test func aLongConversationShowsTheDashesAroundTheReader() {
        let marks = (0..<40).map { TranscriptMark(kind: .prompt, rowID: "p\($0)", text: "\($0)") }
            + [TranscriptMark(kind: .picture, rowID: "x", text: "Picture")]
        var outline = TranscriptOutline(marks: marks)
        // Pictures are in the card, not the pill.
        #expect(outline.stops.count == 40)
        outline.current = 0
        #expect(outline.window(limit: 7) == 0..<7)
        outline.current = 20
        #expect(outline.window(limit: 7) == 17..<24)
        outline.current = 39
        #expect(outline.window(limit: 7) == 33..<40)
    }

    @Test func pointingAtThePillOpensTheListAndLeavingClosesIt() throws {
        let (win, scroll) = window(turns(12))
        let marks = scroll.marks
        let pill = marks.pillFrame
        marks.point(at: CGPoint(x: 5, y: 5))
        let card = try #require(marks.cardFrame)
        #expect(marks.pillFrame == pill)
        #expect(card.maxX < pill.minX && scroll.bounds.contains(card))
        // The gap between them belongs to neither's surroundings, so crossing it keeps the card.
        let gap = scroll.convert(CGPoint(x: (card.maxX + pill.minX) / 2, y: pill.midY), to: nil)
        #expect(marks.covers(gap))
        // A row under the pointer is what a click picks.
        marks.point(at: marks.convert(CGPoint(x: card.midX, y: card.minY + 6 + 45), from: scroll))
        let hovered = try #require(marks.hoveredIndex)
        var picked: [TranscriptMark] = []
        marks.onPick = { picked.append($0) }
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: scroll.convert(CGPoint(x: card.midX, y: card.minY + 6 + 45), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1))
        marks.mouseDown(with: click)
        #expect(picked == [marks.shown.marks[hovered]])
        marks.point(at: nil)
        #expect(!marks.isOpen && marks.frame == pill)
        #expect(!marks.covers(gap))
    }

    @Test func theOpenListKeepsItsPlaceAndFocusAsRowsArrive() throws {
        let (_, scroll) = window(turns(8))
        let marks = scroll.marks
        marks.point(at: CGPoint(x: 5, y: 5))
        let top = try #require(marks.cardFrame).minY
        #expect(marks.focusMark(at: 3))
        let focused = marks.shown.marks[3]
        let doc = scroll.transcriptDocumentView
        doc.setItems(turns(9), pinToBottom: false)
        marks.refresh()
        #expect(marks.shown.marks.count == 9)
        #expect(marks.cardFrame?.minY == top)
        // One before it goes: focus stays with the prompt, not the place in the list.
        doc.setItems(Array(turns(9).dropFirst(3)), pinToBottom: false)
        marks.refresh()
        #expect(marks.focusedIndex.map { marks.shown.marks[$0] } == focused)
    }

    @Test func aHiddenOrParkedTranscriptComesBackClosed() {
        let (win, scroll) = window(turns(8))
        let marks = scroll.marks
        marks.point(at: CGPoint(x: 5, y: 5))
        #expect(marks.isOpen)
        win.contentView = NSView()
        #expect(!marks.isOpen)
        win.contentView = scroll
        marks.point(at: CGPoint(x: 5, y: 5))
        scroll.isHidden = true
        scroll.isHidden = false
        marks.refresh()
        #expect(!marks.isOpen)
        // So does one whose rows went away under the pointer.
        marks.point(at: CGPoint(x: 5, y: 5))
        scroll.transcriptDocumentView.setItems(turns(1), pinToBottom: false)
        marks.refresh()
        scroll.transcriptDocumentView.setItems(turns(8), pinToBottom: false)
        marks.refresh()
        #expect(!marks.isHidden && !marks.isOpen)
    }

    @Test func theListFitsInANarrowSplit() throws {
        let longPrompt = String(repeating: "very-long-prompt-title-that-overflows-narrow-split ", count: 4)
        let items: [TranscriptItem] = (0..<12).flatMap { turn in
            [
                TranscriptItem(id: "p\(turn)", payload: .prompt(label: "", text: "\(turn): \(longPrompt)", isSide: false)),
                TranscriptItem(id: "m\(turn)", payload: .prose(
                    markdown: String(repeating: "Body line filler text. ", count: 35),
                    referenceDefinitions: "", copyMarkdown: nil)),
            ]
        }
        let (_, scroll) = window(items, width: 240, height: 400)
        scroll.marks.point(at: CGPoint(x: 5, y: 5))
        let card = try #require(scroll.marks.cardFrame)
        #expect(card.minX >= scroll.bounds.minX + 8 - 0.5)
        #expect(card.maxX < scroll.marks.pillFrame.minX)
        #expect(card.height < 400)
    }

    @Test func theListWorksFromTheKeyboardAndVoiceOver() throws {
        var items = turns(10)
        items.append(TranscriptItem(id: "err0", payload: .note(text: "Build failed with exit 1", tone: .error)))
        let (win, scroll) = window(items)
        let doc = scroll.transcriptDocumentView
        let marks = scroll.marks

        #expect(marks.isAccessibilityElement())
        #expect(marks.accessibilityRole() == .group)
        let children = try #require(marks.accessibilityChildren() as? [TranscriptMarkAccessibilityElement])
        #expect(children.count == marks.shown.marks.count)
        #expect(children.first?.accessibilityLabel()?.hasPrefix("Prompt: ") == true)
        let failureChild = try #require(children.first { $0.mark.kind == .failure })
        #expect(failureChild.accessibilityLabel() == "Failure: Build failed with exit 1")
        #expect(failureChild.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))

        var picked: [TranscriptMark] = []
        let originalPick = marks.onPick
        marks.onPick = { mark in
            picked.append(mark)
            originalPick(mark)
        }
        #expect(failureChild.accessibilityPerformPress())
        #expect(picked.last == failureChild.mark)
        let errIdx = try #require(doc.indexOfItem(id: "err0"))
        #expect(scroll.contentView.bounds.intersects(CGRect(
            x: 0, y: doc.layoutEngine.entries[errIdx].yOffset, width: 10, height: 10)))

        #expect(marks.focusMark(at: 0))
        #expect(marks.focusedIndex == 0 && marks.isOpen)
        marks.keyDown(with: try keyEvent("\u{F701}", code: 125, in: win))
        #expect(marks.focusedIndex == 1)
        marks.keyDown(with: try keyEvent("\r", code: 36, in: win))
        #expect(picked.last == marks.shown.marks[1])
        marks.keyDown(with: try keyEvent("\u{1b}", code: 53, in: win))
        #expect(marks.focusedIndex == nil && !marks.isOpen)
    }

    // MARK: Questions in the list

    private func ask(_ id: String, _ questions: String...) -> TranscriptItem {
        var call = PeekToolCall(id: 1, name: "ask_user", detail: "", failed: false, elapsedSeconds: 1, command: "")
        call.questions = questions.map { AskedQuestion($0) }
        return TranscriptItem(id: id, payload: .tool(call, isExpanded: false))
    }

    private func said(_ id: String, _ text: String, source: String = "") -> TranscriptItem {
        TranscriptItem(id: id, payload: .prompt(label: "", text: text, isSide: false), promptSource: source)
    }

    private func answered(_ id: String, _ questions: String..., source: String = "") -> TranscriptItem {
        said(id, AnsweredQuestion.format(questions.map { AnsweredQuestion(question: $0, picked: ["Yes"]) }), source: source)
    }

    private func states(_ items: [TranscriptItem]) -> [TranscriptMark.QuestionState] {
        TranscriptMark.marks(in: items).compactMap { if case .question(let state) = $0.kind { state } else { nil } }
    }

    @Test func aQuestionIsOpenUntilItIsAnsweredOrPassedOver() {
        let card = ask("q", "Save?", "Where?")
        #expect(states([card]) == [.open, .open])
        #expect(states([card, answered("a", "Where?")]) == [.open, .answered])
        #expect(states([card, answered("a", "Where?"), answered("b", "Save?")]) == [.answered, .answered])
        #expect(states([card, answered("a", "Save?", source: "phone")]) == [.answered, .open])
        // "Use your judgment" is an answer.
        let skip = AnsweredQuestion.format([AnsweredQuestion(question: "Save?", skipped: true)])
        #expect(states([card, said("s", skip)]) == [.answered, .open])
        // Writing something else takes the card down; a schedule doesn't.
        #expect(states([card, answered("a", "Save?"), said("p", "Never mind")]) == [.answered, .passed])
        #expect(states([card, said("p", "Check the build", source: "schedule")]) == [.open, .open])
        // A later card leaves an earlier one open until the reader writes.
        let next = ask("q2", "Ship?")
        #expect(states([card, next]) == [.open, .open, .open])
        #expect(states([card, next, answered("a", "Ship?")]) == [.passed, .passed, .answered])
        // An answer can be delivered after the next card.
        #expect(states([card, next, answered("a", "Save?", "Where?")]) == [.answered, .answered, .open])
        // A shell command reaches no one; another session's message takes the card down.
        #expect(states([card, said("c", "!git status"), answered("a", "Save?")]) == [.answered, .open])
        #expect(states([card, said("c", "Use the new API", source: "conductor:abc")]) == [.passed, .passed])
        let dismissed = TranscriptMark.marks(in: [card, next], dismissed: ["q"])
        #expect(dismissed.map(\.isOpenQuestion) == [false, false, true])
    }

    @Test func aReplyDoesNotRepeatTheQuestionsListedAboveIt() {
        let reply = answered("a", "Save?", "Where?")
        #expect(TranscriptMark.marks(in: [ask("q", "Save?", "Where?"), reply]).map(\.text) == ["Save?", "Where?", "Yes, Yes"])
        // Without the card, the reply is all there is to say what was asked.
        #expect(TranscriptMark.marks(in: [reply]).first?.text.contains("Save?") == true)
    }

    @Test func anOpenQuestionGetsADashWhereverTheReaderIs() {
        let prompts = (0..<20).map { said("p\($0)", "\($0)") }
        var outline = TranscriptOutline(marks: TranscriptMark.marks(in: prompts + [ask("q", "Save?", "Where?")]))
        // One for the card, though the list has both questions.
        #expect(outline.marks.count == 22 && outline.stops.count == 21)
        outline.current = 20
        let end = outline.window(limit: 7)
        #expect(end.filter { outline.flagsQuestion($0, in: end) } == [20])
        // Out of the pill's sight, the dash nearest to it says so.
        outline.current = 0
        let start = outline.window(limit: 7)
        #expect(start.filter { outline.flagsQuestion($0, in: start) } == [6])
        let done = TranscriptOutline(marks: TranscriptMark.marks(in: prompts + [ask("q", "Save?"), answered("a", "Save?")]))
        #expect(done.stops.count == 21 && !done.stops.contains { done.marks[$0].kind != .prompt })
    }

    @Test func pickingAQuestionGoesToItsCardAndAnsweringKeepsTheFocus() throws {
        let rows = turns(6) + [ask("q", "Save?", "Where?")] + turns(12).suffix(18)
        let (_, scroll) = window(rows)
        let marks = scroll.marks
        let index = try #require(marks.shown.marks.firstIndex { $0.text == "Where?" })
        marks.onPick(marks.shown.marks[index])
        let doc = scroll.transcriptDocumentView
        let y = try #require(doc.rowTop("q"))
        #expect(scroll.contentView.bounds.intersects(CGRect(x: 0, y: y, width: 10, height: 10)))

        let asked = turns(6) + [ask("q", "Save?", "Where?")]
        doc.setItems(asked, pinToBottom: false)
        marks.refresh()
        let open = try #require(marks.shown.marks.lastIndex { $0.isOpenQuestion })
        #expect(marks.focusMark(at: open))
        let child = try #require(marks.accessibilityFocusedUIElement as? TranscriptMarkAccessibilityElement)
        #expect(child.accessibilityLabel() == "Open question: Where?")
        doc.setItems(asked + [answered("a", "Save?", "Where?")], pinToBottom: false)
        marks.refresh()
        #expect(marks.focusedIndex == open)
        #expect(marks.shown.marks[open].accessibilityLabel == "Answered question: Where?")
    }
}
