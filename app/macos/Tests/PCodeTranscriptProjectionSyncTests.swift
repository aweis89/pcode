import AppKit
import Foundation
import Testing
@testable import Pcode

/// What applying a new projection does to the rows on screen: which revisions move, where a
/// scrolled-up reader lands when the rows they were on go, what survives of a selection, and
/// which motion runs.
extension PCodeTranscriptTests {
    @MainActor private struct SyncFixture {
        let window: NSWindow?
        let scrollView: PCodeTranscriptScrollView
        var doc: PCodeTranscriptDocumentView { scrollView.transcriptDocumentView }
        var originY: CGFloat { scrollView.contentView.bounds.origin.y }

        init(height: CGFloat = 400, inWindow: Bool = false) {
            let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
            scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
            scrollView.frame = CGRect(x: 0, y: 0, width: 680, height: height)
            if inWindow {
                let window = NSWindow(
                    contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = scrollView
                self.window = window
            } else {
                window = nil
            }
            scrollView.layoutSubtreeIfNeeded()
            doc.foldsFinishedWork = false
            doc.groupTools = true
            doc.demoteNotes = false
            doc.autoExpand = []
            doc.cardHolds.minimumLiveCardSeconds = 0
            doc.setShowThinking(true, animate: false)
        }

        func rowY(_ id: String) throws -> CGFloat {
            let index = try #require(doc.items.firstIndex { $0.id == id })
            return doc.layoutEngine.entries[index].yOffset
        }

        func scroll(toRow id: String, offset: CGFloat = 0) throws {
            doc.unpinFromBottom()
            // Twice: mounting the rows there measures them, which moves the row.
            for _ in 0..<2 {
                scrollView.contentView.scroll(to: CGPoint(x: 0, y: try rowY(id) + offset))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                doc.prepareContent(in: doc.visibleRect)
            }
        }

        /// The mounted view of row `id`, found by where the layout puts it.
        func rowView(_ id: String) throws -> NSView {
            let y = try rowY(id)
            return try #require(doc.subviews.first {
                $0 is any PCodeTranscriptRowHosting && !$0.isHidden && abs($0.frame.minY - y) < 0.5
            })
        }

        /// How far from its new place row `id` starts its slide, if it slides.
        func shift(ofRow id: String) throws -> CGFloat? {
            let animation = try rowView(id).layer?.animation(forKey: "pcode.row.shift") as? CABasicAnimation
            return (animation?.fromValue as? NSNumber).map { CGFloat($0.doubleValue) }
        }

        var foldGhosts: [CALayer] {
            (doc.layer?.sublayers ?? []).filter { $0.animation(forKey: "pcode.tool.fold.clipHeight") != nil }
        }
    }

    private static var motionAllowed: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private static func syncPrompt(_ id: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(id: id, payload: .prompt(label: "", text: "Question \(id)", isSide: false), turnID: id)
    }

    private static func syncProse(_ id: String, paragraphs: Int = 1) -> PCodeTranscriptItem {
        let text = Array(repeating: "Some text in \(id).", count: paragraphs).joined(separator: "\n\n")
        return PCodeTranscriptItem(
            id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10)
    }

    private static func syncThinking(_ id: String, paragraphs: Int = 1) -> PCodeTranscriptItem {
        let text = Array(repeating: "Thinking in \(id).", count: paragraphs).joined(separator: "\n\n")
        return PCodeTranscriptItem(id: id, payload: .thinking(PCodeThinkingPayload(text: text, elapsedSeconds: 1)))
    }

    private static func syncTool(_ id: String, running: Bool = false, revision: UInt64 = 0) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "read_file", detail: "\(id).swift", failed: false,
                elapsedSeconds: running ? nil : 0.2, command: "", isRunning: running,
                startedAt: running ? Date() : nil), isExpanded: false),
            spacingAfter: 5,
            revision: revision)
    }

    // MARK: Revisions

    /// A row the projection makes up has no revision of its own, so any change to it counts
    /// one up; rows backed by a message keep theirs, or they would never match again.
    @Test @MainActor func onlyProjectedRowsCountTheirRevisionUp() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncTool("a", revision: 7), Self.syncTool("b", revision: 9),
             Self.syncProse("answer")],
            pinToBottom: true)
        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup, .prose])
        let groupID = doc.items[1].id
        let collapsed = doc.items[1].revision

        // The row count changes: the group is replaced along with the rows it lists.
        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items.map(\.id) == ["p", groupID, "call-a", "call-b", "answer"])
        let expanded = doc.items[1].revision
        #expect(expanded == collapsed + 1)
        #expect(doc.items[2].revision == 7)
        #expect(doc.items[3].revision == 9)

        doc.toggleExpansionForAccessibility(id: groupID)
        #expect(doc.items[1].revision == expanded + 1)

        // The row count stays: one more call joins the collapsed group.
        doc.coalescingProjection { _ = doc.upsertItem(Self.syncTool("c"), insertAt: 3) }
        #expect(doc.items.map(\.id) == ["p", groupID, "answer"])
        #expect(doc.items[1].revision == expanded + 2)

        // Nothing changes: a repeated update leaves the row alone.
        doc.coalescingProjection { _ = doc.upsertItem(Self.syncTool("c")) }
        #expect(doc.items[1].revision == expanded + 2)
    }

    // MARK: Where a scrolled-up reader lands

    /// The top row on screen goes but a later one stays: that one keeps its place.
    @Test @MainActor func hidingTheTopRowStopsAtTheDocumentTop() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncThinking("t1", paragraphs: 30), Self.syncThinking("t2", paragraphs: 4),
             Self.syncProse("answer", paragraphs: 40)],
            pinToBottom: false)
        try fixture.scroll(toRow: "t2")
        let screenY = try fixture.rowY("answer") - fixture.originY
        #expect(screenY > 0 && screenY < 400)

        doc.showThinking = false
        #expect(doc.items.map(\.id) == ["p", "answer"])
        // Nothing is left above to scroll through, so the document's top is as far as it goes.
        let expected = min(screenY, try fixture.rowY("answer"))
        #expect(abs((try fixture.rowY("answer") - fixture.originY) - expected) < 1)
    }

    @Test @MainActor func hidingTheTopRowKeepsTheNextVisibleRowStill() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncProse("before", paragraphs: 40), Self.syncThinking("t", paragraphs: 4),
             Self.syncProse("answer", paragraphs: 40)],
            pinToBottom: false)
        try fixture.scroll(toRow: "t")
        let screenY = try fixture.rowY("answer") - fixture.originY
        #expect(screenY > 0 && screenY < 400)

        doc.showThinking = false
        #expect(abs((try fixture.rowY("answer") - fixture.originY) - screenY) < 1)
    }

    /// Everything on screen goes: the nearest row below takes the top of the view.
    @Test @MainActor func hidingEveryVisibleRowLandsOnTheNextRowBelow() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncProse("before", paragraphs: 40), Self.syncThinking("t", paragraphs: 80),
             Self.syncProse("after", paragraphs: 40)],
            pinToBottom: false)
        try fixture.scroll(toRow: "t", offset: 300)
        #expect(try fixture.rowY("after") > fixture.originY + 400)

        doc.showThinking = false
        #expect(abs(try fixture.rowY("after") - fixture.originY) < 1)
    }

    /// Nothing is left below either: the nearest row above does.
    @Test @MainActor func hidingEverythingFromHereDownLandsOnTheRowAbove() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncProse("before", paragraphs: 60), Self.syncThinking("t", paragraphs: 80)],
            pinToBottom: false)
        try fixture.scroll(toRow: "t", offset: 300)

        doc.showThinking = false
        #expect(doc.items.map(\.id) == ["p", "before"])
        #expect(abs(try fixture.rowY("before") - fixture.originY) < 1)
    }

    /// Rows folding into a group: the reader stays on the group that now holds them.
    @Test @MainActor func groupingTheTopRowKeepsTheReaderOnItsGroup() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.groupTools = false
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncProse("before", paragraphs: 40)]
                + (0..<40).map { Self.syncTool("r\($0)") } + [Self.syncProse("answer", paragraphs: 40)],
            pinToBottom: false)
        try fixture.scroll(toRow: "call-r10")

        doc.groupTools = true
        let group = try #require(doc.items.first { $0.kind == .toolGroup })
        #expect(abs(try fixture.rowY(group.id) - fixture.originY) < 1)
    }

    /// Hiding rows while following the bottom lands on the true end, with no blank space
    /// held open below the last row.
    @Test @MainActor func hidingRowsWhilePinnedLandsOnTheTrueBottom() {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncProse("before", paragraphs: 40), Self.syncThinking("t", paragraphs: 40),
             Self.syncProse("answer", paragraphs: 3)],
            pinToBottom: true)
        fixture.scrollView.layoutSubtreeIfNeeded()

        doc.showThinking = false
        #expect(doc.stickyBottom.shouldProgrammaticallyPin)
        #expect(doc.contentDistanceFromBottom(in: fixture.scrollView) <= 1)
        #expect(doc.frame.height - doc.layoutEngine.totalHeight <= 1)
    }

    // MARK: Selection

    @Test @MainActor func aSelectionFollowsItsRowsAndGoesWithThem() {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncThinking("t"), Self.syncProse("answer")], pinToBottom: false)
        func select(from anchor: Int, to focus: Int) {
            doc.textSelection.select(PCodeTranscriptSelection(
                anchor: .init(itemIndex: anchor, utf16Offset: 0), focus: .init(itemIndex: focus, utf16Offset: 4)))
        }

        select(from: 2, to: 2)
        doc.showThinking = false
        #expect(doc.textSelection.selection?.anchor.itemIndex == 1)
        #expect(doc.selectedPlainText() == "Some")
        doc.showThinking = true
        #expect(doc.textSelection.selection?.anchor.itemIndex == 2)
        #expect(doc.selectedPlainText() == "Some")

        select(from: 1, to: 2)
        doc.showThinking = false
        #expect(doc.textSelection.selection == nil)
    }

    // MARK: Reveal

    /// Only the row that is new sweeps in, never the ones the same projection moves around.
    @Test @MainActor func aProjectionRevealsOnlyTheNewRow() {
        let fixture = SyncFixture(inWindow: true)
        defer { fixture.window?.contentView = nil }
        let doc = fixture.doc
        doc.paceMode = .typed
        doc.setPaneActive(true)
        doc.setItems([Self.syncPrompt("p"), Self.syncTool("a", running: true)], pinToBottom: true)

        _ = doc.upsertItem(Self.syncTool("b", running: true), reveal: true)
        #expect(doc.revealProgressForTesting(itemID: "call-b") != nil)
        #expect(doc.revealProgressForTesting(itemID: "call-a") == nil)
    }

    @Test @MainActor func aNewProjectedRowMarksAScrolledUpReaderUnread() throws {
        let fixture = SyncFixture()
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncProse("before", paragraphs: 60), Self.syncTool("a", running: true)],
            pinToBottom: false)
        try fixture.scroll(toRow: "p")
        #expect(!doc.hasUnreadStreamingContent)
        let origin = fixture.originY

        _ = doc.upsertItem(Self.syncTool("b", running: true), reveal: true)
        #expect(doc.items.last?.id == "call-b")
        #expect(doc.hasUnreadStreamingContent)
        #expect(fixture.originY == origin)
    }

    // MARK: Motion

    @Test(.enabled(if: motionAllowed)) @MainActor func openingAGroupSlidesTheRowsBelowAndFadesItsOwnIn() throws {
        let fixture = SyncFixture(height: 700, inWindow: true)
        defer { fixture.window?.contentView = nil }
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p")] + (0..<4).map { Self.syncTool("r\($0)") } + [Self.syncProse("answer")],
            pinToBottom: false)
        fixture.scrollView.layoutSubtreeIfNeeded()
        let groupID = doc.items[1].id
        let before = try fixture.rowY("answer") - fixture.originY

        doc.toggleExpansionForAccessibility(id: groupID)
        let moved = before - (try fixture.rowY("answer") - fixture.originY)
        #expect(moved < -20)
        #expect(abs(try #require(try fixture.shift(ofRow: "answer")) - moved) < 1)
        #expect(try fixture.shift(ofRow: "p") == nil)
        #expect(try fixture.rowView("call-r0").layer?.animation(forKey: "pcode.group.childReveal") != nil)
        #expect(try fixture.rowView("call-r3").layer?.animation(forKey: "pcode.group.childReveal") != nil)
        #expect(try fixture.rowView("answer").layer?.animation(forKey: "pcode.group.childReveal") == nil)
        #expect(fixture.foldGhosts.isEmpty)
    }

    @Test(.enabled(if: motionAllowed)) @MainActor func closingAGroupTucksItsRowsAwayAndSlidesTheRestUp() throws {
        let fixture = SyncFixture(height: 700, inWindow: true)
        defer { fixture.window?.contentView = nil }
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p")] + (0..<4).map { Self.syncTool("r\($0)") } + [Self.syncProse("answer")],
            pinToBottom: false)
        let groupID = doc.items[1].id
        doc.toggleExpansionForAccessibility(id: groupID)
        fixture.scrollView.layoutSubtreeIfNeeded()
        // Let go of the opening slide, so the rows are drawn where they are.
        for view in doc.subviews { view.layer?.removeAllAnimations() }
        let before = try fixture.rowY("answer") - fixture.originY

        doc.toggleExpansionForAccessibility(id: groupID)
        let moved = before - (try fixture.rowY("answer") - fixture.originY)
        #expect(moved > 20)
        #expect(abs(try #require(try fixture.shift(ofRow: "answer")) - moved) < 1)
        #expect(fixture.foldGhosts.count == 1)
        let ghost = try #require(fixture.foldGhosts.first)
        let clip = try #require(ghost.animation(forKey: "pcode.tool.fold.clipHeight") as? CABasicAnimation)
        // The rows were as tall as the gap the answer closes, give or take the group's spacing.
        #expect(abs(((clip.fromValue as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0) - moved) < 12)
        let group = try fixture.rowView(groupID)
        #expect(abs(ghost.position.y - group.frame.maxY) < 0.5)
    }

    /// A projection nobody asked to animate moves its rows at once.
    @Test @MainActor func anUnanimatedProjectionStartsNoSlide() throws {
        let fixture = SyncFixture(height: 700, inWindow: true)
        defer { fixture.window?.contentView = nil }
        let doc = fixture.doc
        doc.setItems(
            [Self.syncPrompt("p"), Self.syncThinking("t", paragraphs: 3), Self.syncProse("answer")],
            pinToBottom: false)
        fixture.scrollView.layoutSubtreeIfNeeded()

        doc.setShowThinking(false, animate: false)
        #expect(doc.items.map(\.id) == ["p", "answer"])
        #expect(try fixture.shift(ofRow: "answer") == nil)
    }
}
