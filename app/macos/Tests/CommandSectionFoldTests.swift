import AppKit
import Foundation
import Testing
@testable import Pcode

/// A long `Commands` section folds into its heading, so a turn's finished commands cost one
/// line; the heading itself is a header line like the rows under it.
extension TranscriptTests {
    private static func foldRead(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: "call-\(id)",
            payload: .tool(PeekToolCall(
                id: abs(id.hashValue % 100_000), name: "read_file", detail: "\(id).swift", failed: false,
                elapsedSeconds: 0.2, command: ""), isExpanded: false),
            spacingAfter: 5)
    }

    private static func foldJob(
        _ id: String, exit: Int = 0, running: Bool = false, stopped: Bool = false, isExpanded: Bool = false
    ) -> TranscriptItem {
        let outcome = running ? "still running" : stopped ? "stopped" : "exit \(exit)"
        return TranscriptItem(
            id: "call-\(id)",
            payload: .tool(PeekToolCall(
                id: abs(id.hashValue % 100_000), name: "shell", detail: "make \(id) → \(id) · \(outcome)",
                failed: false, elapsedSeconds: running ? nil : 63, command: "make \(id)",
                output: running ? "" : "built\n[\(id) · \(outcome) · 1m03s]", isRunning: running,
                startedAt: running ? Date(timeIntervalSinceNow: -30) : nil, isBackgroundJob: true,
                exitCode: running ? nil : exit, purpose: "Run \(id)", jobID: id), isExpanded: isExpanded),
            spacingAfter: 5)
    }

    private static func foldAgent(_ id: String) -> TranscriptItem {
        TranscriptItem(
            id: "call-\(id)",
            payload: .tool(PeekToolCall(
                id: abs(id.hashValue % 100_000), name: "delegate_task", detail: "worker · Review \(id) → Completed",
                failed: false, elapsedSeconds: 144, command: "", output: "Looks good."), isExpanded: false),
            spacingAfter: 5)
    }

    private static func foldAnswer(
        _ id: String = "answer", _ text: String = "The build is running."
    ) -> TranscriptItem {
        TranscriptItem(
            id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10)
    }

    /// Reads split by `jobs`, so the stretch is sectioned; `tail` follows the last read.
    private static func foldStretch(
        _ jobs: [TranscriptItem], tail: [TranscriptItem] = []
    ) -> [TranscriptItem] {
        var raw = [foldRead("r0")]
        for (n, job) in jobs.enumerated() {
            raw.append(job)
            raw.append(foldRead("r\(n + 1)"))
        }
        return raw + tail
    }

    private static func foldProject(
        _ raw: [TranscriptItem], expanded: Set<String> = [], listed: Set<String> = []
    ) -> ToolGrouper.Projection {
        ToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: expanded, absorbPulses: [:],
            listedSectionIDs: listed)
    }

    private static let foldSectionID = ToolGrouper.commandSectionIDPrefix + "call-r0"
    private static let foldDigestID = ToolGrouper.digestIDPrefix + "call-r0"
    private static let foldHeadingID = "section-commands-call-r0"
    private static let foldListedIDs = [foldHeadingID, "call-j1", "call-j2", "call-j3", "call-j4"]

    @MainActor private static func foldDoc() -> (NSWindow, TranscriptScrollView, TranscriptDocumentView) {
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = TranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.scrollerStyle = .overlay
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.cardHolds.minimumRunningLookSeconds = 0
        doc.cardHolds.minimumLiveCardSeconds = 0.15
        return (window, scrollView, doc)
    }

    @MainActor private static func foldScreenY(
        _ id: String, _ doc: TranscriptDocumentView, _ scrollView: TranscriptScrollView
    ) -> CGFloat? {
        guard let idx = doc.indexOfItem(id: id), doc.layoutEngine.entries.indices.contains(idx) else { return nil }
        return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
    }

    @Test func aStoppedJobIsNotCountedAsFailedListedOrFolded() throws {
        let stopped = Self.foldJob("j1", exit: -15, stopped: true)
        let listed = Self.foldProject(Self.foldStretch([stopped, Self.foldJob("j2")])).items
        guard case .note(let heading, _) = listed[0].payload else {
            Issue.record("a listed section starts with its heading")
            return
        }
        #expect(heading == "Commands · 2 completed")

        let limit = ToolGrouper.sectionListLimit
        let jobs = [stopped] + (2...(limit + 1)).map { Self.foldJob("j\($0)") }
        guard case .toolGroup(let section) = Self.foldProject(Self.foldStretch(jobs)).items[0].payload else {
            Issue.record("a folded section is a group row")
            return
        }
        #expect(section.plainSummaryText == "Commands · \(limit + 1) completed")
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        #expect(ToolGroupCardView.windowGlyph(for: section.entries[0], theme: theme).0 == "■")
    }

    @Test func aCommandsSectionListsUpToItsLimitThenFoldsIntoItsHeading() throws {
        let limit = ToolGrouper.sectionListLimit
        let listed = Self.foldProject(Self.foldStretch((1...limit).map { Self.foldJob("j\($0)") })).items
        #expect(listed.map(\.id) == [Self.foldHeadingID] + (1...limit).map { "call-j\($0)" } + [Self.foldDigestID])

        let jobs = (1...limit).map { Self.foldJob("j\($0)") } + [Self.foldJob("j\(limit + 1)", exit: 2)]
        let projection = Self.foldProject(Self.foldStretch(jobs))
        #expect(projection.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID])
        guard case .toolGroup(let section) = projection.items[0].payload else {
            Issue.record("a folded section is a group row")
            return
        }
        #expect(section.isCommandSection && !section.isExpanded && !section.isWorkGroup)
        // It reads as the heading it replaced, and a non-zero exit is a failure here.
        #expect(section.plainSummaryText == "Commands · \(limit) completed · 1 failed")
        #expect(section.entries.map(\.id) == (1...(limit + 1)).map { "call-j\($0)" })
        // Summed background time measures nothing, and the chevron is the row's only mark.
        #expect(section.rowElapsedText == nil)
        #expect(ToolGroupCardView.glyphStatus(for: section) == .none)
        // The hover peek marks the non-zero exit as quietly as its own row does.
        let theme = TranscriptTheme.make(background: .black, foreground: .white)
        #expect(ToolGroupCardView.windowGlyph(for: section.entries[limit], theme: theme).0 == "•")
        #expect(ToolGroupCardView.windowGlyph(for: section.entries[0], theme: theme).0 == "✓")
        // Find and reveal reach every folded command through the row.
        #expect(projection.groupIDByRawItemID["call-j1"] == Self.foldSectionID)
    }

    @Test func aFoldedCommandsSectionOpensToItsRowsAndListsWhenTheDocumentSaysSo() {
        let jobs = (1...4).map { Self.foldJob("j\($0)") }
        let opened = Self.foldProject(Self.foldStretch(jobs), expanded: [Self.foldSectionID])
        #expect(opened.items.map(\.id)
            == [Self.foldSectionID, "call-j1", "call-j2", "call-j3", "call-j4", Self.foldDigestID])
        #expect(opened.items[1...4].allSatisfy { $0.depth == 1 })
        #expect(opened.groupIDByRawItemID["call-j1"] == nil)

        // The document keeps a section listed while folding it would disturb the reader.
        #expect(Self.foldProject(Self.foldStretch(jobs), listed: [Self.foldSectionID]).items.map(\.id)
            == Self.foldListedIDs + [Self.foldDigestID])
        #expect(ToolGrouper.commandHeadingID(forSectionID: Self.foldSectionID) == Self.foldHeadingID)
        // An open command does not by itself keep the list: only the document decides, so
        // the section's form never depends on which projection happens to run next.
        var reading = jobs
        reading[1] = Self.foldJob("j2", isExpanded: true)
        #expect(Self.foldProject(Self.foldStretch(reading)).items.map(\.id) == [Self.foldSectionID, Self.foldDigestID])
    }

    @Test func subAgentsAreAlwaysListedBelowAFoldedCommandsSection() {
        var raw = Self.foldStretch((1...4).map { Self.foldJob("j\($0)") })
        for n in 1...5 {
            raw.append(Self.foldAgent("w\(n)"))
            raw.append(Self.foldRead("s\(n)"))
        }
        let items = Self.foldProject(raw).items
        #expect(items.map(\.id) == [Self.foldSectionID, "section-agents-call-r0"]
            + (1...5).map { "call-w\($0)" } + [Self.foldDigestID])
        #expect(items[0].spacingAfter == ToolGrouper.sectionGap)
    }

    @Test @MainActor func aHeadingIsAHeaderLineOnTheRowsChevronEdge() throws {
        let theme = TranscriptTheme.make(background: .white, foreground: .black)
        let snap = Typography.shared.snapshot
        let text = "Commands · 2 completed · 1 failed"
        let heading = NoteRowView.attributedText(for: text, tone: .commandHeading, typography: snap, theme: theme)
        #expect(heading.string == text)
        // The title is set apart from its counts by weight, in the rows' own font.
        let titleFont = try #require(heading.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let countFont = try #require(heading.attribute(.font, at: heading.length - 1, effectiveRange: nil) as? NSFont)
        #expect(titleFont == ToolRowHeader.labelFont(snap, weight: .medium))
        #expect(countFont == ToolRowHeader.labelFont(snap))

        // The folded row draws the very same line.
        let section = ToolGroupPayload(
            entries: [("j1", 0), ("j2", 0), ("j3", 2)].map { id, exit in
                guard case .tool(let call, _) = Self.foldJob(id, exit: exit).payload else { fatalError() }
                return ToolGroupEntry(id: "call-\(id)", content: .tool(call), depth: 0)
            },
            isExpanded: false, isCommandSection: true)
        #expect(ToolGroupCardView.attributedText(for: section, typography: snap, theme: theme) == heading)

        // And on the same line: as tall as a row, its text where a row's chevron starts.
        let note = NoteRowView(frame: .zero)
        let noteHeight = note.configure(
            attributedText: heading, width: 600, selectedRange: nil, tone: .commandHeading, typography: snap)
        let group = ToolGroupCardView(frame: .zero)
        let groupHeight = group.configure(
            payload: section, attributedText: heading, width: 600 + ToolRowHeader.hang,
            lineHeight: ToolGroupCardView.lineHeight(snap), theme: theme, selectedRange: nil,
            typography: snap, onToggle: {})
        #expect(noteHeight == groupHeight)
        let groupText = try #require(group.primaryTextView).frame
        #expect(note.textView.frame.minX == group.glyphView.frame.minX - ToolRowHeader.hang)
        #expect(note.textView.frame.minY == groupText.minY)
    }

    @Test @MainActor func aSectionStaysListedWhileFoldingWouldMoveTheAnswerThenFoldsOffScreen() async throws {
        // However the fourth command settles: revealed, or the way a `JobFinished` notice does.
        for reveal in [true, false] {
            let (window, scrollView, doc) = Self.foldDoc()
            defer { window.contentView = nil }
            doc.setItems(
                Self.foldStretch(
                    (1...3).map { Self.foldJob("j\($0)") },
                    tail: [Self.foldJob("j4", running: true), Self.foldAnswer()]),
                pinToBottom: true)
            doc.layoutSubtreeIfNeeded()
            #expect(doc.items.map(\.id).suffix(3) == [Self.foldDigestID, "call-j4", "answer"])
            let before = try #require(Self.foldScreenY("answer", doc, scrollView))

            doc.upsertItem(Self.foldJob("j4"), reveal: reveal)
            doc.layoutSubtreeIfNeeded()
            // The command files into its section, which stays a list: nothing above the
            // answer got shorter.
            #expect(doc.items.map(\.id) == Self.foldListedIDs + [Self.foldDigestID, "answer"])
            #expect(doc.folding.isHoldingCommandSection(Self.foldSectionID))
            #expect(try #require(Self.foldScreenY("answer", doc, scrollView)) >= before - 0.5)
            // Neither time nor an unrelated projection folds it while the answer is in view.
            try await Task.sleep(nanoseconds: 200_000_000)
            doc.showThinking.toggle()
            doc.layoutSubtreeIfNeeded()
            #expect(doc.indexOfItem(id: Self.foldHeadingID) != nil)
            #expect(try #require(Self.foldScreenY("answer", doc, scrollView)) >= before - 0.5)

            // The conversation moves on and the section scrolls out of view: it folds there
            // without pulling the visible answer upward.
            let filler = (1...40).map { "Line \($0) of a long later answer." }.joined(separator: "\n\n")
            doc.upsertItem(Self.foldAnswer("later", filler), reveal: false)
            doc.scrollToBottomAndPin()
            doc.layoutSubtreeIfNeeded()
            #expect(try #require(Self.foldScreenY("call-j4", doc, scrollView)) < -40)
            let laterBefore = try #require(Self.foldScreenY("later", doc, scrollView))
            try await Task.sleep(nanoseconds: 250_000_000)
            doc.layoutSubtreeIfNeeded()
            #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "answer", "later"])
            #expect(!doc.folding.isHoldingCommandSection(Self.foldSectionID))
            #expect(try #require(Self.foldScreenY("later", doc, scrollView)) >= laterBefore - 0.5)
        }
    }

    @Test @MainActor func aCommandJoiningAFoldedSectionKeepsItsRowWhileTheAnswerIsOnScreen() async throws {
        let (window, scrollView, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        // Loaded with five settled commands, the section is folded from the start.
        doc.setItems(
            Self.foldStretch(
                (1...5).map { Self.foldJob("j\($0)") }, tail: [Self.foldJob("j6", running: true), Self.foldAnswer()]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "call-j6", "answer"])
        let before = try #require(Self.foldScreenY("answer", doc, scrollView))

        // Joining it would take the command's row away above the answer.
        doc.upsertItem(Self.foldJob("j6"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "call-j6", "answer"])
        #expect(doc.items[0].plainText == "Commands · 5 completed")
        #expect(try #require(Self.foldScreenY("answer", doc, scrollView)) >= before - 0.5)
        try await Task.sleep(nanoseconds: 200_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "call-j6") != nil)

        // Out of view, it joins without pulling the visible answer upward.
        let filler = (1...40).map { "Line \($0) of a long later answer." }.joined(separator: "\n\n")
        doc.upsertItem(Self.foldAnswer("later", filler), reveal: false)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        let laterBefore = try #require(Self.foldScreenY("later", doc, scrollView))
        try await Task.sleep(nanoseconds: 250_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "answer", "later"])
        #expect(doc.items[0].plainText == "Commands · 6 completed")
        #expect(try #require(Self.foldScreenY("later", doc, scrollView)) >= laterBefore - 0.5)
    }

    @Test @MainActor func aFinishedJobNoticeNeverFoldsItsSectionAboveAVisibleAnswer() throws {
        let (window, scrollView, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        let reducer = TranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Ship it", isSide: false, runID: "r1"), reveal: false)
        func read(_ id: String) {
            reducer.apply(.toolSummary(
                callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "", failed: false,
                elapsedSeconds: 0.1, error: "", result: nil, isBackgroundJob: false), reveal: false)
        }
        func start(_ n: Int) {
            reducer.apply(.toolStarted(
                callID: "bg\(n)", parentCallID: "", name: "shell", detail: "make \(n)", command: "make \(n)",
                purpose: "Build \(n)"), reveal: false)
            reducer.apply(.toolSummary(
                callID: "bg\(n)", parentCallID: "", name: "shell", detail: "make \(n) → j\(n) · still running",
                command: "make \(n)", failed: false, elapsedSeconds: 0.01, error: "",
                result: "[j\(n) · running · pid 10 · 1ms]", isBackgroundJob: true), reveal: false)
        }
        func finish(_ n: Int) {
            reducer.apply(.toolSummary(
                callID: "", parentCallID: "", name: "shell", detail: "make \(n) → j\(n) · exit 0",
                command: "make \(n)", failed: false, elapsedSeconds: 5, error: "",
                result: "ok\n[j\(n) · exit 0 · 5s]", isBackgroundJob: true, exitCode: 0, isJobFinished: true),
                reveal: false)
        }
        read("r0")
        for n in 1...4 {
            start(n)
            if n < 4 { finish(n) }
            read("r\(n)")
        }
        reducer.apply(.message(markdown: "Three built; waiting on the fourth."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.filter { $0.kind == .tool }.map(\.id) == ["call-bg1", "call-bg2", "call-bg3", "call-bg4"])
        let headingID = try #require(doc.items.first { $0.kind == .note }?.id)
        let sectionID = ToolGrouper.commandSectionIDPrefix
            + headingID.dropFirst(ToolGrouper.commandHeadingIDPrefix.count)
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let before = try #require(Self.foldScreenY(answerID, doc, scrollView))

        finish(4)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingCommandSection(sectionID))
        #expect(doc.items.filter { $0.kind == .tool }.count == 4)
        #expect(try #require(Self.foldScreenY(answerID, doc, scrollView)) >= before - 0.5)
    }

    @Test @MainActor func anOpenCommandKeepsItsSectionListedUntilTheReaderShutsIt() async throws {
        let (window, _, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        doc.setItems(
            Self.foldStretch((1...3).map { Self.foldJob("j\($0)") }, tail: [Self.foldJob("j4", running: true)]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        doc.toggleExpansionForAccessibility(id: "call-j2")
        doc.layoutSubtreeIfNeeded()

        // No answer is on screen, but folding would shut the command being read.
        doc.upsertItem(Self.foldJob("j4"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == Self.foldListedIDs + [Self.foldDigestID])
        #expect(doc.isItemExpanded(id: "call-j2"))

        // Shut, nothing holds the section any longer.
        doc.toggleExpansionForAccessibility(id: "call-j2")
        doc.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID])

        // Opened by the reader, with a command inside opened too, it shuts when they shut it.
        doc.toggleExpansionForAccessibility(id: Self.foldSectionID)
        doc.layoutSubtreeIfNeeded()
        doc.toggleExpansionForAccessibility(id: "call-j3")
        doc.layoutSubtreeIfNeeded()
        doc.toggleExpansionForAccessibility(id: Self.foldSectionID)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID])
    }

    @Test @MainActor func aCommandSettlingWithNothingBelowFoldsItsSectionAtOnce() throws {
        let (window, _, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        doc.setItems(
            Self.foldStretch((1...3).map { Self.foldJob("j\($0)") }, tail: [Self.foldJob("j4", running: true)]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id).first == Self.foldHeadingID)

        // Nothing is being read below it, so there is nothing to hold still.
        doc.upsertItem(Self.foldJob("j4"), reveal: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID])

        // The reader opens it: the commands are back, one level in.
        doc.toggleExpansionForAccessibility(id: Self.foldSectionID)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id)
            == [Self.foldSectionID, "call-j1", "call-j2", "call-j3", "call-j4", Self.foldDigestID])
    }

    @Test @MainActor func anOffscreenJobFinishingWhilePinnedFoldsWithoutMovingVisibleAnswer() throws {
        let (window, scrollView, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        let filler = (1...40).map { "Line \($0) of a long pinned answer." }.joined(separator: "\n\n")
        doc.setItems(
            Self.foldStretch(
                (1...3).map { Self.foldJob("j\($0)") },
                tail: [Self.foldJob("j4", running: true), Self.foldAnswer("later", filler)]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.following.followsBottom)
        #expect(try #require(Self.foldScreenY("call-j4", doc, scrollView)) < -40)
        let laterBefore = try #require(Self.foldScreenY("later", doc, scrollView))

        // The 4th job finishes above the viewport while pinned to the bottom: it folds
        // immediately, and the scroll origin shifts with it so visible answer text stays put.
        doc.upsertItem(Self.foldJob("j4"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "later"])
        #expect(!doc.folding.isHoldingCommandSection(Self.foldSectionID))
        let laterAfter = try #require(Self.foldScreenY("later", doc, scrollView))
        #expect(abs(laterAfter - laterBefore) <= 0.5)
    }

    @Test @MainActor func expandingAFoldedSectionReleasesTailHeldCommandsImmediately() throws {
        let (window, scrollView, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        doc.setItems(
            Self.foldStretch(
                (1...5).map { Self.foldJob("j\($0)") },
                tail: [Self.foldJob("j6", running: true), Self.foldAnswer()]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let before = try #require(Self.foldScreenY("answer", doc, scrollView))

        doc.upsertItem(Self.foldJob("j6"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "call-j6", "answer"])
        #expect(try #require(Self.foldScreenY("answer", doc, scrollView)) >= before - 0.5)

        // Opening the folded section absorbs the tail-held command right into the open list.
        doc.toggleExpansionForAccessibility(id: Self.foldSectionID)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id)
            == [Self.foldSectionID, "call-j1", "call-j2", "call-j3", "call-j4", "call-j5", "call-j6",
                Self.foldDigestID, "answer"])
        #expect(doc.items[1...6].allSatisfy { $0.depth == 1 })
    }

    @Test @MainActor func aScrolledUpReaderHoldsAboveAnswerThenFoldsOffScreenWithoutShifting() async throws {
        let (window, scrollView, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        let filler = (1...40).map { "Line \($0) of a later answer." }.joined(separator: "\n\n")
        doc.setItems(
            Self.foldStretch(
                (1...3).map { Self.foldJob("j\($0)") },
                tail: [Self.foldJob("j4", running: true), Self.foldAnswer(), Self.foldAnswer("later", filler)]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        // Scroll to the top so j1..j4 and `answer` are visible while scrolled up.
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        let answerBefore = try #require(Self.foldScreenY("answer", doc, scrollView))

        doc.upsertItem(Self.foldJob("j4"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingCommandSection(Self.foldSectionID))
        #expect(try #require(Self.foldScreenY("answer", doc, scrollView)) >= answerBefore - 0.5)

        // Scroll partway down past the commands (still scrolled up, reading `later`).
        let j4Idx = try #require(doc.indexOfItem(id: "call-j4"))
        let pastCommandsY = doc.layoutEngine.entries[j4Idx].yOffset + doc.layoutEngine.entries[j4Idx].height + 80
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: pastCommandsY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.following.mode == .userScrolledUp)
        let laterBefore = try #require(Self.foldScreenY("later", doc, scrollView))

        try await Task.sleep(nanoseconds: 100_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "answer", "later"])
        #expect(!doc.folding.isHoldingCommandSection(Self.foldSectionID))
        let laterAfter = try #require(Self.foldScreenY("later", doc, scrollView))
        #expect(abs(laterAfter - laterBefore) <= 0.5)
    }

    @Test @MainActor func coalescingProjectionCatchUpFoldsFreshSectionAndHoldsDisplayedOne() throws {
        let (window, scrollView, doc) = Self.foldDoc()
        defer { window.contentView = nil }

        // A fresh over-limit section arriving in a single catch-up batch folds immediately.
        doc.coalescingProjection {
            for item in Self.foldStretch((1...4).map { Self.foldJob("j\($0)") }, tail: [Self.foldAnswer()]) {
                doc.upsertItem(item, reveal: false)
            }
        }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "answer"])
        #expect(!doc.folding.isHoldingCommandSection(Self.foldSectionID))

        // Settling a previously displayed 4th command inside a batch above visible answer holds.
        doc.setItems(
            Self.foldStretch(
                (1...3).map { Self.foldJob("j\($0)") },
                tail: [Self.foldJob("j4", running: true), Self.foldAnswer()]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let before = try #require(Self.foldScreenY("answer", doc, scrollView))
        doc.coalescingProjection {
            doc.upsertItem(Self.foldJob("j4"), reveal: false)
        }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingCommandSection(Self.foldSectionID))
        #expect(doc.items.map(\.id) == Self.foldListedIDs + [Self.foldDigestID, "answer"])
        #expect(try #require(Self.foldScreenY("answer", doc, scrollView)) >= before - 0.5)
    }

    @Test @MainActor func sectioningWithMoreThanThreeAlreadySettledCommandsHoldsListAboveAnswer() throws {
        let (window, _, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        // Only 2 tool chunks (`r0`, `r1`) so the stretch is not yet sectioned despite 4 settled commands.
        let initial = [
            Self.foldRead("r0"),
            Self.foldJob("j1"), Self.foldJob("j2"), Self.foldJob("j3"), Self.foldJob("j4"),
            Self.foldRead("r1"),
            Self.foldJob("j5", running: true),
            Self.foldAnswer(),
        ]
        doc.setItems(initial, pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: Self.foldHeadingID) == nil)
        #expect(doc.indexOfItem(id: Self.foldSectionID) == nil)

        // Adding a third tool chunk after j5 triggers sectioning while `j1..j4` are on display
        // above the visible answer: the section stays listed instead of folding them away.
        doc.coalescingProjection {
            doc.upsertItem(Self.foldJob("j5"), reveal: false)
            doc.upsertItem(Self.foldRead("r2"), insertAt: initial.count - 1, reveal: false)
        }
        doc.layoutSubtreeIfNeeded()
        #expect(doc.folding.isHoldingCommandSection(Self.foldSectionID))
        #expect(doc.indexOfItem(id: Self.foldHeadingID) != nil)
        #expect(doc.indexOfItem(id: "call-j1") != nil)
        #expect(doc.indexOfItem(id: "call-j5") != nil)
    }

    @Test @MainActor func togglingGroupToolsOnFoldsOverLimitCommandsImmediately() throws {
        let (window, _, doc) = Self.foldDoc()
        defer { window.contentView = nil }
        doc.foldsFinishedWork = false
        doc.groupTools = false
        doc.setItems(
            Self.foldStretch((1...4).map { Self.foldJob("j\($0)") }, tail: [Self.foldAnswer()]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "call-j1") != nil)

        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID, "answer"])
        #expect(!doc.folding.isHoldingCommandSection(Self.foldSectionID))
    }
}
