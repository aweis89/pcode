import AppKit
import Foundation
import Testing
@testable import Ghostty

/// Collapsed tool rows: left-hugging headers, one left edge with prose, capped group
/// summaries, and the hover peek.
extension PCodeTranscriptTests {
    private static func entry(_ id: Int, _ name: String, failed: Bool = false, elapsed: Double = 0.5) -> PCodeToolGroupEntry {
        PCodeToolGroupEntry(
            id: "call-\(id)",
            content: .tool(PCodePeekToolCall(
                id: id, name: name, detail: "\(name) \(id)", failed: failed, elapsedSeconds: elapsed,
                command: name == "shell" ? "echo \(id)" : "")),
            depth: 0)
    }

    @Test func groupSummaryNamesTheTopTwoKindsAndFoldsTheRest() {
        var entries: [PCodeToolGroupEntry] = []
        var n = 0
        for (name, count) in [("shell", 5), ("edit_file", 3), ("read_file", 2), ("write_file", 1), ("search_files", 1)] {
            for _ in 0..<count {
                n += 1
                entries.append(Self.entry(n, name))
            }
        }
        let payload = PCodeToolGroupPayload(entries: entries, isExpanded: false)
        #expect(payload.plainSummaryText == "12 tools · 5 shells · 3 edits · +3 more")
        // The whole breakdown stays reachable (accessibility, the hover peek).
        #expect(payload.fullSummaryText == "12 tools · 5 shells · 3 edits · 2 reads · 1 write · 1 search")

        // Exactly two kinds: nothing to fold.
        let two = PCodeToolGroupPayload(entries: Array(entries.prefix(8)), isExpanded: false)
        #expect(two.plainSummaryText == "8 tools · 5 shells · 3 edits")
        #expect(two.plainSummaryText == two.fullSummaryText)

        // One kind stays just the count.
        let shells = PCodeToolGroupPayload(entries: (1...10).map { Self.entry($0, "shell") }, isExpanded: false)
        #expect(shells.plainSummaryText == "10 shells")

        // Failures still show after the fold.
        let withFailure = PCodeToolGroupPayload(entries: entries + [Self.entry(99, "shell", failed: true)], isExpanded: false)
        #expect(withFailure.plainSummaryText == "13 tools · 6 shells · 3 edits · +3 more · 1 failed")

        // The drawn text matches the capped summary exactly (Find and copy read the row).
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let drawn = PCodeToolGroupCardView.attributedText(for: payload, typography: PCodeTypography.shared.snapshot, theme: theme)
        #expect(drawn.string == payload.plainSummaryText)
    }

    @Test @MainActor func collapsibleRowsHangIntoTheGutterSoTheirTextSharesTheProseEdge() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        let call = PCodePeekToolCall(id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.2, command: "ls")
        let prose = PCodeTranscriptItem(
            id: "p", payload: .prose(markdown: "Hello", referenceDefinitions: "", copyMarkdown: "Hello"), spacingAfter: 8)
        let tool = PCodeTranscriptItem(id: "call-1", payload: .tool(call, isExpanded: false), spacingAfter: 4)
        let nested = PCodeTranscriptItem(id: "call-2", payload: .tool(call, isExpanded: false), spacingAfter: 4, depth: 1)
        let group = PCodeTranscriptItem(
            id: "g", payload: .toolGroup(PCodeToolGroupPayload(entries: [Self.entry(1, "shell")], isExpanded: false)),
            spacingAfter: 4)

        // Wide and narrowest panes alike: the gutter always has room for the chevron.
        for available: CGFloat in [1000, 320, 120] {
            let column = doc.columnMetrics(forAvailableWidth: available)
            let proseSpan = doc.rowHorizontalSpan(for: prose, column: column, availableWidth: available)
            let toolSpan = doc.rowHorizontalSpan(for: tool, column: column, availableWidth: available)
            let groupSpan = doc.rowHorizontalSpan(for: group, column: column, availableWidth: available)
            let nestedSpan = doc.rowHorizontalSpan(for: nested, column: column, availableWidth: available)
            let proseTextX = proseSpan.x + PCodeProseRowView.textInsetX
            #expect(toolSpan.x + PCodeToolRowHeader.textX == proseTextX)
            #expect(groupSpan.x + PCodeToolRowHeader.textX == proseTextX)
            #expect(toolSpan.x >= 0)
            #expect(toolSpan.x + toolSpan.width == proseSpan.x + proseSpan.width)
            // Nested rows keep their relative indent.
            #expect(nestedSpan.x - toolSpan.x == 16)
        }
    }

    @Test @MainActor func collapsedNoteHangsItsChevronInTheGutterBesideItsFirstLine() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let long = String(repeating: "A note that runs on for quite a while before it ends. ", count: 8)
        let payload = PCodeNarrationPayload(
            messageID: "m1", markdown: long, excerpt: long, referenceDefinitions: "", hasMore: false, isExpanded: false)
        let row = PCodeNarrationRowView()
        _ = row.configure(
            payload: payload,
            attributedText: PCodeNarrationRowView.attributedText(for: payload, typography: snap, theme: theme),
            width: 500,
            typography: snap,
            theme: theme,
            selectedRange: nil,
            onToggle: {})
        #expect(row.isExpandable)
        #expect(row.textView.frame.minX == PCodeToolRowHeader.textX)
        #expect(row.glyphView.frame.minX == PCodeToolRowHeader.glyphX)
        #expect(row.glyphView.frame.maxX <= row.textView.frame.minX)
        #expect(row.glyphView.showsChevron)
        // The click target hugs the note, chevron through text.
        #expect(row.tapButton.frame == row.hugRect)
        #expect(row.hugRect.minX < row.glyphView.frame.minX)
        #expect(row.peekAnchorRect != nil)
    }

    @Test @MainActor func peekSchedulerWaitsOutTheDwellAndCancelsOnLeaveScrollOrClick() {
        let scheduler = PCodeRowPeekScheduler()
        var shown: [String] = []
        var hides = 0
        scheduler.onShow = { shown.append($0) }
        scheduler.onHide = { hides += 1 }

        // Hovering only starts the dwell; nothing shows yet.
        scheduler.hoverChanged(to: "a")
        #expect(scheduler.pendingItemID == "a")
        #expect(shown.isEmpty)
        // Leaving before the dwell ends cancels it.
        scheduler.hoverChanged(to: nil)
        #expect(scheduler.pendingItemID == nil)
        scheduler.fireOpen()
        #expect(shown.isEmpty)

        // Dwell finishes: the peek shows.
        scheduler.hoverChanged(to: "a")
        scheduler.fireOpen()
        #expect(shown == ["a"])
        #expect(scheduler.shownItemID == "a")
        // Moving onto the peek keeps it; hovering the same row again is a no-op.
        scheduler.hoverChanged(to: nil, overPeek: true)
        scheduler.hoverChanged(to: "a")
        #expect(scheduler.shownItemID == "a")
        #expect(hides == 0)

        // Scroll, mouse-down or a drag cancel at once.
        scheduler.cancel()
        #expect(scheduler.shownItemID == nil)
        #expect(hides == 1)

        // Moving straight to another row swaps the peek after that row's own dwell.
        scheduler.hoverChanged(to: "a")
        scheduler.fireOpen()
        scheduler.hoverChanged(to: "b")
        #expect(scheduler.shownItemID == nil)
        #expect(hides == 2)
        #expect(scheduler.pendingItemID == "b")
        scheduler.fireOpen()
        #expect(shown == ["a", "a", "b"])
        scheduler.cancel()
    }

    @Test func peekContentShowsWhatTheRowHolds() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot

        // A group: the whole breakdown, then each call with its own duration.
        let entries = [Self.entry(1, "shell", elapsed: 1.2), Self.entry(2, "read_file"), Self.entry(3, "edit_file"), Self.entry(4, "write_file")]
        let group = PCodeTranscriptItem(
            id: "g", payload: .toolGroup(PCodeToolGroupPayload(entries: entries, isExpanded: false)), spacingAfter: 4)
        let groupText = PCodeRowPeekContent.attributedText(for: group, typography: snap, theme: theme)?.string ?? ""
        #expect(groupText.hasPrefix("4 tools · 1 shell · 1 read · 1 edit · 1 write"))
        #expect(groupText.contains("$ shell 1  1.2s"))
        #expect(groupText.contains("read read_file 2"))
        #expect(groupText.components(separatedBy: "\n").count == 5)

        // A single call: its summary, then the first lines of output.
        let output = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let call = PCodePeekToolCall(
            id: 9, name: "shell", detail: "make test", failed: false, elapsedSeconds: 3.0,
            command: "make test", output: output)
        let tool = PCodeTranscriptItem(id: "call-9", payload: .tool(call, isExpanded: false), spacingAfter: 4)
        let toolText = PCodeRowPeekContent.attributedText(for: tool, typography: snap, theme: theme)?.string ?? ""
        #expect(toolText.contains("make test"))
        #expect(toolText.contains("line 1\n"))
        #expect(toolText.contains("line \(PCodeRowPeekContent.maxOutputLines)"))
        #expect(!toolText.contains("line \(PCodeRowPeekContent.maxOutputLines + 1)\n"))
        #expect(toolText.contains("\(30 - PCodeRowPeekContent.maxOutputLines) more lines"))

        // A collapsed note: more of its text than the two collapsed lines.
        let long = String(repeating: "word ", count: 120)
        let note = PCodeTranscriptItem(
            id: "narration-m",
            payload: .narration(PCodeNarrationPayload(
                messageID: "m", markdown: long, excerpt: "word word", referenceDefinitions: "", hasMore: true,
                isExpanded: false)),
            spacingAfter: 4)
        let noteText = PCodeRowPeekContent.attributedText(for: note, typography: snap, theme: theme)?.string ?? ""
        #expect(noteText.count > 400)

        // Expanded rows (already showing everything) and rows with nothing hidden don't peek.
        let expanded = PCodeTranscriptItem(id: "call-9", payload: .tool(call, isExpanded: true), spacingAfter: 4)
        #expect(PCodeRowPeekContent.attributedText(for: expanded, typography: snap, theme: theme) == nil)
        let tiny = PCodePeekToolCall(id: 10, name: "read_file", detail: "a.swift", failed: false, elapsedSeconds: 0.1, command: "")
        let tinyItem = PCodeTranscriptItem(id: "call-10", payload: .tool(tiny, isExpanded: false), spacingAfter: 4)
        #expect(PCodeRowPeekContent.attributedText(for: tinyItem, typography: snap, theme: theme) == nil)
    }

    @Test @MainActor func peekIsAnOverlayThatNeverReflowsTheTranscript() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = true
        let calls = (1...4).map { n in
            PCodeTranscriptItem(
                id: "call-\(n)",
                payload: .tool(PCodePeekToolCall(
                    id: n, name: "shell", detail: "echo \(n)", failed: false, elapsedSeconds: 0.5,
                    command: "echo \(n)"), isExpanded: false),
                spacingAfter: 4)
        }
        doc.setItems(calls + [
            PCodeTranscriptItem(
                id: "p", payload: .prose(markdown: "After", referenceDefinitions: "", copyMarkdown: "After"), spacingAfter: 8),
        ], pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        let before = doc.layoutEngine.entries.map { ($0.yOffset, $0.height) }
        #expect(doc.items.first?.kind == .toolGroup)
        guard let groupID = doc.items.first?.id else { return }

        doc.showRowPeek(for: groupID)
        guard let peek = doc.rowPeekView else {
            Issue.record("Expected a peek view")
            return
        }
        #expect(peek.superview === scrollView)
        // Below its row, inside the visible transcript.
        if let row = doc.mountedRow(forItemID: groupID), let anchor = row.peekAnchorRect {
            let peekInDoc = doc.convert(peek.frame, from: scrollView)
            #expect(peekInDoc.minY >= row.convert(anchor, to: doc).maxY)
            #expect(scrollView.bounds.contains(peek.frame))
        } else {
            Issue.record("Expected the group row mounted with a peek anchor")
        }
        doc.layoutSubtreeIfNeeded()
        let after = doc.layoutEngine.entries.map { ($0.yOffset, $0.height) }
        #expect(before.map(\.0) == after.map(\.0))
        #expect(before.map(\.1) == after.map(\.1))

        // Clicking the transcript closes it.
        doc.rowPeek.hoverChanged(to: groupID)
        doc.rowPeek.fireOpen()
        doc.rowPeek.cancel()
        #expect(doc.rowPeek.shownItemID == nil)
    }
}
