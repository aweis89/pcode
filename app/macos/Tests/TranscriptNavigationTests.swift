import AppKit
import Testing
@testable import Pcode

/// Finding your way round a long transcript: what Find looks through, and the scrollbar marks.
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
        marks.appear()
        #expect(marks.shown.count == 12)
        #expect(marks.shown.map(\.y) == marks.shown.map(\.y).sorted())
        let ninth = marks.shown[8]
        #expect(marks.tick(at: CGPoint(x: 5, y: ninth.y + 2)) == ninth)
        marks.point(at: CGPoint(x: 5, y: ninth.y))
        marks.onPick(ninth.mark)
        #expect(jumps == 1)
        let row = try #require(doc.indexOfItem(id: "p8"))
        #expect(scroll.contentView.bounds.intersects(CGRect(
            x: 0, y: doc.layoutEngine.entries[row].yOffset, width: 10, height: 10)))
        // One you can scroll through needs none.
        #expect(window(turns(1)).1.transcriptDocumentView.markTicks(height: 500).isEmpty)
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

    // MARK: Scrollbar Markers — Resting Visibility, Narrow Tooltip Clamping & Accessibility

    @Test func scrollbarMarkersHaveRestingVisibilityAndStayHiddenWhenTooFew() {
        let (_, longScroll) = window(turns(12))
        let marks = longScroll.marks
        // Visible at subtle resting opacity immediately after layout, without hovering.
        #expect(marks.shown.count == 12)
        #expect(abs(marks.alphaValue - TranscriptMarksView.restingAlpha) < 0.01)

        // Hover intensifies to full opacity.
        marks.appear()
        #expect(abs(marks.alphaValue - TranscriptMarksView.activeAlpha) < 0.01)

        // Too few marks / short transcript stays completely hidden.
        let (_, shortScroll) = window(turns(1))
        #expect(shortScroll.marks.shown.isEmpty)
        #expect(shortScroll.marks.alphaValue == 0)
    }

    @Test func scrollbarMarkTooltipClampsInsideLeftEdgeInNarrowSplit() throws {
        let longPrompt = String(repeating: "very-long-prompt-title-that-overflows-narrow-split ", count: 4)
        let items: [TranscriptItem] = (0..<12).flatMap { turn in
            [
                TranscriptItem(id: "p\(turn)", payload: .prompt(label: "", text: "\(turn): \(longPrompt)", isSide: false)),
                TranscriptItem(id: "m\(turn)", payload: .prose(
                    markdown: String(repeating: "Body line filler text. ", count: 35),
                    referenceDefinitions: "", copyMarkdown: nil)),
            ]
        }
        let (_, scroll) = window(items, width: 240, height: 600)
        let marks = scroll.marks
        #expect(marks.shown.count == 12)

        let first = marks.shown[0]
        marks.point(at: CGPoint(x: 5, y: first.y))
        let tip = try #require(marks.tooltipFrame)
        #expect(tip.minX >= scroll.bounds.minX + 8 - 0.5)
        #expect(tip.maxX <= scroll.bounds.maxX)
        #expect(tip.width < scroll.bounds.width)
    }

    @Test func scrollbarMarkersExposeAccessibilityChildrenAndKeyboardNavigation() throws {
        var items = turns(10)
        items.append(TranscriptItem(id: "err0", payload: .note(text: "Build failed with exit 1", tone: .error)))
        let (win, scroll) = window(items)
        let doc = scroll.transcriptDocumentView
        let marks = scroll.marks

        #expect(marks.isAccessibilityElement())
        #expect(marks.accessibilityRole() == .group)
        let children = try #require(marks.accessibilityChildren() as? [TranscriptMarkAccessibilityElement])
        #expect(children.count == marks.shown.count)
        #expect(children.first?.accessibilityLabel()?.hasPrefix("Prompt: ") == true)
        let failureChild = try #require(children.first { $0.tick.mark.kind == .failure })
        #expect(failureChild.accessibilityLabel() == "Failure: Build failed with exit 1")
        #expect(failureChild.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityPerformPress)))

        // Pressing an accessibility child jumps straight to that row.
        var picked: [TranscriptMark] = []
        let originalPick = marks.onPick
        marks.onPick = { mark in
            picked.append(mark)
            originalPick(mark)
        }
        #expect(failureChild.accessibilityPerformPress())
        #expect(picked.last == failureChild.tick.mark)
        let errIdx = try #require(doc.indexOfItem(id: "err0"))
        #expect(scroll.contentView.bounds.intersects(CGRect(
            x: 0, y: doc.layoutEngine.entries[errIdx].yOffset, width: 10, height: 10)))

        // Keyboard focus + Down/Up/Return steps and activates marks.
        #expect(marks.focusMark(at: 0))
        #expect(marks.focusedIndex == 0)
        #expect(marks.tooltipFrame != nil)
        marks.keyDown(with: try keyEvent("\u{F701}", code: 125, in: win))
        #expect(marks.focusedIndex == 1)
        marks.keyDown(with: try keyEvent("\r", code: 36, in: win))
        #expect(picked.last == marks.shown[1].mark)
    }
}
