import AppKit
import Foundation
import Testing
@testable import Ghostty

/// A long `Commands` section folds into its heading, so a turn's finished commands cost one
/// line; the heading itself is a header line like the rows under it.
extension PCodeTranscriptTests {
    private static func foldRead(_ id: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "read_file", detail: "\(id).swift", failed: false,
                elapsedSeconds: 0.2, command: ""), isExpanded: false),
            spacingAfter: 5)
    }

    private static func foldJob(
        _ id: String, exit: Int = 0, running: Bool = false, isExpanded: Bool = false
    ) -> PCodeTranscriptItem {
        let outcome = running ? "still running" : "exit \(exit)"
        return PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "shell", detail: "make \(id) → \(id) · \(outcome)",
                failed: false, elapsedSeconds: running ? nil : 63, command: "make \(id)",
                output: running ? "" : "built\n[\(id) · \(outcome) · 1m03s]", isRunning: running,
                startedAt: running ? Date(timeIntervalSinceNow: -30) : nil, isBackgroundJob: true,
                exitCode: running ? nil : exit, purpose: "Run \(id)", jobID: id), isExpanded: isExpanded),
            spacingAfter: 5)
    }

    private static func foldAgent(_ id: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "delegate_task", detail: "worker · Review \(id) → Completed",
                failed: false, elapsedSeconds: 144, command: "", output: "Looks good."), isExpanded: false),
            spacingAfter: 5)
    }

    /// Reads split by `jobs`, so the stretch is sectioned; `tail` follows the last read.
    private static func foldStretch(
        _ jobs: [PCodeTranscriptItem], tail: [PCodeTranscriptItem] = []
    ) -> [PCodeTranscriptItem] {
        var raw = [foldRead("r0")]
        for (n, job) in jobs.enumerated() {
            raw.append(job)
            raw.append(foldRead("r\(n + 1)"))
        }
        return raw + tail
    }

    private static func foldProject(
        _ raw: [PCodeTranscriptItem], expanded: Set<String> = [], heldOpenIDs: Set<String> = []
    ) -> PCodeToolGrouper.Projection {
        PCodeToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: expanded, absorbPulses: [:],
            heldOpenIDs: heldOpenIDs)
    }

    private static let foldSectionID = PCodeToolGrouper.commandSectionIDPrefix + "call-r0"
    private static let foldDigestID = PCodeToolGrouper.digestIDPrefix + "call-r0"

    @Test func aCommandsSectionListsUpToItsLimitThenFoldsIntoItsHeading() throws {
        let limit = PCodeToolGrouper.sectionListLimit
        let listed = Self.foldProject(Self.foldStretch((1...limit).map { Self.foldJob("j\($0)") })).items
        #expect(listed.map(\.id) == ["section-commands-call-r0"] + (1...limit).map { "call-j\($0)" } + [Self.foldDigestID])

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
        #expect(PCodeToolGroupCardView.glyphStatus(for: section) == .none)
        // Find and reveal reach every folded command through the row.
        #expect(projection.groupIDByRawItemID["call-j1"] == Self.foldSectionID)
    }

    @Test func aFoldedCommandsSectionOpensToItsRowsAndKeepsAnOpenCommandListed() {
        let jobs = (1...4).map { Self.foldJob("j\($0)") }
        let opened = Self.foldProject(Self.foldStretch(jobs), expanded: [Self.foldSectionID])
        #expect(opened.items.map(\.id) == [Self.foldSectionID, "call-j1", "call-j2", "call-j3", "call-j4", Self.foldDigestID])
        #expect(opened.items[1...4].allSatisfy { $0.depth == 1 })
        #expect(opened.groupIDByRawItemID["call-j1"] == nil)

        // A command the reader has open keeps the list rather than shutting under them.
        var reading = jobs
        reading[1] = Self.foldJob("j2", isExpanded: true)
        #expect(Self.foldProject(Self.foldStretch(reading)).items.map(\.id)
            == ["section-commands-call-r0", "call-j1", "call-j2", "call-j3", "call-j4", Self.foldDigestID])
    }

    @Test func aHeldCommandWaitsInTheTailAndSubAgentsAreAlwaysListed() {
        let jobs = (1...4).map { Self.foldJob("j\($0)") }
        // Held: three are listed and the fourth keeps its place below the rollup.
        let held = Self.foldProject(Self.foldStretch(jobs), heldOpenIDs: ["call-j4"]).items
        #expect(held.map(\.id) == ["section-commands-call-r0", "call-j1", "call-j2", "call-j3", Self.foldDigestID, "call-j4"])

        // Sub-agents stay listed however many there are, a gap below the folded commands.
        var raw = Self.foldStretch(jobs)
        for n in 1...5 {
            raw.append(Self.foldAgent("w\(n)"))
            raw.append(Self.foldRead("s\(n)"))
        }
        let items = Self.foldProject(raw).items
        #expect(items.map(\.id) == [Self.foldSectionID, "section-agents-call-r0"]
            + (1...5).map { "call-w\($0)" } + [Self.foldDigestID])
        #expect(items[0].spacingAfter == PCodeToolGrouper.sectionGap)
    }

    @Test @MainActor func aHeadingIsAHeaderLineOnTheRowsTextColumn() throws {
        let theme = PCodeTranscriptTheme.make(background: .white, foreground: .black)
        let snap = PCodeTypography.shared.snapshot
        let text = "Commands · 2 completed · 1 failed"
        let heading = PCodeNoteRowView.attributedText(for: text, tone: .commandHeading, typography: snap, theme: theme)
        #expect(heading.string == text)
        // The title is set apart from its counts by weight, in the rows' own font.
        let titleFont = try #require(heading.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let countFont = try #require(heading.attribute(.font, at: heading.length - 1, effectiveRange: nil) as? NSFont)
        #expect(titleFont == PCodeToolRowHeader.labelFont(snap, weight: .medium))
        #expect(countFont == PCodeToolRowHeader.labelFont(snap))

        // The folded row draws the very same line.
        let section = PCodeToolGroupPayload(
            entries: [("j1", 0), ("j2", 0), ("j3", 2)].map { id, exit in
                guard case .tool(let call, _) = Self.foldJob(id, exit: exit).payload else { fatalError() }
                return PCodeToolGroupEntry(id: "call-\(id)", content: .tool(call), depth: 0)
            },
            isExpanded: false, isCommandSection: true)
        #expect(PCodeToolGroupCardView.attributedText(for: section, typography: snap, theme: theme) == heading)

        // And at the same place: as tall as a row, its text where a hung row's text starts.
        let note = PCodeNoteRowView(frame: .zero)
        let noteHeight = note.configure(
            attributedText: heading, width: 600, selectedRange: nil, tone: .commandHeading, typography: snap)
        let group = PCodeToolGroupCardView(frame: .zero)
        let groupHeight = group.configure(
            payload: section, attributedText: heading, width: 600 + PCodeToolRowHeader.hang,
            lineHeight: PCodeToolGroupCardView.lineHeight(snap), theme: theme, selectedRange: nil,
            typography: snap, onToggle: {})
        #expect(noteHeight == groupHeight)
        let groupText = try #require(group.primaryTextView).frame
        #expect(note.textView.frame.minX == groupText.minX - PCodeToolRowHeader.hang)
        #expect(note.textView.frame.minY == groupText.minY)
    }

    @Test @MainActor func aCommandSettlingIntoAFoldedSectionWaitsWhileAnswerTextIsOnScreen() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = true
        doc.demoteNotes = false
        doc.minimumRunningLookSeconds = 0
        doc.minimumLiveCardSeconds = 0.15
        let answer = PCodeTranscriptItem(
            id: "answer", payload: .prose(markdown: "The build is running.", referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
        doc.setItems(
            Self.foldStretch((1...3).map { Self.foldJob("j\($0)") }, tail: [Self.foldJob("j4", running: true), answer]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        func screenY(_ id: String) -> CGFloat? {
            guard let idx = doc.indexOfItem(id: id), doc.layoutEngine.entries.indices.contains(idx) else { return nil }
            return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
        }
        #expect(doc.items.map(\.id).suffix(3) == [Self.foldDigestID, "call-j4", "answer"])
        let before = try #require(screenY("answer"))

        // Filing the fourth command would fold four rows into one above the answer.
        doc.upsertItem(Self.foldJob("j4"), reveal: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id).suffix(3) == [Self.foldDigestID, "call-j4", "answer"])
        #expect(try #require(screenY("answer")) >= before - 0.5)
        // It keeps waiting for as long as the answer is in view.
        try await Task.sleep(nanoseconds: 400_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.indexOfItem(id: "section-commands-call-r0") != nil)
        #expect(try #require(screenY("answer")) >= before - 0.5)
    }

    @Test @MainActor func aCommandSettlingAtTheTailFoldsItsSectionAtOnce() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = true
        doc.demoteNotes = false
        doc.minimumRunningLookSeconds = 0
        doc.minimumLiveCardSeconds = 0.15
        doc.setItems(
            Self.foldStretch((1...3).map { Self.foldJob("j\($0)") }, tail: [Self.foldJob("j4", running: true)]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id).first == "section-commands-call-r0")

        // Nothing is being read below it, so there is nothing to hold still.
        doc.upsertItem(Self.foldJob("j4"), reveal: true)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, Self.foldDigestID])

        // The reader opens it: the commands are back, one level in.
        doc.toggleExpansionForAccessibility(id: Self.foldSectionID)
        doc.layoutSubtreeIfNeeded()
        #expect(doc.items.map(\.id) == [Self.foldSectionID, "call-j1", "call-j2", "call-j3", "call-j4", Self.foldDigestID])
    }
}
