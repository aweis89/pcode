import AppKit
import Foundation
import Testing
@testable import Ghostty

/// A long stretch of work reads as sections (commands, sub-agents, one rollup, whatever is
/// still running) instead of rows alternating with the pills between them.
extension PCodeTranscriptTests {
    private static func sectionRead(_ id: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "read_file", detail: "\(id).swift", failed: false,
                elapsedSeconds: 0.2, command: ""), isExpanded: false),
            spacingAfter: 5)
    }

    private static func sectionJob(
        _ id: String, purpose: String, exit: Int? = 0, running: Bool = false
    ) -> PCodeTranscriptItem {
        let outcome = running ? "still running" : "exit \(exit ?? 0)"
        return PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "shell", detail: "make \(id) → \(id) · \(outcome)",
                failed: false, elapsedSeconds: running ? nil : 63, command: "make \(id)",
                output: running ? "" : "built\n[\(id) · \(outcome) · 1m03s]", isRunning: running,
                startedAt: running ? Date(timeIntervalSinceNow: -30) : nil, isBackgroundJob: true,
                exitCode: running ? nil : exit, purpose: purpose, jobID: id), isExpanded: false),
            spacingAfter: 5)
    }

    private static func sectionAgent(_ id: String, task: String, running: Bool = false) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: abs(id.hashValue % 100_000), name: "delegate_task",
                detail: "worker · \(task)\(running ? "" : " → Completed")", failed: false,
                elapsedSeconds: running ? nil : 144, command: "", output: running ? "" : "Looks good.",
                isRunning: running, startedAt: running ? Date(timeIntervalSinceNow: -30) : nil), isExpanded: false),
            spacingAfter: 5)
    }

    private static func sectionProse(_ id: String, _ text: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10)
    }

    /// Four runs of reads split by two settled jobs and a sub-agent, then `tail`.
    private static func stripedStretch(tail: [PCodeTranscriptItem] = []) -> [PCodeTranscriptItem] {
        [
            sectionRead("a1"), sectionRead("a2"),
            sectionJob("j1", purpose: "Build the app"),
            sectionRead("b1"), sectionRead("b2"),
            sectionJob("j2", purpose: "Run the suite", exit: 2),
            sectionRead("c1"), sectionRead("c2"),
            sectionAgent("w1", task: "Review the change"),
            sectionRead("d1"), sectionRead("d2"),
        ] + tail
    }

    private static func sectioned(
        _ raw: [PCodeTranscriptItem],
        expanded: Set<String> = [],
        heldOpenIDs: Set<String> = []
    ) -> PCodeToolGrouper.Projection {
        PCodeToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: expanded, absorbPulses: [:],
            heldOpenIDs: heldOpenIDs)
    }

    private static let sectionDigestID = PCodeToolGrouper.digestIDPrefix + "call-a1"

    private static func noteText(_ item: PCodeTranscriptItem) -> String? {
        if case .note(let text, _) = item.payload { return text }
        return nil
    }

    @Test func aStripedStretchBecomesSectionsOneRollupAndARunningTail() throws {
        let running = Self.sectionJob("j3", purpose: "Watch CI", running: true)
        let projection = Self.sectioned(Self.stripedStretch(tail: [running]))
        let items = projection.items
        #expect(items.map(\.id) == [
            "section-commands-call-a1", "call-j1", "call-j2",
            "section-agents-call-a1", "call-w1",
            Self.sectionDigestID,
            "call-j3",
        ])
        #expect(items.allSatisfy { $0.depth == 0 })
        #expect(Self.noteText(items[0]) == "Commands  ·  1 completed  ·  1 failed")
        #expect(Self.noteText(items[3]) == "Sub-agents  ·  1 completed")

        guard case .toolGroup(let digest) = items[5].payload else {
            Issue.record("the rollup is a tool group")
            return
        }
        #expect(digest.isDigest && digest.isWorkGroup && !digest.isExpanded)
        #expect(digest.plainSummaryText == "8 reads")
        // Its timeline keeps the order the stretch happened in, commands and sub-agent included.
        #expect(digest.workSteps.map(\.id) == [
            "tool-group-call-a1", "call-j1", "tool-group-call-b1", "call-j2",
            "tool-group-call-c1", "call-w1", "tool-group-call-d1",
        ])
        // Every folded read is found through the rollup; listed rows are their own rows.
        #expect(projection.groupIDByRawItemID["call-c2"] == Self.sectionDigestID)
        #expect(projection.groupIDByRawItemID["call-j1"] == nil)
        #expect(projection.groupIDByRawItemID["call-w1"] == nil)
    }

    @Test func aShortStretchKeepsItsRowsInOrder() {
        // Two pills around one job read fine as they are: headings would only add height.
        let raw = [
            Self.sectionRead("a1"), Self.sectionRead("a2"),
            Self.sectionJob("j1", purpose: "Build the app"),
            Self.sectionRead("b1"), Self.sectionRead("b2"),
        ]
        #expect(Self.sectioned(raw).items.map(\.id) == ["tool-group-call-a1", "call-j1", "tool-group-call-b1"])
    }

    @Test func proseEndsAStretchSoRowsNeverCrossIt() {
        let later = [
            Self.sectionRead("e1"), Self.sectionRead("e2"),
            Self.sectionJob("j9", purpose: "Deploy"),
        ]
        let raw = Self.stripedStretch() + [Self.sectionProse("answer", "Done.")] + later
        let ids = Self.sectioned(raw).items.map(\.id)
        let answer = ids.firstIndex(of: "answer")!
        #expect(ids[..<answer].last == Self.sectionDigestID)
        // What follows the answer is its own (short) stretch, left in order.
        #expect(Array(ids[(answer + 1)...]) == ["tool-group-call-e1", "call-j9"])
    }

    @Test func expandingTheRollupShowsTheStretchInOrderWithMarkers() {
        let running = Self.sectionJob("j3", purpose: "Watch CI", running: true)
        let items = Self.sectioned(Self.stripedStretch(tail: [running]), expanded: [Self.sectionDigestID]).items
        #expect(items.map(\.id) == [
            "section-commands-call-a1", "call-j1", "call-j2",
            "section-agents-call-a1", "call-w1",
            Self.sectionDigestID,
            "tool-group-call-a1", "marker-call-j1", "tool-group-call-b1", "marker-call-j2",
            "tool-group-call-c1", "marker-call-w1", "tool-group-call-d1",
            "call-j3",
        ])
        let timeline = items[6..<13]
        #expect(timeline.allSatisfy { $0.depth == 1 })
        #expect(items.last?.depth == 0)
        #expect(items.first { $0.id == "marker-call-j1" }.flatMap(Self.noteText) == "$ Build the app")
        #expect(items.first { $0.id == "marker-call-j2" }.flatMap(Self.noteText) == "$ Run the suite → exit 2")
        #expect(items.first { $0.id == "marker-call-w1" }.flatMap(Self.noteText) == "Sub-agent · Review the change")

        // A pill opened inside the timeline shows its calls one level deeper.
        let opened = Self.sectioned(
            Self.stripedStretch(), expanded: [Self.sectionDigestID, "tool-group-call-b1"]).items
        let pill = opened.firstIndex { $0.id == "tool-group-call-b1" }!
        #expect(opened[(pill + 1)...(pill + 2)].map(\.id) == ["call-b1", "call-b2"])
        #expect(opened[(pill + 1)...(pill + 2)].allSatisfy { $0.depth == 2 })
    }

    @Test func aRowFilesIntoItsSectionWhenItSettlesWithoutChangingTheRowCount() {
        let running = Self.sectioned(
            Self.stripedStretch(tail: [Self.sectionJob("j3", purpose: "Watch CI", running: true)])).items
        let settled = Self.sectioned(
            Self.stripedStretch(tail: [Self.sectionJob("j3", purpose: "Watch CI")])).items
        #expect(running.last?.id == "call-j3")
        #expect(settled.map(\.id) == [
            "section-commands-call-a1", "call-j1", "call-j2", "call-j3",
            "section-agents-call-a1", "call-w1",
            Self.sectionDigestID,
        ])
        #expect(running.count == settled.count)
        #expect(Self.noteText(settled[0]) == "Commands  ·  2 completed  ·  1 failed")

        // A running sub-agent waits below too, and a call held in its running look stays out
        // of the rollup until it folds.
        let live = Self.stripedStretch(tail: [
            Self.sectionAgent("w2", task: "Check the docs", running: true), Self.sectionRead("e1"),
        ])
        let held = Self.sectioned(live, heldOpenIDs: ["call-e1"]).items
        #expect(held.suffix(3).map(\.id) == [Self.sectionDigestID, "call-w2", "call-e1"])
    }

    @Test @MainActor func listedRowsReportHowTheyEndedAndKeepQuietMetadataUntilHovered() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        func call(_ item: PCodeTranscriptItem) -> PCodePeekToolCall {
            guard case .tool(let call, _) = item.payload else { fatalError("not a tool row") }
            return call
        }
        let passed = call(Self.sectionJob("j1", purpose: "Build the app"))
        let failed = call(Self.sectionJob("j2", purpose: "Run the suite", exit: 2))
        let running = call(Self.sectionJob("j3", purpose: "Watch CI", running: true))
        #expect(PCodeToolCardView.glyphStatus(for: passed) == .succeeded)
        #expect(PCodeToolCardView.glyphStatus(for: failed) == .failed)
        #expect(PCodeToolCardView.glyphStatus(for: running) == .running)

        // The exit code leaves the text for the trailing slot, where failed rows line up.
        let text = PCodeToolCardView.attributedText(for: failed, isExpanded: false, typography: snap, theme: theme)
        #expect(text.string == "$ Run the suite")
        #expect(PCodeToolCardView.restingMetaText(for: failed, isExpanded: false) == "exit 2")
        #expect(PCodeToolCardView.trailingMetaText(for: failed, isExpanded: false) == "j2 · 1 line · exit 2")
        // A clean exit shows nothing at rest; a running job shows the id it is waited on by.
        #expect(PCodeToolCardView.restingMetaText(for: passed, isExpanded: false) == nil)
        #expect(PCodeToolCardView.restingMetaText(for: running, isExpanded: false) == "j3")

        let card = PCodeToolCardView(frame: .zero)
        func configure(_ call: PCodePeekToolCall) {
            _ = card.configure(
                call: call, isExpanded: false,
                attributedText: PCodeToolCardView.attributedText(
                    for: call, isExpanded: false, typography: snap, theme: theme),
                width: 640, theme: theme, selectedRange: nil, onToggle: {})
        }
        configure(failed)
        #expect(card.metaLabel.stringValue == "exit 2")
        let restingMaxX = card.metaLabel.frame.maxX
        let textWidth = try #require(card.primaryTextView).frame.width
        card.setHovered(true)
        #expect(card.metaLabel.stringValue == "j2 · 1 line · exit 2")
        // The slot was already that wide, so hovering moves neither the text nor the clock.
        #expect(card.metaLabel.frame.maxX == restingMaxX)
        #expect(card.primaryTextView?.frame.width == textWidth)
        card.setHovered(false)
        #expect(card.metaLabel.stringValue == "exit 2")

        configure(passed)
        #expect(card.metaLabel.isHidden)
        card.setHovered(true)
        #expect(!card.metaLabel.isHidden && card.metaLabel.stringValue == "j1 · 1 line")
    }

    @Test @MainActor func aJobSettlingIntoItsSectionNeverMovesTheAnswerBelow() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.groupTools = true
        doc.demoteNotes = false
        doc.minimumLiveCardSeconds = 0
        doc.minimumRunningLookSeconds = 0
        doc.setItems(
            Self.stripedStretch(tail: [
                Self.sectionJob("j3", purpose: "Watch CI", running: true),
                Self.sectionProse("answer", "The build is running; I'll report back."),
            ]),
            pinToBottom: true)
        func screenY(_ id: String) -> CGFloat? {
            guard let idx = doc.indexOfItem(id: id) else { return nil }
            return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
        }
        #expect(doc.items.map(\.id).suffix(3) == [Self.sectionDigestID, "call-j3", "answer"])
        let before = try #require(screenY("answer"))
        let total = doc.layoutEngine.totalHeight

        doc.upsertItem(Self.sectionJob("j3", purpose: "Watch CI"), reveal: true)

        // The row left the tail for the Commands section; the stretch is as tall as it was.
        #expect(doc.items.map(\.id).suffix(2) == [Self.sectionDigestID, "answer"])
        #expect(doc.items.map(\.id).prefix(4) == ["section-commands-call-a1", "call-j1", "call-j2", "call-j3"])
        let after = try #require(screenY("answer"))
        #expect(after >= before - 0.5)
        #expect(abs(doc.layoutEngine.totalHeight - total) < 0.5)
    }
}
