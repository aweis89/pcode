import AppKit
import Foundation
import Testing
@testable import Pcode

/// Collapsed tool rows: left-hugging headers, one left edge with prose, capped group
/// summaries, and the hover peek.
extension TranscriptTests {
    private static func entry(_ id: Int, _ name: String, failed: Bool = false, elapsed: Double = 0.5) -> ToolGroupEntry {
        ToolGroupEntry(
            id: "call-\(id)",
            content: .tool(PeekToolCall(
                id: id, name: name, detail: "\(name) \(id)", failed: failed, elapsedSeconds: elapsed,
                command: name == "shell" ? "echo \(id)" : "")),
            depth: 0)
    }

    @Test @MainActor func compactDelegatePreservesRoleAndOutcome() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        for (summary, title, status) in [
            ("worker · Audit A → B → Completed", "Audit A → B", RowDisclosureGlyph.Status.succeeded),
            ("reviewer · Check tests → Timed out", "reviewer · Check tests → Timed out", .failed),
            ("worker · Check tests → Cancelled", "Check tests → Cancelled", .stopped),
            ("worker · Check tests → Did not complete", "Check tests → Did not complete", .stopped),
        ] {
            let call = PeekToolCall(
                id: 1, name: "delegate_task", detail: summary, failed: status != .succeeded,
                elapsedSeconds: 1, command: "")
            let text = ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
            let outcome = ToolCardView.statusLabel(for: call)
            #expect(text.string == title.prefix(1).uppercased() + title.dropFirst() + "  " + outcome)
            #expect(ToolCardView.glyphStatus(for: call) == status)
        }
    }

    @Test @MainActor func delegateTickerDoesNotMoveClockOrChangeRowHeight() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let card = ToolCardView()
        func render(_ ticker: String) -> CGFloat {
            let call = PeekToolCall(
                id: 1, name: "delegate_task", detail: "worker · Audit", failed: false,
                elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -3),
                nestedSummary: .init(totalCount: 1, failedCount: 0, runningCount: 1, activeTicker: ticker))
            let text = ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
            #expect(text.string == "Audit")
            return card.configure(call: call, isExpanded: false, attributedText: text, width: 340,
                                  theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        }
        let height = render("Reading a")
        let edge = card.elapsedLabel.frame.maxX
        #expect(!card.elapsedLabel.isHidden)
        #expect(edge > 290)
        let nextHeight = render(String(repeating: "Reading long.swift ", count: 12) + "\nline two")
        #expect(nextHeight == height)
        #expect(card.elapsedLabel.frame.maxX == edge)
        card.setHovered(true)
        #expect(card.elapsedLabel.frame.maxX == edge)
        #expect(card.inspectButton.frame.minX > edge)
    }

    @Test func groupSummaryPutsEditsFirstNamesThreeKindsAndFoldsTheRest() {
        var entries: [ToolGroupEntry] = []
        var n = 0
        for (name, count) in [("shell", 5), ("edit_file", 3), ("read_file", 2), ("write_file", 1), ("search_files", 1)] {
            for _ in 0..<count {
                n += 1
                entries.append(Self.entry(n, name))
            }
        }
        let payload = ToolGroupPayload(entries: entries, isExpanded: false)
        func shortRun(seconds: Double) -> ToolGroupPayload {
            ToolGroupPayload(
                entries: [Self.entry(301, "shell", elapsed: seconds), Self.entry(302, "shell", elapsed: seconds)],
                isExpanded: false)
        }
        // What changed files leads, on every row, so stacked summaries compare at a glance.
        #expect(payload.plainSummaryText == "12 tools · 3 edits · 1 write · 5 shells · +2 more")
        // The whole breakdown stays reachable (accessibility, the hover peek).
        #expect(payload.fullSummaryText == "12 tools · 3 edits · 1 write · 5 shells · 2 reads · 1 search")

        // Exactly two kinds: nothing to fold.
        let two = ToolGroupPayload(entries: Array(entries.prefix(8)), isExpanded: false)
        #expect(two.plainSummaryText == "8 tools · 3 edits · 5 shells")
        #expect(two.plainSummaryText == two.fullSummaryText)

        // One kind past the limit is named: `+1 more` is no shorter than the kind it hides.
        let four = ToolGroupPayload(entries: Array(entries.prefix(11)), isExpanded: false)
        #expect(four.plainSummaryText == "11 tools · 3 edits · 1 write · 5 shells · 2 reads")

        // Plan and worker bookkeeping read as what they are for, not as raw tool names.
        let bookkeeping = ToolGroupPayload(
            entries: [
                Self.entry(201, "update_task_statuses"), Self.entry(202, "write_plan"),
                Self.entry(203, "review_worker"), Self.entry(204, "shell"),
            ],
            isExpanded: false)
        #expect(bookkeeping.plainSummaryText == "4 tools · 2 plan updates · 1 worker step · 1 shell")
        // Other agents' plan tools read the same way: never "1 update steps" or a bare "update steps".
        let foreignPlan = ToolGroupPayload(
            entries: [Self.entry(205, "shell"), Self.entry(206, "update_steps")],
            isExpanded: false)
        #expect(foreignPlan.plainSummaryText == "2 tools · 1 shell · 1 plan update")
        for name in ["update_steps", "update_plan", "TodoWrite", "update_task_status", "add_task"] {
            #expect(PeekToolCall.friendlyToolName(for: name) == "plan")
        }

        // A group's summed tool time only shows once it is long enough to mean something.
        #expect(shortRun(seconds: 0.4).rowElapsedText == nil)
        #expect(shortRun(seconds: 0.4).formattedTotalElapsed == "0.8s")
        #expect(shortRun(seconds: 40).rowElapsedText == "1m20s")
        #expect(PeekToolCall.formatDuration(303) == "5m03s")

        // One kind stays just the count.
        let shells = ToolGroupPayload(entries: (1...10).map { Self.entry($0, "shell") }, isExpanded: false)
        #expect(shells.plainSummaryText == "10 shells")

        // Failures still show after the fold.
        let withFailure = ToolGroupPayload(entries: entries + [Self.entry(99, "shell", failed: true)], isExpanded: false)
        #expect(withFailure.plainSummaryText == "13 tools · 3 edits · 1 write · 6 shells · +2 more · 1 failed")

        // The drawn text matches the capped summary exactly (Find and copy read the row).
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let drawn = ToolGroupCardView.attributedText(for: payload, typography: Typography.shared.snapshot, theme: theme)
        #expect(drawn.string == payload.plainSummaryText)
    }

    @Test @MainActor func collapsibleRowsPutTheirChevronOnTheProseEdge() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let doc = TranscriptDocumentView(typography: Typography.shared.snapshot, theme: theme)
        let call = PeekToolCall(id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.2, command: "ls")
        let prose = TranscriptItem(
            id: "p", payload: .prose(markdown: "Hello", referenceDefinitions: "", copyMarkdown: "Hello"), spacingAfter: 8)
        let tool = TranscriptItem(id: "call-1", payload: .tool(call, isExpanded: false), spacingAfter: 4)
        let nested = TranscriptItem(id: "call-2", payload: .tool(call, isExpanded: false), spacingAfter: 4, depth: 1)
        let group = TranscriptItem(
            id: "g", payload: .toolGroup(ToolGroupPayload(entries: [Self.entry(1, "shell")], isExpanded: false)),
            spacingAfter: 4)

        // Wide and narrowest panes alike: there is always room for the highlight's hang.
        for available: CGFloat in [1000, 320, 120] {
            let column = doc.columnMetrics(forAvailableWidth: available)
            let proseSpan = doc.rowHorizontalSpan(for: prose, column: column, availableWidth: available)
            let toolSpan = doc.rowHorizontalSpan(for: tool, column: column, availableWidth: available)
            let groupSpan = doc.rowHorizontalSpan(for: group, column: column, availableWidth: available)
            let nestedSpan = doc.rowHorizontalSpan(for: nested, column: column, availableWidth: available)
            let proseTextX = proseSpan.x + ProseRowView.textInsetX
            #expect(toolSpan.x + ToolRowHeader.glyphX == proseTextX)
            #expect(groupSpan.x + ToolRowHeader.glyphX == proseTextX)
            #expect(toolSpan.x >= 0)
            #expect(toolSpan.x + toolSpan.width == proseSpan.x + proseSpan.width)
            // Nested rows keep their relative indent.
            #expect(nestedSpan.x - toolSpan.x == 16)
        }
    }

    @Test @MainActor func expandedDiffInsideAGroupIsNoWiderThanItsShellSiblings() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let doc = TranscriptDocumentView(typography: Typography.shared.snapshot, theme: theme)
        let patch = "@@ -1 +1 @@\n-old\n+" + String(repeating: "wide_identifier ", count: 30) + "\n"
        func diff(depth: Int) -> TranscriptItem {
            TranscriptItem(
                id: "edit-\(depth)",
                payload: .diff(DiffPayload(
                    callID: "e\(depth)", path: "a.swift", operation: "edit", patch: patch, added: 1, removed: 1,
                    isPreview: false, truncated: false, depth: depth, toolName: "edit_file"), isExpanded: true),
                spacingAfter: 4, depth: depth)
        }
        let call = PeekToolCall(id: 2, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.2, command: "ls")
        let shell = TranscriptItem(id: "call-2", payload: .tool(call, isExpanded: true), spacingAfter: 4, depth: 1)
        let available: CGFloat = 1600
        let column = doc.columnMetrics(forAvailableWidth: available)
        let nestedDiff = doc.rowHorizontalSpan(for: diff(depth: 1), column: column, availableWidth: available)
        let shellSpan = doc.rowHorizontalSpan(for: shell, column: column, availableWidth: available)
        // A group's diff row ends where its shell rows (and the group header) end; it scrolls instead.
        #expect(nestedDiff.x == shellSpan.x)
        #expect(nestedDiff.width == shellSpan.width)
        // A top-level diff stays aligned to the prose column at rest, and widens centered when expanded inline.
        let topItem = diff(depth: 0)
        doc.setItems([topItem], pinToBottom: false)
        let restingTopDiff = doc.rowHorizontalSpan(for: topItem, column: column, availableWidth: available)
        #expect(restingTopDiff.width == column.proseWidth + ToolRowHeader.hang)
        if column.wideWidth > column.proseWidth + TranscriptDocumentView.minWidthExpandGain {
            #expect(doc.canExpandRowWidth(for: topItem, column: column))
            doc.toggleRowWidth(for: topItem.id)
            let expandedTopDiff = doc.rowHorizontalSpan(for: topItem, column: column, availableWidth: available)
            #expect(expandedTopDiff.width > restingTopDiff.width)
            doc.toggleRowWidth(for: topItem.id)
            #expect(doc.rowHorizontalSpan(for: topItem, column: column, availableWidth: available).width == restingTopDiff.width)
        }
    }

    @Test @MainActor func expandedDiffAtItsNaturalWidthDoesNotScrollSideways() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let patch = "@@ -1 +1 @@\n-old\n+" + String(repeating: "wide_identifier ", count: 8) + "\n"
        let payload = DiffPayload(
            callID: "e", path: "a.swift", operation: "edit", patch: patch, added: 1, removed: 1,
            isPreview: false, truncated: false, depth: 0, toolName: "edit_file")
        let attributed = DiffCardView.attributedPatch(for: payload, typography: snap, theme: theme)
        let natural = DiffCardView.naturalWidth(patch: attributed.string, typography: snap)
        let card = DiffCardView()
        _ = card.configure(
            payload: payload, isExpanded: true, attributedPatch: attributed,
            width: natural + ToolRowHeader.hang, naturalWidth: natural, typography: snap, theme: theme,
            documentView: nil, selectedRange: nil, onToggle: {})
        #expect(card.textView.frame.width <= card.scrollView.frame.width)
        #expect(card.textView.frame.width >= CodeBlockView.widestLineWidth(
            in: attributed.string, font: snap.codeNSFont(scale: snap.codeBlockScale)))
    }

    @Test @MainActor func collapsedNotePutsItsChevronBesideItsFirstLine() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let long = String(repeating: "A note that runs on for quite a while before it ends. ", count: 8)
        let payload = NarrationPayload(
            messageID: "m1", markdown: long, excerpt: long, referenceDefinitions: "", hasMore: false, isExpanded: false)
        let row = NarrationRowView()
        _ = row.configure(
            payload: payload,
            attributedText: NarrationRowView.attributedText(for: payload, typography: snap, theme: theme),
            width: 500,
            typography: snap,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(row.isExpandable)
        #expect(row.textView.frame.minX == ToolRowHeader.textX)
        #expect(row.glyphView.frame.minX == ToolRowHeader.glyphX)
        #expect(row.glyphView.frame.maxX <= row.textView.frame.minX)
        #expect(row.glyphView.showsChevron)
        // The click target hugs the note, chevron through text; notes open on click rather than peeking.
        #expect(row.tapButton.frame == row.hugRect)
        #expect(row.hugRect.minX < row.glyphView.frame.minX)
        #expect(row.peekAnchorRect == nil)
    }

    @Test @MainActor func peekSchedulerWaitsOutTheDwellAndClosesAfterAGraceOnLeave() {
        let scheduler = RowPeekScheduler()
        var shown: [String] = []
        var hides = 0
        var activity: [Bool] = []
        scheduler.onShow = { shown.append($0) }
        scheduler.onHide = { hides += 1 }
        scheduler.onActiveChange = { activity.append($0) }

        // Hovering only starts the dwell; nothing shows yet.
        scheduler.hoverChanged(to: "a")
        #expect(scheduler.pendingItemID == "a")
        #expect(shown.isEmpty)
        #expect(activity == [true])
        // Leaving before the dwell ends cancels it.
        scheduler.hoverChanged(to: nil)
        #expect(scheduler.pendingItemID == nil)
        #expect(activity == [true, false])
        scheduler.fireOpen()
        #expect(shown.isEmpty)

        // Dwell finishes: the peek shows. Hovering the same row again is a no-op.
        scheduler.hoverChanged(to: "a")
        scheduler.fireOpen()
        #expect(shown == ["a"])
        scheduler.hoverChanged(to: "a")
        #expect(scheduler.shownItemID == "a")

        // Leaving closes after a short grace, not at once (crossing between rows doesn't flicker)...
        scheduler.hoverChanged(to: nil)
        #expect(scheduler.shownItemID == "a")
        #expect(hides == 0)
        // ...and coming back within the grace keeps it.
        scheduler.hoverChanged(to: "a")
        scheduler.fireClose()
        #expect(scheduler.shownItemID == "a")
        scheduler.hoverChanged(to: nil)
        scheduler.fireClose()
        #expect(scheduler.shownItemID == nil)
        #expect(hides == 1)
        #expect(activity.last == false)

        // Moving onto a different peekable row closes the old peek after the grace and
        // starts that row's own dwell.
        scheduler.hoverChanged(to: "a")
        scheduler.fireOpen()
        scheduler.hoverChanged(to: "b")
        #expect(scheduler.shownItemID == "a")
        #expect(scheduler.pendingItemID == "b")
        scheduler.fireClose()
        #expect(scheduler.shownItemID == nil)
        scheduler.fireOpen()
        #expect(shown == ["a", "a", "b"])
        // Even if the dwell wins the race, the old peek closes first.
        scheduler.hoverChanged(to: "c")
        scheduler.fireOpen()
        #expect(scheduler.shownItemID == "c")
        #expect(hides == 3)
        // Overshooting onto another row and coming back to the shown peek drops that dwell.
        scheduler.hoverChanged(to: "d")
        scheduler.hoverChanged(to: "c")
        #expect(scheduler.pendingItemID == nil)
        scheduler.fireOpen()
        scheduler.fireClose()
        #expect(scheduler.shownItemID == "c")

        // A click, key press or scroll cancels at once.
        scheduler.cancel()
        #expect(scheduler.shownItemID == nil)
        #expect(scheduler.pendingItemID == nil)
        #expect(activity.last == false)
        #expect(RowPeekScheduler.dwellDelay == 0.55)
    }

    @Test func peekContentOnlyCoversCollapsedEditDiffs() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot

        // Collapsed edit diffs hover-peek (as a structured FileDiff, or raw patch when hunkless).
        let diffPayload = DiffPayload(
            callID: "e1", path: "Sources/A.swift", operation: "edit",
            patch: "@@ -1,1 +1,1 @@\n-old\n+new\n", added: 1, removed: 1,
            isPreview: false, truncated: false, depth: 0)
        let collapsedDiff = TranscriptItem(id: "d1", payload: .diff(diffPayload, isExpanded: false), spacingAfter: 4)
        #expect(RowPeekContent.fileDiff(for: collapsedDiff) != nil)
        #expect(RowPeekContent.attributedText(for: collapsedDiff, typography: snap, theme: theme) != nil)

        // Expanded and preview diffs don't peek.
        let expandedDiff = TranscriptItem(id: "d1", payload: .diff(diffPayload, isExpanded: true), spacingAfter: 4)
        #expect(RowPeekContent.fileDiff(for: expandedDiff) == nil)
        #expect(RowPeekContent.attributedText(for: expandedDiff, typography: snap, theme: theme) == nil)
        let previewDiff = TranscriptItem(
            id: "d2",
            payload: .diff(DiffPayload(
                callID: "e2", path: "Sources/A.swift", operation: "edit",
                patch: "@@ -1,1 +1,1 @@\n-a\n+b\n", added: 1, removed: 1,
                isPreview: true, truncated: false, depth: 0), isExpanded: false),
            spacingAfter: 4)
        #expect(RowPeekContent.fileDiff(for: previewDiff) == nil)
        #expect(RowPeekContent.attributedText(for: previewDiff, typography: snap, theme: theme) == nil)

        // Groups, shell commands, other tools, and collapsed notes open on click instead of peeking.
        let entries = [Self.entry(1, "shell", elapsed: 1.2), Self.entry(2, "read_file")]
        let group = TranscriptItem(
            id: "g", payload: .toolGroup(ToolGroupPayload(entries: entries, isExpanded: false)), spacingAfter: 4)
        #expect(RowPeekContent.attributedText(for: group, typography: snap, theme: theme) == nil)

        let call = PeekToolCall(
            id: 9, name: "shell", detail: "make test", failed: false, elapsedSeconds: 3.0,
            command: "make test", output: "line 1\nline 2")
        let tool = TranscriptItem(id: "call-9", payload: .tool(call, isExpanded: false), spacingAfter: 4)
        #expect(RowPeekContent.attributedText(for: tool, typography: snap, theme: theme) == nil)

        let load = PeekToolCall(
            id: 12, name: "load_capability", detail: "sea", failed: false, elapsedSeconds: 0.1,
            command: "", output: "Look up tides.\n\n**Tools (1)**\n\n- `tides`: Read the tide table.")
        let loadItem = TranscriptItem(id: "call-12", payload: .tool(load, isExpanded: false), spacingAfter: 4)
        #expect(RowPeekContent.attributedText(for: loadItem, typography: snap, theme: theme) == nil)
        let loadCard = ToolCardView.attributedText(for: load, isExpanded: true, typography: snap, theme: theme).string
        #expect(loadCard.contains("Tools (1)"))
        #expect(!loadCard.contains("**"))
        let oldLoad = PeekToolCall(
            id: 13, name: "load_capability", detail: "sea", failed: false, elapsedSeconds: 0.1,
            command: "", output: "{\n  \"message\": \"loaded\"\n}")
        #expect(!oldLoad.outputIsMarkdown)

        let note = TranscriptItem(
            id: "narration-m",
            payload: .narration(NarrationPayload(
                messageID: "m", markdown: String(repeating: "word ", count: 120), excerpt: "word word",
                referenceDefinitions: "", hasMore: true, isExpanded: false)),
            spacingAfter: 4)
        #expect(RowPeekContent.attributedText(for: note, typography: snap, theme: theme) == nil)
    }

    /// A windowed transcript: a peekable collapsed edit diff, plus non-peeking rows (settled
    /// group, running command, windowed group, collapsed note) and enough prose to scroll.
    @MainActor private func peekHarness() -> (NSWindow, TranscriptScrollView, TranscriptDocumentView) {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 420)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false
        let diff = DiffPayload(
            callID: "d", path: "Sources/A.swift", operation: "edit",
            patch: "@@ -1,1 +1,2 @@\n let a = 1\n+let b = 2\n", added: 1, removed: 0,
            isPreview: false, truncated: false, depth: 0)
        let group = ToolGroupPayload(entries: (1...4).map { Self.entry($0, "shell") }, isExpanded: false)
        let running = PeekToolCall(
            id: 50, name: "shell", detail: "make", failed: false, elapsedSeconds: nil, command: "make",
            output: "a\nb", isRunning: true, startedAt: Date())
        let windowed = ToolGroupPayload(
            entries: [Self.entry(60, "read_file")], isExpanded: false, windowRows: 1)
        let note = NarrationPayload(
            messageID: "n1", markdown: String(repeating: "word ", count: 120), excerpt: "word word",
            referenceDefinitions: "", hasMore: true, isExpanded: false)
        var items: [TranscriptItem] = [
            TranscriptItem(id: "d", payload: .diff(diff, isExpanded: false), spacingAfter: 8),
            TranscriptItem(id: "g", payload: .toolGroup(group), spacingAfter: 8),
            TranscriptItem(id: "call-50", payload: .tool(running, isExpanded: false), spacingAfter: 8),
            TranscriptItem(id: "w", payload: .toolGroup(windowed), spacingAfter: 8),
            TranscriptItem(id: "n", payload: .narration(note), spacingAfter: 8),
        ]
        for n in 0..<40 {
            items.append(TranscriptItem(
                id: "p\(n)", payload: .prose(markdown: "Paragraph \(n).", referenceDefinitions: "", copyMarkdown: ""),
                spacingAfter: 8))
        }
        doc.setItems(items, pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        return (window, scrollView, doc)
    }

    @MainActor private func showPeek(_ doc: TranscriptDocumentView, _ id: String = "d") {
        doc.rowPeek.hoverChanged(to: id)
        doc.rowPeek.fireOpen()
    }

    @Test @MainActor func peekIsAPassiveOverlayThatNeverReflowsOrTakesClicks() {
        let (window, scrollView, doc) = peekHarness()
        _ = window
        let before = doc.layoutEngine.entries.map { ($0.yOffset, $0.height) }
        showPeek(doc)
        guard let peek = doc.rowPeekView, peek.superview === scrollView else {
            Issue.record("Expected a peek on the scroll view")
            return
        }
        #expect(doc.rowPeek.shownItemID == "d")
        // Below its row, inside the unobscured transcript.
        if let row = doc.mountedRow(forItemID: "d"), let anchor = row.peekAnchorRect {
            let peekInDoc = doc.convert(peek.frame, from: scrollView)
            #expect(peekInDoc.minY >= row.convert(anchor, to: doc).maxY)
            #expect(scrollView.bounds.contains(peek.frame))
        }
        // It hit-tests as nothing: clicks, cursor and scrolling reach what is underneath.
        let center = NSPoint(x: peek.frame.midX, y: peek.frame.midY)
        #expect(peek.hitTest(peek.convert(center, from: scrollView)) == nil)
        let hit = scrollView.hitTest(scrollView.superview?.convert(center, from: scrollView) ?? center)
        #expect(hit !== peek)
        #expect(hit.map { !$0.isDescendant(of: peek) } ?? true)
        // Nothing moved.
        doc.layoutSubtreeIfNeeded()
        let after = doc.layoutEngine.entries.map { ($0.yOffset, $0.height) }
        #expect(before.map(\.0) == after.map(\.0))
        #expect(before.map(\.1) == after.map(\.1))
    }

    @Test @MainActor func linesPickedInAPeekKeepItOpenUntilTheyAreReferenced() throws {
        let (window, scrollView, doc) = peekHarness()
        var referenced: [LineReference] = []
        doc.onReferenceLines = { lines, _ in referenced.append(lines) }
        showPeek(doc)
        let peek = try #require(doc.rowPeekView)
        let before = peek.frame
        let document = try #require(peek.diffScrollView?.diffDocumentView)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let line = document.convert(CGPoint(x: 80, y: document.bounds.height - 4), to: nil)
        let hit = try #require(scrollView.hitTest(scrollView.superview?.convert(line, from: nil) ?? line))
        #expect(hit.isDescendant(of: peek))
        hit.mouseDown(with: try event(.leftMouseDown, line))
        #expect(peek.selection == DiffSelection(path: "Sources/A.swift", startLine: 2, endLine: 2))
        // It grows for the bar, and its lines stay where they are.
        #expect(peek.frame.origin == before.origin && peek.frame.width == before.width)
        #expect(peek.frame.height > before.height)
        #expect(scrollView.bounds.contains(peek.frame))

        doc.rowPeek.hoverChanged(to: nil)
        doc.rowPeek.hoverChanged(to: "other")
        doc.rowPeek.fireClose()
        #expect(doc.rowPeek.shownItemID == "d" && doc.rowPeek.pendingItemID == nil)
        // Output that arrives moves the rows under it; the card and the picked lines stay.
        let picked = peek.frame
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 40))
        doc.handleBoundsDidChange()
        doc.validateRowPeek()
        #expect(doc.rowPeek.shownItemID == "d" && peek.selection != nil && peek.frame == picked)
        // Letting go takes back exactly the room the bar had.
        peek.clearSelection()
        #expect(peek.frame.size == before.size)
        doc.contentMovedUnderRowPeek(byReader: false)
        #expect(doc.rowPeek.shownItemID == nil)
        scrollView.contentView.scroll(to: .zero)
        doc.handleBoundsDidChange()
        showPeek(doc)
        let again = document.convert(CGPoint(x: 80, y: document.bounds.height - 4), to: nil)
        scrollView.hitTest(scrollView.superview?.convert(again, from: nil) ?? again)?
            .mouseDown(with: try event(.leftMouseDown, again))

        NSApp.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "l", charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37)))
        #expect(referenced == [LineReference(path: "Sources/A.swift", lines: 2...2)])
        #expect(doc.rowPeek.shownItemID == nil && peek.selection == nil)
    }

    /// A peek holding `lines` added to a Swift file, laid out in the room given.
    @MainActor private func diffPeek(
        _ lines: [String], maxWidth: CGFloat = 1200, maxHeight: CGFloat = 900
    ) throws -> (RowPeekView, CGSize) {
        let patch = "@@ -10,0 +10,\(lines.count) @@\n" + lines.map { "+\($0)" }.joined(separator: "\n")
        let item = TranscriptItem(
            id: "call-1",
            payload: .diff(DiffPayload(
                callID: "1", path: "Sources/A.swift", operation: "edit", patch: patch, added: lines.count,
                removed: 0, isPreview: false, truncated: false, depth: 0), isExpanded: false),
            spacingAfter: 8)
        let peek = RowPeekView()
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 1200, height: 900))
        host.addSubview(peek)
        let size = peek.configure(
            diff: try #require(RowPeekContent.fileDiff(for: item)), maxWidth: maxWidth, maxHeight: maxHeight,
            typography: Typography.shared.snapshot, theme: .make(background: .black, foreground: .white))
        peek.frame = CGRect(origin: CGPoint(x: 10, y: 10), size: size)
        return (peek, size)
    }

    @Test @MainActor func anEditPeekGrowsToItsCodeAndWrapsOnlyPastItsLimit() throws {
        let (short, shortSize) = try diffPeek(["let a = 1", "let b = 2"])
        #expect(!short.isScrollable)
        let shortDoc = try #require(short.diffScrollView?.diffDocumentView)
        // Just the two lines: no file or hunk header repeating the row and the gutter.
        #expect(shortDoc.snapshot.rows.filter { $0.kind == .unifiedLine }.count == 2)
        #expect(!shortDoc.snapshot.rows.contains { $0.kind == .hunkHeader || $0.kind == .fileHeader })
        #expect(short.scrollView.isHidden)

        let (wide, wideSize) = try diffPeek([String(repeating: "x", count: 70)])
        #expect(wideSize.width > shortSize.width)
        #expect(wideSize.width < RowPeekView.maxDiffWidth)
        // The line fits, and nothing can scroll sideways, which would swallow a scroll down.
        let wideDoc = try #require(wide.diffScrollView?.diffDocumentView)
        #expect(wideDoc.snapshot.heights.max() == shortDoc.snapshot.heights.max())
        #expect(!wideDoc.canScrollHorizontally)

        // Sized by what is drawn: a rule of box characters is no wider than one of letters,
        // and a tabbed line still fits.
        let (_, ruleSize) = try diffPeek([String(repeating: "─", count: 70)])
        #expect(ruleSize.width < wideSize.width * 1.2)
        let (tabbed, _) = try diffPeek([String(repeating: "\t", count: 12) + String(repeating: "x", count: 30)])
        #expect(tabbed.diffScrollView?.diffDocumentView.snapshot.heights.max() == shortDoc.snapshot.heights.max())

        let (_, longSize) = try diffPeek([String(repeating: "word ", count: 80)])
        #expect(longSize.width == RowPeekView.maxDiffWidth)
        #expect(longSize.height > wideSize.height)

        let (_, narrow) = try diffPeek([String(repeating: "word ", count: 80)], maxWidth: 200)
        #expect(narrow.width == 200)
    }

    @Test @MainActor func aLongEditPeekScrollsWithoutTakingKeyFocus() throws {
        let (peek, size) = try diffPeek((1...200).map { "let v\($0) = \($0)" }, maxHeight: 480)
        // All it is allowed, but no more than its lines need.
        #expect(size.height <= 480 && size.height > 460)
        #expect(try diffPeek((1...10).map { "let v\($0) = \($0)" }).1.height < 300)
        #expect(peek.isScrollable)
        let diffView = try #require(peek.diffScrollView)
        #expect(diffView.contentView.bounds.minY == 0)
        // A click lands on the scroll view, not a diff row, which would take key focus.
        let hit = peek.hitTest(NSPoint(x: peek.frame.midX, y: peek.frame.midY))
        #expect(hit === diffView)
        #expect(!diffView.acceptsFirstResponder)

        // The same card then shows text, and nothing of the diff.
        _ = peek.configure(
            text: NSAttributedString(string: "hello"), maxWidth: 500,
            theme: .make(background: .black, foreground: .white))
        #expect(diffView.isHidden)
        #expect(!peek.scrollView.isHidden)
        #expect(!peek.isScrollable)
    }

    @Test @MainActor func aLongPeekScrollsFromItsTopAndTakesThePointer() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let peek = RowPeekView()
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        host.addSubview(peek)
        let long = NSAttributedString(
            string: (1...80).map { "line \($0)" }.joined(separator: "\n"),
            attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let size = peek.configure(text: long, maxWidth: 500, theme: theme)
        peek.frame = CGRect(origin: CGPoint(x: 10, y: 10), size: size)
        #expect(size.height <= RowPeekView.maxHeight + 0.5)
        #expect(peek.isScrollable)
        // The text starts at the top of the card (no blank band) and the rest scrolls.
        #expect(peek.scrollView.frame.minY == RowPeekView.padY)
        #expect(peek.scrollView.contentView.bounds.minY == 0)
        #expect(peek.textView.frame.minY == 0)
        #expect(peek.textView.frame.height > peek.scrollView.frame.height)
        #expect(peek.textView.layer?.mask == nil)
        #expect(peek.hitTest(NSPoint(x: peek.frame.midX, y: peek.frame.midY)) != nil)
        // Fading out, it lets clicks through; reconfiguring for a new peek restores it.
        peek.isDismissing = true
        #expect(peek.hitTest(NSPoint(x: peek.frame.midX, y: peek.frame.midY)) == nil)
        peek.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 60))
        _ = peek.configure(text: long, maxWidth: 500, theme: theme)
        #expect(!peek.isDismissing)
        #expect(peek.scrollView.contentView.bounds.minY == 0)

        // A short peek fits and stays click-through.
        let short = NSAttributedString(string: "one line", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let shortSize = peek.configure(text: short, maxWidth: 500, theme: theme)
        peek.frame = CGRect(origin: CGPoint(x: 10, y: 10), size: shortSize)
        #expect(!peek.isScrollable)
        #expect(peek.hitTest(NSPoint(x: peek.frame.midX, y: peek.frame.midY)) == nil)
    }

    @Test @MainActor func clickKeyScrollResizeAndKeyLossAllCloseThePeek() async throws {
        let (window, scrollView, doc) = peekHarness()

        // A window-scoped event monitor lives exactly while a peek is pending or shown.
        #expect(doc.rowPeekEventMonitor == nil)
        doc.rowPeek.hoverChanged(to: "d")
        #expect(doc.rowPeekEventMonitor != nil)
        doc.rowPeek.fireOpen()
        #expect(doc.rowPeekEventMonitor != nil)

        // A mouse-down through the document view closes it and the view leaves the scroll view.
        let point = doc.convert(NSPoint(x: 300, y: 200), to: nil)
        if let down = NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
            doc.mouseDown(with: down)
        }
        #expect(doc.rowPeek.shownItemID == nil)
        #expect(doc.rowPeekEventMonitor == nil)
        // The fade-out ends and the view is removed (await lets the main queue run).
        try await Task.sleep(for: .milliseconds(400))
        #expect(doc.rowPeekView?.superview == nil)

        // Scrolling closes it.
        showPeek(doc)
        #expect(doc.rowPeek.shownItemID == "d")
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.handleBoundsDidChange()
        #expect(doc.rowPeek.shownItemID == nil)
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.handleBoundsDidChange()
        doc.layoutSubtreeIfNeeded()

        // A width change closes it.
        showPeek(doc)
        #expect(doc.rowPeek.shownItemID == "d")
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 420)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.rowPeek.shownItemID == nil)

        // The window losing key closes it (no mouseExited arrives then).
        showPeek(doc)
        #expect(doc.rowPeek.shownItemID == "d")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(doc.rowPeek.shownItemID == nil)

        // Its row changing after it opened (new revision or frame) closes it.
        showPeek(doc)
        if let state = doc.rowPeekShownState {
            doc.rowPeekShownState = (state.id, state.revision &+ 1, state.frame)
        }
        doc.validateRowPeek()
        #expect(doc.rowPeek.shownItemID == nil)

        // Leaving the window tears the monitor down.
        doc.rowPeek.hoverChanged(to: "d")
        #expect(doc.rowPeekEventMonitor != nil)
        doc.viewWillMove(toWindow: nil)
        #expect(doc.rowPeekEventMonitor == nil)
    }

    @Test @MainActor func nonDiffRowsNeverHoverPeek() {
        let (window, _, doc) = peekHarness()
        _ = window
        #expect(doc.mountedRow(forItemID: "d")?.peekAnchorRect != nil)
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        for id in ["g", "call-50", "w", "n"] {
            #expect(doc.mountedRow(forItemID: id)?.peekAnchorRect == nil)
            guard let item = doc.item(withID: id) else {
                Issue.record("Missing \(id)")
                continue
            }
            #expect(RowPeekContent.attributedText(for: item, typography: Typography.shared.snapshot, theme: theme) == nil)
            showPeek(doc, id)
            #expect(doc.rowPeek.shownItemID == nil)
            #expect(doc.rowPeekView?.superview == nil)
        }
    }

    @Test @MainActor func commandCardShowsTailWindowStripsEnvelopeAndFollowsOpenBackgroundJob() async throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot

        // Shell command tokenization preserves the command text verbatim.
        let cmd = "APP_ENV=test python3 -q \"quoted \\\"arg\\\"\" | tee 'out.log' 2>&1"
        #expect(CommandCard.tokens(cmd).map(\.text).joined() == cmd)

        // Trailing job envelope and model guidance are stripped, and output is windowed to its last lines.
        let lines = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let call = PeekToolCall(
            id: 51, name: "shell", detail: "suite", failed: false, elapsedSeconds: 2.0,
            command: "pytest -q tests/test_all.py", output: "\(lines)\n[j2 · exit 0 · 2s]",
            purpose: "running the suite", jobID: "j2")
        #expect(CommandCard.hidesText(call))
        let windowed = CommandCard.attributedText(for: call, showsAll: false, typography: snap, theme: theme).string
        #expect(windowed.hasPrefix("$ running the suite\n$ pytest -q tests/test_all.py\n"))
        #expect(windowed.contains("16 earlier lines"))
        #expect(windowed.contains("line 30"))
        #expect(!windowed.contains("line 1\n"))
        #expect(!windowed.contains("[j2 · exit 0"))

        let full = CommandCard.attributedText(for: call, showsAll: true, typography: snap, theme: theme).string
        #expect(full.contains("line 1\n") && full.contains("line 30"))
        #expect(!full.contains("earlier lines"))

        // An open, mounted running background job polls `jobTail` and updates its row live.
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 420)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        _ = window
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false
        let bg = PeekToolCall(
            id: 52, name: "shell", detail: "build", failed: false, elapsedSeconds: nil,
            command: "docker build .",
            output: "[j3 · running · pid 10 · 1ms]\nIts exit status will reach you automatically.",
            isRunning: true, startedAt: Date(), isBackgroundJob: true, purpose: "building image", jobID: "j3")
        doc.setItems([TranscriptItem(id: "call-52", payload: .tool(bg, isExpanded: true), spacingAfter: 8)], pinToBottom: false)
        doc.layoutSubtreeIfNeeded()

        var asked = 0
        doc.jobTail = { id in
            #expect(id == "j3")
            asked += 1
            return HostControlRPC.JobTail(output: "step 1\nstep 2\nstep 3", isRunning: true)
        }
        doc.followOpenJobs()
        for _ in 0..<100 {
            if case .tool(let current, true) = doc.item(withID: "call-52")?.payload,
               current.output.contains("step 3") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(asked == 1)
        guard case .tool(let updated, true) = doc.item(withID: "call-52")?.payload else {
            Issue.record("Expected expanded background job")
            return
        }
        #expect(updated.output.contains("step 3"))
        #expect(updated.outputLineCount == 3)
        let cardText = ToolCardView.attributedText(for: updated, isExpanded: true, typography: snap, theme: theme).string
        #expect(cardText.contains("step 3"))
        #expect(!cardText.contains("Its exit status"))
    }

    @Test @MainActor func commandCardReviewEdgeCases() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot

        // Blank lines counted in `outputLineCount` don't fabricate earlier lines when not truncated.
        let trimmedCall = PeekToolCall(
            id: 60, name: "shell", detail: "check", failed: false, elapsedSeconds: 0.2,
            command: "check", output: "\nPASS\n\n", purpose: "checking", outputLineCount: 3)
        let trimmedWindow = CommandCard.window(
            CommandCard.output(of: trimmedCall), total: trimmedCall.outputLineCount, limit: CommandCard.windowLines)
        #expect(trimmedWindow.earlier == 0)
        #expect(!trimmedWindow.canRevealMore)
        #expect(!CommandCard.hidesText(trimmedCall))

        // `capTailLines` omitted count is preserved even when `total == nil`.
        let cappedOutput = "… (25 earlier lines omitted)\n" + (26...45).map { "line \($0)" }.joined(separator: "\n")
        let cappedWindow = CommandCard.window(cappedOutput, total: nil, limit: CommandCard.windowLines)
        #expect(cappedWindow.lines.count == CommandCard.windowLines)
        #expect(cappedWindow.earlier == 25 + (20 - CommandCard.windowLines))
        #expect(cappedWindow.canRevealMore)
        let cappedFull = CommandCard.window(cappedOutput, total: nil, limit: nil)
        #expect(cappedFull.earlier == 25)
        #expect(!cappedFull.canRevealMore)

        // CRLF resets program token detection in the highlighter.
        let crlfTokens = CommandCard.tokens("echo a\r\nls -la")
        #expect(crlfTokens.map(\.text).joined() == "echo a\r\nls -la")
        #expect(crlfTokens.contains { $0.text == "ls" && $0.kind == .program })

        // Multiline command indents all continuation paragraphs consistently after `$ `.
        let multiline = PeekToolCall(
            id: 61, name: "shell", detail: "script", failed: false, elapsedSeconds: 0.2,
            command: "echo one\necho two\necho three", output: "ok", purpose: "running script")
        let multiAttr = CommandCard.attributedText(for: multiline, typography: snap, theme: theme)
        let ns = multiAttr.string as NSString
        let p2 = ns.range(of: "echo two")
        let p3 = ns.range(of: "echo three")
        let s2 = multiAttr.attribute(.paragraphStyle, at: p2.location, effectiveRange: nil) as? NSParagraphStyle
        let s3 = multiAttr.attribute(.paragraphStyle, at: p3.location, effectiveRange: nil) as? NSParagraphStyle
        #expect(s2 != nil && s3 != nil && s2?.firstLineHeadIndent == s3?.firstLineHeadIndent)
        #expect((s2?.firstLineHeadIndent ?? 0) > CommandCard.textIndent)

        // Failed shell call with empty output preserves the error reason from detail.
        let failedEmpty = PeekToolCall(
            id: 62, name: "shell", detail: "permission denied", failed: true, elapsedSeconds: 0.1,
            command: "./deploy.sh", output: "", purpose: "deploying")
        let failedText = CommandCard.attributedText(for: failedEmpty, typography: snap, theme: theme).string
        #expect(failedText.contains("permission denied"))
        #expect(!failedText.contains("No output"))

        // Clock digit-width relayout on an expanded running command preserves `moreButton` and `showsAll`.
        let manyLines = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let liveLong = PeekToolCall(
            id: 63, name: "shell", detail: "suite", failed: false, elapsedSeconds: nil,
            command: "pytest -q tests/", output: manyLines, isRunning: true,
            startedAt: Date().addingTimeInterval(-9.5), purpose: "running suite")
        let card = ToolCardView()
        let attr = ToolCardView.attributedText(for: liveLong, isExpanded: true, showsAll: false, typography: snap, theme: theme)
        var showAllClicks = 0
        _ = card.configure(
            call: liveLong, isExpanded: true, attributedText: attr, width: 600, theme: theme,
            selectedRange: nil, typography: snap, onToggle: {}, showsAll: false,
            onShowAll: { showAllClicks += 1 })
        #expect(!card.moreButton.isHidden)
        // Cross 9.5s -> 10.5s to trigger `relayout`.
        card.updateLiveElapsed(now: Date().addingTimeInterval(2.0))
        #expect(!card.moreButton.isHidden)
        card.moreButton.performClick(nil)
        #expect(showAllClicks == 1)

        // `setItems` clears `fullCommandIDs` BEFORE mounting reused IDs, and accessibility exposes Show all/Show less.
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 420)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = false
        let settledLong = PeekToolCall(
            id: 64, name: "shell", detail: "suite", failed: false, elapsedSeconds: 1.5,
            command: "pytest -q tests/", output: "\(manyLines)\n[j5 · exit 0 · 1.5s]",
            purpose: "running suite", jobID: "j5")
        doc.setItems([TranscriptItem(id: "call-64", payload: .tool(settledLong, isExpanded: true), spacingAfter: 8)], pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        let initialActions = doc.rowAccessibilityActions(at: 0).map(\.name)
        #expect(initialActions.contains("Show all"))
        doc.toggleFullCommand(id: "call-64")
        #expect(doc.fullCommandIDs.contains("call-64"))
        #expect(doc.rowAccessibilityActions(at: 0).map(\.name).contains("Show less"))

        // Replacing items with the same ID must mount compactly ("Show all"), not stuck on "Show less".
        doc.setItems([TranscriptItem(id: "call-64", payload: .tool(settledLong, isExpanded: true), spacingAfter: 8)], pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        #expect(!doc.fullCommandIDs.contains("call-64"))
        let mounted = doc.mountedRow(forItemID: "call-64") as? ToolCardView
        #expect(mounted?.moreButton.attributedTitle.string == "Show all")
    }

    @Test @MainActor func hoverOnlyControlsAreAccessibilityActions() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let doc = TranscriptDocumentView(typography: Typography.shared.snapshot, theme: theme)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        var inspected: [String] = []
        doc.onInspectCommand = { id, _ in inspected.append("command:\(id)") }
        doc.onInspectDiff = { id, _ in inspected.append("diff:\(id)") }
        doc.onInspectFile = { path, _, _ in inspected.append("file:\(path)") }
        let call = PeekToolCall(
            id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.2, command: "ls", output: "a\nb")
        let diff = DiffPayload(
            callID: "e1", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-a\n+b\n", added: 1, removed: 1,
            isPreview: false, truncated: false, depth: 0, toolName: "edit_file")
        let group = ToolGroupPayload(entries: [Self.entry(7, "shell"), Self.entry(8, "shell")], isExpanded: false)
        doc.setItems([
            TranscriptItem(id: "call-1", payload: .tool(call, isExpanded: false), spacingAfter: 8),
            TranscriptItem(id: "call-e1", payload: .diff(diff, isExpanded: false), spacingAfter: 8),
            TranscriptItem(id: "g", payload: .toolGroup(group), spacingAfter: 8),
        ], pinToBottom: false)

        let elements = (doc.accessibilityChildren() ?? []).compactMap { $0 as? TranscriptAccessibilityRowElement }
        func names(_ id: String) -> [String] {
            elements.first { $0.itemID == id }?.accessibilityCustomActions()?.map(\.name) ?? []
        }
        #expect(names("call-1") == ["Open command in Inspector", "Copy"])
        #expect(names("call-e1") == ["Open diff in Inspector", "Open file in Inspector", "Copy patch"])
        #expect(names("g") == ["Show in Activity"])

        // Performing them runs the same actions the hover buttons do.
        for element in elements {
            for action in element.accessibilityCustomActions() ?? [] where action.name.hasPrefix("Open") || action.name.hasPrefix("Show") {
                _ = action.handler?()
            }
        }
        #expect(inspected == ["command:1", "diff:e1", "file:a.swift", "command:8"])
    }

    @Test @MainActor func diffRowAlignsDurationBeforeTrailingControls() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let diff = DiffPayload(
            callID: "e1", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n",
            added: 1, removed: 1, isPreview: false, truncated: false, depth: 0,
            toolName: "edit_file", elapsedSeconds: 0.05)
        #expect(DiffCardView.summaryLine(for: diff) == "edit a.swift +1 −1")
        let width: CGFloat = 520
        for isExpanded in [false, true] {
            let card = DiffCardView()
            _ = card.configure(
                payload: diff,
                isExpanded: isExpanded,
                attributedPatch: DiffCardView.attributedPatch(for: diff, typography: snap, theme: theme),
                width: width,
                naturalWidth: 0,
                typography: snap,
                theme: theme,
                documentView: nil,
                selectedRange: nil,
                onToggle: {},
                onInspect: {},
                onInspectFile: {})
            #expect(!card.elapsedLabel.isHidden)
            #expect(card.elapsedLabel.stringValue == "0.05s")
            #expect(card.elapsedLabel.alignment == .right)
            #expect(card.elapsedLabel.frame.maxX > width * 0.65)
            #expect(card.elapsedLabel.frame.minX >= card.headerText.frame.maxX)
            #expect(card.elapsedLabel.frame.maxY <= ToolRowHeader.height)
            #expect(abs(card.hugRect.maxX - (card.elapsedLabel.frame.maxX + ToolRowHeader.hugTrailingPad)) < 0.5)
            #expect(card.headerText.frame.minX == ToolRowHeader.textX)
        }
    }

    private static func workerIdentity(
        model: String,
        lead: String = "antigravity:gemini-4-neon",
        reason: String = "auto"
    ) -> WorkerIdentity {
        WorkerIdentity(model: model, lead: lead, reason: reason)
    }

    @Test @MainActor func delegateModelBadgeShowsCollapsedExpandedRetainedAfterCompletionAndTooltip() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let identity = Self.workerIdentity(model: "claude:claude-opus-4-6")
        let card = ToolCardView()

        // Running, collapsed, not yet expandable (headerTapButton hidden): badge still renders and hit-tests for tooltip.
        let running = PeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · Audit settings", failed: false,
            elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -4),
            workerIdentity: identity)
        let runningAttr = ToolCardView.attributedText(for: running, isExpanded: false, typography: snap, theme: theme)
        let runningH = card.configure(
            call: running, isExpanded: false, attributedText: runningAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(runningH == ToolRowHeader.height)
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.iconView.image != nil)
        #expect(card.modelBadgeView.iconView.contentTintColor != nil)
        #expect(card.modelBadgeView.labelView.stringValue == identity.displayName)
        #expect(card.modelBadgeView.toolTip == identity.help)
        #expect(card.modelBadgeView.frame.height == DelegateModelBadgeView.height)
        #expect(card.hugRect.contains(card.modelBadgeView.frame))
        // The task leads the line on the row's own left edge; the model trails it, in the
        // metadata slot ahead of the clock, as plain text with no pill.
        #expect(card.glyphView.frame.minX == ToolRowHeader.glyphX)
        #expect(card.textView.frame.minX == ToolRowHeader.textX)
        #expect((card.textView.lineFrames(limit: 1).frames.first?.minX ?? -1) == 0)
        // The task ends before the model; the line under it runs on to the row's edge.
        let taskStyle = card.textView.textContentStorage.attributedString?
            .attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        #expect(card.textView.frame.maxX + (taskStyle?.tailIndent ?? 0) <= card.modelBadgeView.frame.minX)
        #expect(card.modelBadgeView.frame.maxY <= ToolRowHeader.height)
        #expect(card.modelBadgeView.frame.maxX + ToolRowHeader.metaGap == card.elapsedLabel.frame.minX)
        #expect(card.modelBadgeView.layer?.backgroundColor == nil)
        #expect((card.modelBadgeView.layer?.borderWidth ?? 0) == 0)
        // The whole name shows: the slot covers the label's own insets, not just its text.
        card.modelBadgeView.layoutSubtreeIfNeeded()
        let nameLabel = card.modelBadgeView.labelView
        #expect(nameLabel.frame.width >= nameLabel.fittingSize.width)
        #expect(nameLabel.frame.maxX <= card.modelBadgeView.bounds.maxX)
        card.frame = CGRect(x: 0, y: 0, width: 480, height: runningH)
        let badgeCenter = CGPoint(x: card.modelBadgeView.frame.midX, y: card.modelBadgeView.frame.midY)
        #expect(card.hitTest(badgeCenter) === card.modelBadgeView)

        // Completed, collapsed: badge is retained with identical row height and tooltip.
        let settled = PeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · Audit settings → Completed", failed: false,
            elapsedSeconds: 4.2, command: "", output: "All clean.", isRunning: false,
            nestedSummary: .init(totalCount: 3, failedCount: 0, runningCount: 0, activeTicker: nil),
            workerIdentity: identity)
        let settledAttr = ToolCardView.attributedText(for: settled, isExpanded: false, typography: snap, theme: theme)
        let settledH = card.configure(
            call: settled, isExpanded: false, attributedText: settledAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(settledH == runningH)
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.labelView.stringValue == identity.displayName)
        #expect(card.modelBadgeView.toolTip == identity.help)
        #expect(card.hitTest(CGPoint(x: card.modelBadgeView.frame.midX, y: card.modelBadgeView.frame.midY)) === card.modelBadgeView)

        // Expanded, settled: badge stays on header line without adding height.
        let expandedAttr = ToolCardView.attributedText(for: settled, isExpanded: true, typography: snap, theme: theme)
        let expandedH = card.configure(
            call: settled, isExpanded: true, attributedText: expandedAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.frame.maxY <= ToolRowHeader.height)
        #expect(card.modelBadgeView.frame.maxX < card.elapsedLabel.frame.minX)
        // The badge follows the header text, so no line is indented to make room for it.
        let expandedLines = card.textView.lineFrames(limit: 2).frames
        #expect(expandedLines.count == 2)
        #expect(expandedLines[0].minX == 0)
        #expect(expandedLines[1].minX == 0)
        #expect(card.modelBadgeView.frame.minX >= card.textView.frame.minX + expandedLines[0].maxX)
        #expect(card.modelBadgeView.frame.width == DelegateModelBadgeView.intrinsicWidth(for: identity.displayName))
        #expect(card.hugRect.contains(card.modelBadgeView.frame))
        #expect(card.modelBadgeView.toolTip == identity.help)

        let plainSettled = PeekToolCall(
            id: 2, name: "delegate_task", detail: "worker · Audit settings → Completed", failed: false,
            elapsedSeconds: 4.2, command: "", output: "All clean.", isRunning: false,
            nestedSummary: .init(totalCount: 3, failedCount: 0, runningCount: 0, activeTicker: nil))
        let plainCard = ToolCardView()
        let plainExpandedAttr = ToolCardView.attributedText(for: plainSettled, isExpanded: true, typography: snap, theme: theme)
        let plainExpandedH = plainCard.configure(
            call: plainSettled, isExpanded: true, attributedText: plainExpandedAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(plainCard.modelBadgeView.isHidden)
        #expect(abs(expandedH - plainExpandedH) < 0.5)

        // Reuse clears the badge, and non-delegate tools never show one.
        card.resetForTranscriptReuse()
        #expect(card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.toolTip == nil)

        let shell = PeekToolCall(
            id: 3, name: "shell", detail: "echo hi", failed: false, elapsedSeconds: 0.2,
            command: "echo hi", workerIdentity: identity)
        let shellAttr = ToolCardView.attributedText(for: shell, isExpanded: false, typography: snap, theme: theme)
        _ = card.configure(
            call: shell, isExpanded: false, attributedText: shellAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(card.modelBadgeView.isHidden)
    }

    @Test @MainActor func delegateModelBadgeKeepsTickerClockAndHoverSteadyWithoutOverflow() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let identity = Self.workerIdentity(model: "antigravity:gemini-4-neon", lead: "claude:claude-opus-4-6")
        let card = ToolCardView()

        func render(_ ticker: String, width: CGFloat = 340) -> CGFloat {
            let call = PeekToolCall(
                id: 10, name: "delegate_task", detail: "worker · Audit", failed: false,
                elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -3),
                nestedSummary: .init(totalCount: 1, failedCount: 0, runningCount: 1, activeTicker: ticker),
                workerIdentity: identity)
            let text = ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
            return card.configure(
                call: call, isExpanded: false, attributedText: text, width: width,
                theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        }

        let height = render("Reading a")
        let badgeFrame = card.modelBadgeView.frame
        let clockEdge = card.elapsedLabel.frame.maxX
        #expect(height == ToolRowHeader.height)
        #expect(!card.modelBadgeView.isHidden)
        #expect(badgeFrame.maxX < card.elapsedLabel.frame.minX)

        let nextHeight = render(String(repeating: "Reading long_file_name.swift ", count: 10))
        #expect(nextHeight == height)
        #expect(card.modelBadgeView.frame == badgeFrame)
        #expect(card.elapsedLabel.frame.maxX == clockEdge)

        card.setHovered(true)
        #expect(card.modelBadgeView.frame == badgeFrame)
        #expect(card.elapsedLabel.frame.maxX == clockEdge)
        #expect(card.inspectButton.frame.minX > clockEdge)
        #expect(card.inspectButton.frame.maxX <= 340)

        // Narrow row clamps without overflowing or changing row height.
        let narrowHeight = render("Reading a", width: 210)
        #expect(narrowHeight == ToolRowHeader.height)
        #expect(card.elapsedLabel.frame.maxX <= 210)
        if !card.modelBadgeView.isHidden {
            #expect(card.modelBadgeView.frame.maxX < card.elapsedLabel.frame.minX)
        }
    }

    // MARK: - One look for every collapsed row

    private static func fonts(in text: NSAttributedString, of substring: String) -> Set<String> {
        let range = (text.string as NSString).range(of: substring)
        guard range.location != NSNotFound else { return [] }
        var names: Set<String> = []
        text.enumerateAttribute(.font, in: range) { value, _, _ in
            if let font = value as? NSFont { names.insert(font.fontName) }
        }
        return names
    }

    @Test @MainActor func rowsSetDescriptionsInTheProseFontAndQuotedTextInTheCodeFont() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let label = ToolRowHeader.labelFont(snap).fontName
        let literal = ToolRowHeader.literalFont(snap).fontName
        func text(_ call: PeekToolCall) -> NSAttributedString {
            ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
        }

        // A shell row that states its purpose shows words; the prompt stays a terminal mark.
        let described = text(PeekToolCall(
            id: 1, name: "shell", detail: "running the tests · make test", failed: false, elapsedSeconds: 1,
            command: "make test", purpose: "running the tests"))
        #expect(described.string == "$ running the tests")
        #expect(Self.fonts(in: described, of: "$") == [literal])
        #expect(Self.fonts(in: described, of: "running the tests") == [label])

        // With no purpose it quotes the command.
        let quoted = text(PeekToolCall(
            id: 2, name: "shell", detail: "git status", failed: false, elapsedSeconds: 1, command: "git status"))
        #expect(Self.fonts(in: quoted, of: "git status") == [literal])

        // Any other tool: its name is a word, what it acted on is quoted.
        let read = text(PeekToolCall(
            id: 3, name: "read_file", detail: "src/a.py", failed: false, elapsedSeconds: 1, command: ""))
        #expect(Self.fonts(in: read, of: "read") == [label])
        #expect(Self.fonts(in: read, of: "src/a.py") == [literal])

        // A sub-agent's task and ticker, and a group's counts, are words throughout.
        let worker = text(PeekToolCall(
            id: 4, name: "delegate_task", detail: "worker · Audit settings", failed: false, elapsedSeconds: nil,
            command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -2),
            nestedSummary: .init(totalCount: 1, failedCount: 0, runningCount: 1, activeTicker: "Reading a.py")))
        #expect(worker.string == "Audit settings")
        #expect(Self.fonts(in: worker, of: worker.string) == [label])
        let group = ToolGroupCardView.attributedText(
            for: ToolGroupPayload(entries: [Self.entry(1, "shell"), Self.entry(2, "read_file")], isExpanded: false),
            typography: snap, theme: theme)
        #expect(Self.fonts(in: group, of: group.string) == [label])

        // An edit row: the tool is a word, the path is quoted.
        let diff = DiffCardView.headerText(
            for: DiffPayload(
                callID: "d", path: "src/a.py", operation: "edit", patch: "@@", added: 1, removed: 0,
                isPreview: false, truncated: false, depth: 0, toolName: "edit_file"),
            typography: snap, theme: theme)
        #expect(Self.fonts(in: diff, of: "edit") == [label])
        #expect(Self.fonts(in: diff, of: "src/a.py") == [literal])
    }

    @Test @MainActor func everyCollapsedRowPutsItsGlyphAndTextOnTheSameLines() throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let header = ToolRowHeader.self
        // Rows whose header line uses only the code font, only the prose font, and both.
        let calls = [
            PeekToolCall(id: 1, name: "shell", detail: "git status", failed: false, elapsedSeconds: 1.2, command: "git status"),
            PeekToolCall(
                id: 2, name: "shell", detail: "running the tests · make test", failed: false, elapsedSeconds: 1.2,
                command: "make test", purpose: "running the tests"),
            PeekToolCall(id: 3, name: "read_file", detail: "src/a.py", failed: false, elapsedSeconds: 1.2, command: ""),
            PeekToolCall(id: 4, name: "delegate_task", detail: "worker · Audit", failed: false, elapsedSeconds: 1.2, command: ""),
        ]
        var baselines: Set<CGFloat> = []
        var glyphFrames: Set<CGFloat> = []
        var clockTops: Set<CGFloat> = []
        for call in calls {
            let card = ToolCardView()
            let height = card.configure(
                call: call, isExpanded: false,
                attributedText: ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme),
                width: 480, theme: theme, selectedRange: nil, typography: snap, onToggle: {})
            #expect(height == header.height)
            baselines.insert(try #require(header.firstBaseline(of: card.textView)))
            glyphFrames.insert(card.glyphView.frame.minY)
            clockTops.insert(card.elapsedLabel.frame.minY)
            #expect(card.textView.frame.minY >= 0)
            #expect(card.glyphView.frame.minX == header.glyphX)
        }
        let groupCard = ToolGroupCardView()
        let payload = ToolGroupPayload(entries: [Self.entry(1, "shell", elapsed: 6), Self.entry(2, "read_file", elapsed: 6)], isExpanded: false)
        _ = groupCard.configure(
            payload: payload,
            attributedText: ToolGroupCardView.attributedText(for: payload, typography: snap, theme: theme),
            width: 480, lineHeight: ToolGroupCardView.lineHeight(snap), theme: theme, selectedRange: nil,
            typography: snap, onToggle: {})
        baselines.insert(try #require(header.firstBaseline(of: groupCard.textView)))
        glyphFrames.insert(groupCard.glyphView.frame.minY)
        clockTops.insert(groupCard.elapsedLabel.frame.minY)

        // One baseline, one glyph line and one clock line, whichever fonts a row mixes.
        #expect(baselines.count == 1)
        #expect(glyphFrames.count == 1)
        #expect(clockTops.count == 1)
        // The glyph centres on the letters, which sit below the row's own centre.
        let glyphMidY = header.glyphFrame(headerHeight: header.height, typography: snap).midY
        let baseline = try #require(baselines.first)
        // That baseline is the one the glyph's placement assumes: a whole point, resting on
        // the deeper of the two header fonts' descents.
        let lineHeight = snap.lineHeight(scale: header.lineScale)
        #expect(baseline == baseline.rounded())
        #expect(baseline == header.textY(headerHeight: header.height, lineHeight: lineHeight)
            + (lineHeight - header.headerDescent(snap)).rounded(.down))
        #expect(glyphMidY < baseline)
        #expect(glyphMidY > baseline - header.labelFont(snap).capHeight)
        #expect(glyphMidY >= header.height * 0.5)
    }

    @Test @MainActor func aRunningRowSaysSoOnceAndItsClockStaysNeutral() {
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let snap = Typography.shared.snapshot
        let call = PeekToolCall(
            id: 1, name: "shell", detail: "installing · make app → j5", failed: false, elapsedSeconds: nil,
            command: "make app", isRunning: true, startedAt: Date(timeIntervalSinceNow: -5),
            isBackgroundJob: true, purpose: "installing", jobID: "j5")
        let card = ToolCardView()
        _ = card.configure(
            call: call, isExpanded: false,
            attributedText: ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme),
            width: 480, theme: theme, selectedRange: nil, onToggle: {})
        #expect(card.glyphView.status == .running)
        #expect(card.elapsedLabel.textColor == ToolRowHeader.runningDurationColor(theme))
        #expect(card.metaLabel.stringValue == "j5")
        #expect(card.metaLabel.textColor == ToolRowHeader.metaColor(theme))
        // Neither the clock nor a group's running count borrows the spinner's accent.
        func usesAccent(_ color: NSColor?) -> Bool {
            guard let color = color?.usingColorSpace(.sRGB), let accent = theme.accent.usingColorSpace(.sRGB) else { return false }
            return abs(color.redComponent - accent.redComponent) < 0.01
                && abs(color.greenComponent - accent.greenComponent) < 0.01
                && abs(color.blueComponent - accent.blueComponent) < 0.01
        }
        #expect(!usesAccent(card.elapsedLabel.textColor))
        let running = ToolGroupEntry(
            id: "call-9",
            content: .tool(PeekToolCall(
                id: 9, name: "shell", detail: "sleep 5", failed: false, elapsedSeconds: nil, command: "sleep 5",
                isRunning: true, startedAt: Date())),
            depth: 0)
        let group = ToolGroupCardView.attributedText(
            for: ToolGroupPayload(entries: [Self.entry(1, "shell"), running], isExpanded: false),
            typography: snap, theme: theme)
        group.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: group.length)) { value, _, _ in
            #expect(!usesAccent(value as? NSColor))
        }
    }

    @Test @MainActor func trailingMetadataGivesWayBeforeTheRowsText() {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let snap = Typography.shared.snapshot
        let call = PeekToolCall(
            id: 1, name: "shell", detail: "building · make → j12", failed: false, elapsedSeconds: 4.2,
            command: "make", output: (1...1200).map { "line \($0)" }.joined(separator: "\n"),
            isBackgroundJob: true, purpose: "building", jobID: "j12")
        let card = ToolCardView()
        func render(_ width: CGFloat) -> CGFloat {
            card.configure(
                call: call, isExpanded: false,
                attributedText: ToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme),
                width: width, theme: theme, selectedRange: nil, onToggle: {})
        }
        // Hovered, so the slot shows everything it keeps room for.
        card.setHovered(true)
        #expect(render(520) == ToolRowHeader.height)
        #expect(!card.metaLabel.isHidden)
        #expect(card.metaLabel.frame.width >= card.metaLabel.fittingSize.width)

        // Too narrow for both: the metadata goes, the text keeps its room and the clock its edge.
        #expect(render(190) == ToolRowHeader.height)
        #expect(card.metaLabel.isHidden)
        #expect(!card.elapsedLabel.isHidden)
        #expect(card.elapsedLabel.frame.maxX <= 190)
        #expect(card.textView.frame.width >= 48)
    }

    // MARK: - Nesting guides

    @Test func nestingGuidesDropOneSpinePerLevelAndHookTheLastChild() throws {
        func row(_ depth: Int, _ index: Int, card: Bool = false) -> NestingGuides.Row {
            NestingGuides.Row(
                id: "row-\(index)", depth: depth, minY: CGFloat(index) * 30, maxY: CGFloat(index) * 30 + 24, isCard: card)
        }
        func guides(_ rows: [NestingGuides.Row]) -> [NestingGuides.Guide] {
            NestingGuides.guides(rows: rows, glyphMidY: 13, cardInset: 3, spineX: spineX)
        }
        let spineX: (Int) -> CGFloat = { 97 + CGFloat($0 - 1) * 16 }
        // parent, two children, a nested expanded sub-agent with one child, a last child, then top level.
        let rows = [row(0, 0, card: true), row(1, 1), row(1, 2), row(1, 3, card: true), row(2, 4), row(1, 5), row(0, 6)]
        let drawn = guides(rows)
        #expect(drawn.count == 2)

        // Level 1: from under the parent to the last direct child, passing the nested rows.
        let outer = try #require(drawn.first { $0.x == 97 })
        #expect(outer.id == "1/row-0")
        #expect(outer.top == rows[0].maxY)
        #expect(outer.hookY == rows[5].minY + 13)
        #expect(outer.hookMaxX == 97 + NestingGuides.hookLength)

        // Level 2: from under the nested sub-agent to its only child.
        let inner = try #require(drawn.first { $0.x == 113 })
        #expect(inner.id == "2/row-3")
        #expect(inner.top == rows[3].maxY)
        #expect(inner.hookY == rows[4].minY + 13)

        // A last child that is an expanded card is met at its edge, not run into.
        let endingInCard = guides([row(0, 0), row(1, 1), row(1, 2, card: true)])
        #expect(endingInCard.count == 1)
        let cardEdge: CGFloat = 100
        #expect(endingInCard[0].x == 97)
        #expect(endingInCard[0].hookMaxX == cardEdge)

        // Nothing nested, nothing drawn; a run with no parent in the stretch starts at its top.
        #expect(guides([row(0, 0), row(0, 1)]).isEmpty)
        // Rows two levels under the row before them have no glyph above to hang a spine from.
        #expect(guides([row(0, 0), row(2, 1), row(2, 2)]).isEmpty)
        let orphan = guides([row(1, 0), row(1, 1)])
        #expect(orphan.count == 1)
        #expect(orphan[0].top == 0)

        // The path is one open stroke per guide: down the spine, round the corner, into the row.
        let box = NestingGuides.path(for: [outer]).boundingBoxOfPath
        #expect(abs(box.minX - 97.5) < 0.01)
        #expect(abs(box.maxX - (97 + NestingGuides.hookLength)) < 0.51)
        #expect(abs(box.minY - outer.top) < 0.01)
        #expect(abs(box.maxY - (outer.hookY + 0.5)) < 0.01)
    }

    @Test @MainActor func guidesMoveWithTheRowsTheyJoin() throws {
        let layer = NestingGuideLayer()
        func guide(_ id: String, top: CGFloat = 20, to hookY: CGFloat) -> NestingGuides.Guide {
            .init(id: id, x: 11, top: top, hookY: hookY, hookMaxX: 18)
        }
        func change(to guides: [NestingGuides.Guide], shift: CGFloat? = nil) {
            let start = layer.drawn
            layer.lines.values.forEach { $0.removeAllAnimations() }
            layer.show(guides, color: .black, scale: 2)
            layer.glide(from: start, shift: shift, limit: 400, .fold)
        }
        func movedFrom(_ id: String) -> CGRect? {
            let glide = layer.lines[id]?.animation(forKey: NestingGuideLayer.glideKey) as? CABasicAnimation
            return glide.map { ($0.fromValue as! CGPath).boundingBoxOfPath }
        }
        func fades(_ id: String) -> Bool { layer.lines[id]?.animation(forKey: "pcode.guide.fade") != nil }

        // A new line fades in; a longer one grows from where it ended.
        change(to: [guide("a", to: 32)])
        #expect(fades("a"))
        change(to: [guide("a", to: 56)])
        #expect(!fades("a"))
        #expect(movedFrom("a")?.maxY == 32.5)
        #expect(movedFrom("a")?.minY == 20)

        // Another line under it comes and goes without it jumping.
        change(to: [guide("a", to: 80), guide("b", top: 60, to: 70)])
        #expect(movedFrom("a")?.maxY == 56.5)
        #expect(fades("b"))
        change(to: [guide("a", to: 56)])
        #expect(movedFrom("a")?.maxY == 80.5)
        #expect(layer.lines["b"] == nil)

        // Rows that slide take the line along. Ones that stay put on screen while the document
        // shifts under them don't, and neither do ones that jump.
        change(to: [guide("a", top: 30, to: 66)], shift: 24)
        #expect(movedFrom("a")?.minY == 44)
        change(to: [guide("a", top: 330, to: 366)])
        #expect(movedFrom("a") == nil)
        change(to: [guide("a", top: 340, to: 376)], shift: 500)
        #expect(movedFrom("a") == nil)

        // The next change isn't hidden behind a glide still on its way.
        change(to: [guide("a", top: 340, to: 400)])
        #expect(movedFrom("a") != nil)
        layer.show([guide("a", top: 340, to: 430)], color: .black, scale: 2)
        #expect(movedFrom("a") == nil)
        change(to: [])
        #expect(layer.lines.isEmpty)
    }

    @Test @MainActor func documentDrawsAGuideBesideAnExpandedSubAgentsRowsOnly() throws {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        func items(expanded: Bool) -> [TranscriptItem] {
            let worker = PeekToolCall(
                id: 1, name: "delegate_task", detail: "worker · Audit", failed: false, elapsedSeconds: nil,
                command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -3))
            func child(_ id: Int) -> TranscriptItem {
                TranscriptItem(
                    id: "call-\(id)",
                    payload: .tool(PeekToolCall(
                        id: id, name: "read_file", detail: "a\(id).py", failed: false, elapsedSeconds: 0.1, command: ""),
                        isExpanded: false),
                    spacingAfter: 4, depth: 1)
            }
            return [
                TranscriptItem(id: "call-1", payload: .tool(worker, isExpanded: expanded), spacingAfter: 4),
                child(2), child(3),
                TranscriptItem(
                    id: "after", payload: .prose(markdown: "Done.", referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 8),
            ]
        }

        doc.setItems(items(expanded: true), pinToBottom: false)
        scrollView.layoutSubtreeIfNeeded()
        let guides = doc.shownNestingGuides
        #expect(guides.count == 1)
        let guide = try #require(guides.first)
        let parent = try #require(doc.mountedRow(forItemID: "call-1") as? ToolCardView)
        // However the nested calls are folded, the last row one level in is the last child.
        let lastChildIndex = try #require(doc.items.lastIndex { $0.depth == 1 })
        let lastChild = doc.layoutEngine.entries[lastChildIndex]
        let lastChildX = doc.rowHorizontalSpan(
            for: doc.items[lastChildIndex],
            column: doc.columnMetrics(forAvailableWidth: 720), availableWidth: 720).x
        let glyph = ToolRowHeader.glyphFrame(headerHeight: ToolRowHeader.height, typography: doc.typography)
        // Under the parent's chevron, from its bottom edge to the last child's glyph line.
        let chevron = parent.convert(parent.glyphView.chevronContainer.frame, from: parent.glyphView)
        #expect(guide.x == parent.frame.minX + chevron.midX)
        #expect(guide.top == parent.frame.maxY)
        #expect(guide.hookY == lastChild.yOffset + glyph.midY)
        // The hook stops short of the child's glyph, left of its text.
        #expect(guide.hookMaxX <= lastChildX + glyph.minX)
        #expect(guide.hookMaxX > guide.x)

        // Collapsed, the nested rows are gone and so is the guide.
        doc.setItems(items(expanded: false), pinToBottom: false)
        scrollView.layoutSubtreeIfNeeded()
        #expect(!doc.items.contains { $0.depth > 0 })
        #expect(doc.shownNestingGuides.isEmpty)

        // An expanded nested `.toolGroup` header is borderless (`isCard == false`), so its
        // parent's spine hooks to the full `hookLength` rather than stopping early at a card edge.
        let readEntry = ToolGroupEntry(
            id: "call-10",
            content: .tool(PeekToolCall(
                id: 10, name: "read_file", detail: "x.swift", failed: false, elapsedSeconds: 0.1, command: "")),
            depth: 0)
        let readEntry2 = ToolGroupEntry(
            id: "call-11",
            content: .tool(PeekToolCall(
                id: 11, name: "read_file", detail: "y.swift", failed: false, elapsedSeconds: 0.1, command: "")),
            depth: 0)
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.setItems([
            TranscriptItem(
                id: "work-group-1",
                payload: .toolGroup(ToolGroupPayload(entries: [readEntry, readEntry2], isExpanded: true, noteCount: 1)),
                spacingAfter: 4, depth: 0),
            TranscriptItem(
                id: "tool-group-1",
                payload: .toolGroup(ToolGroupPayload(entries: [readEntry, readEntry2], isExpanded: true)),
                spacingAfter: 4, depth: 1),
            TranscriptItem(id: "call-10", payload: .tool(PeekToolCall(id: 10, name: "read_file", detail: "x.swift", failed: false, elapsedSeconds: 0.1, command: ""), isExpanded: false), spacingAfter: 4, depth: 2),
        ], pinToBottom: false)
        scrollView.layoutSubtreeIfNeeded()
        let nestedGuides = doc.shownNestingGuides
        #expect(nestedGuides.count == 2)
        let outerGuide = try #require(nestedGuides.min(by: { $0.x < $1.x }))
        #expect(abs((outerGuide.hookMaxX - outerGuide.x) - NestingGuides.hookLength) < 0.01)
    }
}
