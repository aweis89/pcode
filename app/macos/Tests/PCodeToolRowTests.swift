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

    @Test @MainActor func compactDelegatePreservesRoleAndOutcome() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        for (summary, title, status) in [
            ("worker · Audit A → B → Completed", "Audit A → B", PCodeRowDisclosureGlyph.Status.succeeded),
            ("reviewer · Check tests → Timed out", "reviewer · Check tests → Timed out", .failed),
            ("worker · Check tests → Cancelled", "Check tests → Cancelled", .stopped),
            ("worker · Check tests → Did not complete", "Check tests → Did not complete", .stopped),
        ] {
            let call = PCodePeekToolCall(
                id: 1, name: "delegate_task", detail: summary, failed: status != .succeeded,
                elapsedSeconds: 1, command: "")
            let text = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
            #expect(text.string == title)
            #expect(PCodeToolCardView.glyphStatus(for: call) == status)
        }
    }

    @Test @MainActor func delegateTickerDoesNotMoveClockOrChangeRowHeight() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let card = PCodeToolCardView()
        func render(_ ticker: String) -> CGFloat {
            let call = PCodePeekToolCall(
                id: 1, name: "delegate_task", detail: "worker · Audit", failed: false,
                elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -3),
                nestedSummary: .init(totalCount: 1, failedCount: 0, runningCount: 1, activeTicker: ticker))
            let text = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
            #expect(!text.string.contains("\n"))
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

    @Test @MainActor func peekSchedulerWaitsOutTheDwellAndClosesAfterAGraceOnLeave() {
        let scheduler = PCodeRowPeekScheduler()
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
        let total = PCodeRowPeekContent.maxOutputLines + 20
        let output = (1...total).map { "line \($0)" }.joined(separator: "\n")
        let call = PCodePeekToolCall(
            id: 9, name: "shell", detail: "make test", failed: false, elapsedSeconds: 3.0,
            command: "make test", output: output)
        let tool = PCodeTranscriptItem(id: "call-9", payload: .tool(call, isExpanded: false), spacingAfter: 4)
        let toolText = PCodeRowPeekContent.attributedText(for: tool, typography: snap, theme: theme)?.string ?? ""
        #expect(toolText.contains("make test"))
        #expect(toolText.contains("line 1\n"))
        #expect(toolText.contains("line \(PCodeRowPeekContent.maxOutputLines)"))
        #expect(!toolText.contains("line \(PCodeRowPeekContent.maxOutputLines + 1)\n"))
        #expect(toolText.contains("\(total - PCodeRowPeekContent.maxOutputLines) more lines"))

        // A sub-agent's report drops the model-facing YAML frontmatter.
        let delegate = PCodePeekToolCall(
            id: 11, name: "delegate_task", detail: "worker", failed: false, elapsedSeconds: 5,
            command: "", output: "---\nworker_id: w7\nworkspace_mode: shared\n---\n\nEdited the docs.")
        let delegateItem = PCodeTranscriptItem(id: "call-11", payload: .tool(delegate, isExpanded: false), spacingAfter: 4)
        let delegateText = PCodeRowPeekContent.attributedText(for: delegateItem, typography: snap, theme: theme)?.string ?? ""
        #expect(delegateText.contains("Edited the docs."))
        #expect(!delegateText.contains("worker_id"))
        #expect(!delegateText.contains("workspace_mode"))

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

    /// A windowed transcript: a peekable settled group, a running call, a windowed running
    /// group, then enough prose to scroll.
    @MainActor private func peekHarness() -> (NSWindow, PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 420)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = false
        let group = PCodeToolGroupPayload(entries: (1...4).map { Self.entry($0, "shell") }, isExpanded: false)
        let running = PCodePeekToolCall(
            id: 50, name: "shell", detail: "make", failed: false, elapsedSeconds: nil, command: "make",
            output: "a\nb", isRunning: true, startedAt: Date())
        let windowed = PCodeToolGroupPayload(
            entries: [Self.entry(60, "read_file")], isExpanded: false, windowRows: 1)
        var items: [PCodeTranscriptItem] = [
            PCodeTranscriptItem(id: "g", payload: .toolGroup(group), spacingAfter: 8),
            PCodeTranscriptItem(id: "call-50", payload: .tool(running, isExpanded: false), spacingAfter: 8),
            PCodeTranscriptItem(id: "w", payload: .toolGroup(windowed), spacingAfter: 8),
        ]
        for n in 0..<40 {
            items.append(PCodeTranscriptItem(
                id: "p\(n)", payload: .prose(markdown: "Paragraph \(n).", referenceDefinitions: "", copyMarkdown: ""),
                spacingAfter: 8))
        }
        doc.setItems(items, pinToBottom: false)
        doc.layoutSubtreeIfNeeded()
        return (window, scrollView, doc)
    }

    @MainActor private func showPeek(_ doc: PCodeTranscriptDocumentView, _ id: String = "g") {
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
        #expect(doc.rowPeek.shownItemID == "g")
        // Below its row, inside the unobscured transcript.
        if let row = doc.mountedRow(forItemID: "g"), let anchor = row.peekAnchorRect {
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

    @Test @MainActor func aLongPeekScrollsFromItsTopAndTakesThePointer() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let peek = PCodeRowPeekView()
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        host.addSubview(peek)
        let long = NSAttributedString(
            string: (1...80).map { "line \($0)" }.joined(separator: "\n"),
            attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let size = peek.configure(text: long, maxWidth: 500, theme: theme)
        peek.frame = CGRect(origin: CGPoint(x: 10, y: 10), size: size)
        #expect(size.height <= PCodeRowPeekView.maxHeight + 0.5)
        #expect(peek.isScrollable)
        // The text starts at the top of the card (no blank band) and the rest scrolls.
        #expect(peek.scrollView.frame.minY == PCodeRowPeekView.padY)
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
        doc.rowPeek.hoverChanged(to: "g")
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
        #expect(doc.rowPeek.shownItemID == "g")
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
        #expect(doc.rowPeek.shownItemID == "g")
        scrollView.frame = CGRect(x: 0, y: 0, width: 640, height: 420)
        scrollView.layoutSubtreeIfNeeded()
        #expect(doc.rowPeek.shownItemID == nil)

        // The window losing key closes it (no mouseExited arrives then).
        showPeek(doc)
        #expect(doc.rowPeek.shownItemID == "g")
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
        doc.rowPeek.hoverChanged(to: "g")
        #expect(doc.rowPeekEventMonitor != nil)
        doc.viewWillMove(toWindow: nil)
        #expect(doc.rowPeekEventMonitor == nil)
    }

    @Test @MainActor func runningAndLiveGroupRowsNeverPeek() {
        let (window, _, doc) = peekHarness()
        _ = window
        #expect(doc.mountedRow(forItemID: "g")?.peekAnchorRect != nil)
        #expect(doc.mountedRow(forItemID: "call-50")?.peekAnchorRect == nil)
        #expect(doc.mountedRow(forItemID: "w")?.peekAnchorRect == nil)
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        for id in ["call-50", "w"] {
            guard let item = doc.item(withID: id) else {
                Issue.record("Missing \(id)")
                continue
            }
            #expect(PCodeRowPeekContent.attributedText(for: item, typography: PCodeTypography.shared.snapshot, theme: theme) == nil)
            showPeek(doc, id)
            #expect(doc.rowPeek.shownItemID == nil)
            #expect(doc.rowPeekView?.superview == nil)
        }
    }

    @Test @MainActor func hoverOnlyControlsAreAccessibilityActions() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let doc = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: theme)
        doc.groupTools = false
        var inspected: [String] = []
        doc.onInspectCommand = { id, _ in inspected.append("command:\(id)") }
        doc.onInspectDiff = { id, _ in inspected.append("diff:\(id)") }
        doc.onInspectFile = { path, _, _ in inspected.append("file:\(path)") }
        let call = PCodePeekToolCall(
            id: 1, name: "shell", detail: "ls", failed: false, elapsedSeconds: 0.2, command: "ls", output: "a\nb")
        let diff = PCodeDiffPayload(
            callID: "e1", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-a\n+b\n", added: 1, removed: 1,
            isPreview: false, truncated: false, depth: 0, toolName: "edit_file")
        let group = PCodeToolGroupPayload(entries: [Self.entry(7, "shell"), Self.entry(8, "shell")], isExpanded: false)
        doc.setItems([
            PCodeTranscriptItem(id: "call-1", payload: .tool(call, isExpanded: false), spacingAfter: 8),
            PCodeTranscriptItem(id: "call-e1", payload: .diff(diff, isExpanded: false), spacingAfter: 8),
            PCodeTranscriptItem(id: "g", payload: .toolGroup(group), spacingAfter: 8),
        ], pinToBottom: false)

        let elements = (doc.accessibilityChildren() ?? []).compactMap { $0 as? PCodeTranscriptAccessibilityRowElement }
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
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let diff = PCodeDiffPayload(
            callID: "e1", path: "a.swift", operation: "edit", patch: "@@ -1 +1 @@\n-old\n+new\n",
            added: 1, removed: 1, isPreview: false, truncated: false, depth: 0,
            toolName: "edit_file", elapsedSeconds: 0.05)
        #expect(PCodeDiffCardView.summaryLine(for: diff) == "edit a.swift +1 −1")
        let width: CGFloat = 520
        for isExpanded in [false, true] {
            let card = PCodeDiffCardView()
            _ = card.configure(
                payload: diff,
                isExpanded: isExpanded,
                attributedPatch: PCodeDiffCardView.attributedPatch(for: diff, typography: snap, theme: theme),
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
            #expect(card.elapsedLabel.frame.maxY <= PCodeToolRowHeader.height)
            #expect(abs(card.hugRect.maxX - (card.elapsedLabel.frame.maxX + PCodeToolRowHeader.hugTrailingPad)) < 0.5)
            #expect(card.headerText.frame.minX == PCodeToolRowHeader.textX)
        }
    }

    @Test func peekContentForWorkGroupShowsChronologicalNotesAndTools() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let editEntry = PCodeToolGroupEntry(
            id: "call-e1",
            content: .diff(PCodeDiffPayload(
                callID: "e1", path: "Sidebar.swift", operation: "edit",
                patch: "@@ -1 +1 @@\n-a\n+b\n", added: 1, removed: 1,
                isPreview: false, truncated: false, depth: 0,
                toolName: "edit_file", elapsedSeconds: 0.02)),
            depth: 0)
        let steps: [PCodeToolGroupPayload.WorkStep] = [
            .note(id: "narration-1", excerpt: "Checking the **grouping** rules."),
            .toolGroup(id: "tool-group-call-1", summary: "4 reads", elapsed: "0.4s", failedCount: 0, succeededCount: 4),
            .note(id: "narration-2", excerpt: "Applying the edit now."),
            .entry(editEntry),
        ]
        let entries = [Self.entry(1, "read_file"), Self.entry(2, "read_file"), Self.entry(3, "read_file"), Self.entry(4, "read_file"), editEntry]
        let payload = PCodeToolGroupPayload(entries: entries, isExpanded: false, noteCount: 2, workSteps: steps)
        let item = PCodeTranscriptItem(id: "work-group-narration-1", payload: .toolGroup(payload), spacingAfter: 6)

        let text = PCodeRowPeekContent.attributedText(for: item, typography: snap, theme: theme)?.string ?? ""
        #expect(text.hasPrefix("5 tools · 1 edit · 4 reads · 2 notes"))
        #expect(text.contains("Checking the grouping rules."))
        #expect(!text.contains("**grouping**"))
        #expect(text.contains("✓ 4 reads  0.4s"))
        #expect(text.contains("Applying the edit now."))
        #expect(text.contains("✓ edit Sidebar.swift +1 −1  0.02s"))

        // Work steps past maxEntries fold into `+N more`.
        let manySteps = (1...(PCodeRowPeekContent.maxEntries + 5)).map {
            PCodeToolGroupPayload.WorkStep.note(id: "narration-\($0)", excerpt: "Step \($0)")
        }
        let capped = PCodeToolGroupPayload(entries: [editEntry], isExpanded: false, noteCount: manySteps.count, workSteps: manySteps)
        let cappedText = PCodeRowPeekContent.attributedText(
            for: PCodeTranscriptItem(id: "work-group-cap", payload: .toolGroup(capped), spacingAfter: 6),
            typography: snap,
            theme: theme)?.string ?? ""
        #expect(cappedText.contains("Step \(PCodeRowPeekContent.maxEntries)"))
        #expect(!cappedText.contains("Step \(PCodeRowPeekContent.maxEntries + 1)"))
        #expect(cappedText.contains("+5 more"))
    }

    @Test func workGroupPeekSanitizesMarkdownClampsHeadingsAndUsesStepGlyphs() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let baseFont = snap.proseNSFont(scale: 0.82)
        let longMarkdown = String(repeating: "word ", count: 47) + "**important** trailing clause"
        let steps: [PCodeToolGroupPayload.WorkStep] = [
            .note(id: "n-heading", excerpt: "# Big heading"),
            .note(id: "n-quote", excerpt: "> Quoted text\n> second line"),
            .note(id: "n-list", excerpt: "- First item\n- Second item"),
            .note(id: "n-break", excerpt: "---\n\nAfter break"),
            .note(id: "n-ref", excerpt: "See [the docs][d] now.", referenceDefinitions: "[d]: https://example.com"),
            .note(id: "n-clip", excerpt: longMarkdown),
            .toolGroup(id: "g-partial", summary: "2 shells · 1 failed", elapsed: "1.0s", failedCount: 1, succeededCount: 1),
            .toolGroup(id: "g-fail", summary: "2 shells · 2 failed", elapsed: "2.0s", failedCount: 2, succeededCount: 0),
        ]
        let payload = PCodeToolGroupPayload(
            entries: [Self.entry(1, "shell", failed: true)],
            isExpanded: false,
            noteCount: 6,
            workSteps: steps)
        let item = PCodeTranscriptItem(id: "work-group-sanitized", payload: .toolGroup(payload), spacingAfter: 6)
        guard let attr = PCodeRowPeekContent.attributedText(for: item, typography: snap, theme: theme) else {
            Issue.record("Expected work group peek text")
            return
        }
        let text = attr.string
        #expect(text.contains("Big heading"))
        #expect(text.contains("Quoted text second line"))
        #expect(text.contains("First item"))
        #expect(!text.contains("\t"))
        #expect(text.contains("After break"))
        #expect(!text.contains("\u{00A0}"))
        #expect(text.contains("See the docs now."))
        #expect(!text.contains("[d]"))
        #expect(!text.contains("**important**"))
        #expect(text.contains("…"))
        #expect(text.contains("• 2 shells · 1 failed  1.0s"))
        #expect(text.contains("✗ 2 shells · 2 failed  2.0s"))

        let full = NSRange(location: 0, length: attr.length)
        var hasBlockquote = false
        var hasLink = false
        var hasBreak = false
        attr.enumerateAttributes(in: full, options: []) { attrs, _, _ in
            if attrs[.pcodeBlockquoteDepth] != nil { hasBlockquote = true }
            if attrs[.link] != nil { hasLink = true }
            if attrs[.pcodeThematicBreak] != nil { hasBreak = true }
        }
        #expect(!hasBlockquote)
        #expect(!hasLink)
        #expect(!hasBreak)

        let headingRange = (text as NSString).range(of: "Big heading")
        #expect(headingRange.location != NSNotFound)
        if let headingFont = attr.attribute(.font, at: headingRange.location, effectiveRange: nil) as? NSFont {
            #expect(headingFont.pointSize <= baseFont.pointSize + 0.5)
        }
        let refRange = (text as NSString).range(of: "the docs")
        #expect(refRange.location != NSNotFound)
        if let fg = attr.attribute(.foregroundColor, at: refRange.location, effectiveRange: nil) as? NSColor {
            #expect(fg != theme.linkColor)
        }
    }

    private static func workerIdentity(
        model: String,
        lead: String = "antigravity:gemini-4-neon",
        reason: String = "auto"
    ) -> PCodeWorkerIdentity {
        PCodeWorkerIdentity(model: model, lead: lead, reason: reason)
    }

    @Test func delegateModelBadgeResolvesProvidersSymbolsAndTints() {
        typealias Kind = PCodeDelegateModelBadgeView.ProviderKind
        #expect(Kind.resolve(provider: "claude", model: "claude:claude-opus-4-6") == .claude)
        #expect(Kind.resolve(provider: "anthropic@work", model: "anthropic:claude-sonnet-4-6") == .claude)
        #expect(Kind.resolve(provider: "antigravity", model: "antigravity:gemini-4-neon") == .google)
        #expect(Kind.resolve(provider: "google-cloud", model: "google-cloud:gemini-2.5-pro") == .google)
        #expect(Kind.resolve(provider: "openai-codex", model: "openai-codex:gpt-5.4") == .openai)
        #expect(Kind.resolve(provider: "openai", model: "openai:o3") == .openai)
        #expect(Kind.resolve(provider: "bedrock", model: "bedrock:anthropic.claude-opus-4-6") == .claude)
        #expect(Kind.resolve(provider: "openrouter", model: "openrouter:google/gemini-2.5-pro") == .google)
        #expect(Kind.resolve(provider: "", model: "gpt-5.4") == .openai)
        #expect(Kind.resolve(provider: "ollama", model: "ollama:llama3.3") == .other)

        let dark = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let light = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        for kind in [Kind.claude, .google, .openai, .other] {
            #expect(NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: nil) != nil)
            #expect(kind.tint(dark) != kind.tint(light))
        }
        #expect(Kind.claude.tint(dark) != Kind.google.tint(dark))
        #expect(Kind.google.tint(dark) != Kind.openai.tint(dark))
        #expect(Kind.claude.tint(dark) != Kind.openai.tint(dark))
    }

    @Test @MainActor func delegateModelBadgeShowsCollapsedExpandedRetainedAfterCompletionAndTooltip() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let identity = Self.workerIdentity(model: "claude:claude-opus-4-6")
        let card = PCodeToolCardView()

        // Running, collapsed, not yet expandable (headerTapButton hidden): badge still renders and hit-tests for tooltip.
        let running = PCodePeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · Audit settings", failed: false,
            elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -4),
            workerIdentity: identity)
        let runningAttr = PCodeToolCardView.attributedText(for: running, isExpanded: false, typography: snap, theme: theme)
        let runningH = card.configure(
            call: running, isExpanded: false, attributedText: runningAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(runningH == PCodeToolRowHeader.height)
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.providerKind == .claude)
        #expect(card.modelBadgeView.symbolName == "asterisk")
        #expect(card.modelBadgeView.iconView.image != nil)
        #expect(card.modelBadgeView.iconView.contentTintColor != nil)
        #expect(card.modelBadgeView.labelText == PCodeDelegateModelBadgeView.displayLabel(for: identity))
        #expect(card.modelBadgeView.labelView.stringValue == card.modelBadgeView.labelText)
        #expect(card.modelBadgeView.toolTip == PCodeDelegateModelBadgeView.resolvedHelp(for: identity))
        #expect(card.modelBadgeView.frame.height == PCodeDelegateModelBadgeView.height)
        #expect(card.hugRect.contains(card.modelBadgeView.frame))
        #expect(card.modelBadgeView.frame.minX > card.textView.frame.maxX)
        #expect(card.modelBadgeView.frame.maxX < card.elapsedLabel.frame.minX)
        card.frame = CGRect(x: 0, y: 0, width: 480, height: runningH)
        let badgeCenter = CGPoint(x: card.modelBadgeView.frame.midX, y: card.modelBadgeView.frame.midY)
        #expect(card.hitTest(badgeCenter) === card.modelBadgeView)

        // Completed, collapsed: badge is retained with identical row height and tooltip.
        let settled = PCodePeekToolCall(
            id: 1, name: "delegate_task", detail: "worker · Audit settings → Completed", failed: false,
            elapsedSeconds: 4.2, command: "", output: "All clean.", isRunning: false,
            nestedSummary: .init(totalCount: 3, failedCount: 0, runningCount: 0, activeTicker: nil),
            workerIdentity: identity)
        let settledAttr = PCodeToolCardView.attributedText(for: settled, isExpanded: false, typography: snap, theme: theme)
        let settledH = card.configure(
            call: settled, isExpanded: false, attributedText: settledAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(settledH == runningH)
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.labelText == PCodeDelegateModelBadgeView.displayLabel(for: identity))
        #expect(card.modelBadgeView.toolTip == PCodeDelegateModelBadgeView.resolvedHelp(for: identity))
        #expect(card.hitTest(CGPoint(x: card.modelBadgeView.frame.midX, y: card.modelBadgeView.frame.midY)) === card.modelBadgeView)

        // Expanded, settled: badge stays on header line without adding height.
        let expandedAttr = PCodeToolCardView.attributedText(for: settled, isExpanded: true, typography: snap, theme: theme)
        let expandedH = card.configure(
            call: settled, isExpanded: true, attributedText: expandedAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.frame.maxY <= PCodeToolRowHeader.height)
        #expect(card.modelBadgeView.frame.maxX < card.elapsedLabel.frame.minX)
        #expect(card.hugRect.contains(card.modelBadgeView.frame))
        #expect(card.modelBadgeView.toolTip == PCodeDelegateModelBadgeView.resolvedHelp(for: identity))

        let plainSettled = PCodePeekToolCall(
            id: 2, name: "delegate_task", detail: "worker · Audit settings → Completed", failed: false,
            elapsedSeconds: 4.2, command: "", output: "All clean.", isRunning: false,
            nestedSummary: .init(totalCount: 3, failedCount: 0, runningCount: 0, activeTicker: nil))
        let plainCard = PCodeToolCardView()
        let plainExpandedAttr = PCodeToolCardView.attributedText(for: plainSettled, isExpanded: true, typography: snap, theme: theme)
        let plainExpandedH = plainCard.configure(
            call: plainSettled, isExpanded: true, attributedText: plainExpandedAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(plainCard.modelBadgeView.isHidden)
        #expect(abs(expandedH - plainExpandedH) < 0.5)

        // Reuse clears the badge, and non-delegate tools never show one.
        card.resetForTranscriptReuse()
        #expect(card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.toolTip == nil)
        #expect(card.modelBadgeView.providerKind == nil)

        let shell = PCodePeekToolCall(
            id: 3, name: "shell", detail: "echo hi", failed: false, elapsedSeconds: 0.2,
            command: "echo hi", workerIdentity: identity)
        let shellAttr = PCodeToolCardView.attributedText(for: shell, isExpanded: false, typography: snap, theme: theme)
        _ = card.configure(
            call: shell, isExpanded: false, attributedText: shellAttr, width: 480,
            theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        #expect(card.modelBadgeView.isHidden)
    }

    @Test @MainActor func delegateModelBadgeKeepsTickerClockAndHoverSteadyWithoutOverflow() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let identity = Self.workerIdentity(model: "antigravity:gemini-4-neon", lead: "claude:claude-opus-4-6")
        let card = PCodeToolCardView()

        func render(_ ticker: String, width: CGFloat = 340) -> CGFloat {
            let call = PCodePeekToolCall(
                id: 10, name: "delegate_task", detail: "worker · Audit", failed: false,
                elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date(timeIntervalSinceNow: -3),
                nestedSummary: .init(totalCount: 1, failedCount: 0, runningCount: 1, activeTicker: ticker),
                workerIdentity: identity)
            let text = PCodeToolCardView.attributedText(for: call, isExpanded: false, typography: snap, theme: theme)
            return card.configure(
                call: call, isExpanded: false, attributedText: text, width: width,
                theme: theme, selectedRange: nil, onToggle: {}, onInspect: {})
        }

        let height = render("Reading a")
        let badgeFrame = card.modelBadgeView.frame
        let clockEdge = card.elapsedLabel.frame.maxX
        #expect(height == PCodeToolRowHeader.height)
        #expect(!card.modelBadgeView.isHidden)
        #expect(card.modelBadgeView.providerKind == .google)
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
        #expect(narrowHeight == PCodeToolRowHeader.height)
        #expect(card.elapsedLabel.frame.maxX <= 210)
        if !card.modelBadgeView.isHidden {
            #expect(card.modelBadgeView.frame.maxX < card.elapsedLabel.frame.minX)
        }
    }
}
