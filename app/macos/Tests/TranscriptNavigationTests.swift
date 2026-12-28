import AppKit
import Testing
@testable import Pcode

/// Finding your way round a long transcript: what Find looks through, and the scrollbar marks.
@MainActor struct TranscriptNavigationTests {
    private func window(_ items: [TranscriptItem], dark: Bool = true) -> (NSWindow, TranscriptScrollView) {
        let scroll = TranscriptScrollView(
            typography: .shared,
            theme: .make(background: dark ? .black : .white, foreground: dark ? .white : .black))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        scroll.transcriptDocumentView.setItems(items, pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()
        return (window, scroll)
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
}
