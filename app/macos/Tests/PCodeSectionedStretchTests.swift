import AppKit
import Foundation
import Testing
@testable import Pcode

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

    @Test func searchIsOptInAndOpensOnlyMatchingBranchesOfTheDigest() {
        let search = PCodeTranscriptItem(id: "search", payload: .tool(PCodePeekToolCall(
            id: 123, name: "grep", detail: "pattern", failed: false, elapsedSeconds: 0.1, command: ""),
            isExpanded: false))
        let raw = Self.stripedStretch(tail: [search])
        func visible(_ automatic: Set<PCodeAutoExpand>) -> [String] {
            PCodeToolGrouper.project(
                rawItems: raw, groupTools: true, expandedGroupIDs: [], absorbPulses: [:],
                expansion: .init(automatic: automatic)).items.map(\.id)
        }
        #expect(!visible([.edits]).contains("search"))
        let expanded = visible([.search])
        #expect(expanded.contains("search"))
        #expect(!expanded.contains("call-a1"))
    }

    @Test func editsGetTheirOwnSectionWithoutOpeningTheDigest() {
        let diff = PCodeDiffPayload(callID: "edit", path: "test.swift", operation: "edit", patch: "+line",
                                    added: 1, removed: 0, isPreview: false, truncated: false, depth: 0)
        var raw = Self.stripedStretch()
        raw.insert(PCodeTranscriptItem(id: "edit", payload: .diff(diff, isExpanded: false)), at: 1)
        func project(_ collapsed: Set<String>) -> PCodeToolGrouper.Projection {
            PCodeToolGrouper.project(
                rawItems: raw, groupTools: true, expandedGroupIDs: [], absorbPulses: [:],
                expansion: .init(automatic: [.edits], collapsed: collapsed))
        }
        let section = "section-edits-call-a1"
        let open = project([])
        #expect(open.items.suffix(3).map(\.id) == [section, "edit", Self.sectionDigestID])
        #expect(open.items.filter { $0.id == "edit" }.count == 1)
        guard case .toolGroup(let digest) = open.items.last?.payload else {
            Issue.record("Missing digest")
            return
        }
        #expect(!digest.isExpanded)
        #expect(!digest.entries.contains { $0.id == "edit" })
        let closed = project([section])
        #expect(!closed.items.contains { $0.id == "edit" })
        #expect(closed.groupIDByRawItemID["edit"] == section)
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
        #expect(Self.noteText(items[0]) == "Commands · 1 completed · 1 failed")
        #expect(Self.noteText(items[3]) == "Sub-agents · 1 completed")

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
        #expect(Self.noteText(settled[0]) == "Commands · 2 completed · 1 failed")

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
        doc.foldsFinishedWork = false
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

    @Test @MainActor func aStreamingOrExpandedJobSettlingIntoItsSectionNeverMovesVisibleAnswerUpward() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 300)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.minimumLiveCardSeconds = 0
        doc.minimumRunningLookSeconds = 0

        func screenY(_ id: String) -> CGFloat? {
            guard let idx = doc.indexOfItem(id: id), doc.layoutEngine.entries.indices.contains(idx) else { return nil }
            return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
        }

        // Case 1: streaming 2-line background job settling into Commands while pinned to bottom.
        let streaming = PCodeTranscriptItem(
            id: "call-j3",
            payload: .tool(PCodePeekToolCall(
                id: 303, name: "shell", detail: "make ci → j3 · still running", failed: false,
                elapsedSeconds: nil, command: "make ci", output: "direnv: loading ~/.envrc\nCompiling target",
                isRunning: true, startedAt: Date(timeIntervalSinceNow: -20), isBackgroundJob: true,
                exitCode: nil, purpose: "Watch CI", streamsOutput: true, jobID: "j3"), isExpanded: false),
            spacingAfter: 5)
        doc.setItems(
            Self.stripedStretch(tail: [
                streaming,
                Self.sectionProse("answer", "The build is running; I'll report back."),
            ]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let streamingIdx = try #require(doc.indexOfItem(id: "call-j3"))
        #expect(doc.layoutEngine.entries[streamingIdx].height > PCodeToolRowHeader.height + 4)
        let beforeStreaming = try #require(screenY("answer"))

        doc.upsertItem(Self.sectionJob("j3", purpose: "Watch CI"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(screenY("answer")) >= beforeStreaming - 0.5)

        // Case 2: expanded job (tall) settling while Commands is scrolled above the viewport.
        var expandedTail: [PCodeTranscriptItem] = []
        for n in 0..<8 {
            expandedTail.append(Self.sectionJob("extra\(n)", purpose: "Extra step \(n)"))
        }
        let expandedRunning = PCodeTranscriptItem(
            id: "call-j9",
            payload: .tool(PCodePeekToolCall(
                id: 909, name: "shell", detail: "make long → j9 · still running", failed: false,
                elapsedSeconds: nil, command: "make long",
                output: (1...12).map { "line \($0)" }.joined(separator: "\n"),
                isRunning: true, startedAt: Date(timeIntervalSinceNow: -20), isBackgroundJob: true,
                exitCode: nil, purpose: "Long build", streamsOutput: true, jobID: "j9"), isExpanded: true),
            spacingAfter: 5)
        doc.setItems(
            Self.stripedStretch(tail: expandedTail + [
                expandedRunning,
                Self.sectionProse("answer2", "Still watching the long build.\n\nMore prose below."),
            ]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let beforeExpanded = try #require(screenY("answer2"))

        let expandedSettled = PCodeTranscriptItem(
            id: "call-j9",
            payload: .tool(PCodePeekToolCall(
                id: 909, name: "shell", detail: "make long → j9 · exit 0", failed: false,
                elapsedSeconds: 45, command: "make long",
                output: (1...12).map { "line \($0)" }.joined(separator: "\n"),
                isRunning: false, startedAt: nil, isBackgroundJob: true,
                exitCode: 0, purpose: "Long build", streamsOutput: false, jobID: "j9"), isExpanded: true),
            spacingAfter: 5)
        doc.upsertItem(expandedSettled, reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(screenY("answer2")) >= beforeExpanded - 0.5)

        // Case 3: user scrolled up with digest at the top of the viewport, running j3 below it,
        // and answer below j3; settling j3 above digest must not pull answer upward.
        doc.setItems(
            Self.stripedStretch(tail: expandedTail + [
                Self.sectionJob("j10", purpose: "Scrolled-up job", running: true),
                Self.sectionProse("answer3", "Answer below the scrolled-up job.\n\nLine 2.\n\nLine 3."),
                Self.sectionProse("answer4", "More text below so the user can scroll up cleanly.\n\nA.\n\nB.\n\nC."),
            ]),
            pinToBottom: true)
        doc.layoutSubtreeIfNeeded()
        let digestIdx = try #require(doc.indexOfItem(id: Self.sectionDigestID))
        let digestY = doc.layoutEngine.entries[digestIdx].yOffset
        doc.unpinFromBottom()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: digestY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)
        let beforeScrolledUp = try #require(screenY("answer3"))

        doc.upsertItem(Self.sectionJob("j10", purpose: "Scrolled-up job"), reveal: false)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(screenY("answer3")) >= beforeScrolledUp - 0.5)
    }

    @Test func transientLiveToolsNeverSplitChunksOrSectionWithoutListedRows() {
        // Case 1: with demoteNotes, a held-open regular tool between a step and a note must not
        // split chunks to 3 and later un-section back to 2 when it settles.
        let narration = PCodeTranscriptItem(
            id: "note-1",
            payload: .prose(markdown: "Checking the next file.", referenceDefinitions: "", copyMarkdown: nil),
            spacingAfter: 10)
        let rawWithNote = [
            Self.sectionRead("a1"), Self.sectionRead("a2"),
            Self.sectionJob("j1", purpose: "Build"),
            Self.sectionRead("b1"),
            Self.sectionRead("r1"),
            narration,
            Self.sectionRead("c1"),
        ]
        let whileHeld = PCodeToolGrouper.project(
            rawItems: rawWithNote, groupTools: true, expandedGroupIDs: [], absorbPulses: [:],
            heldOpenIDs: ["call-r1"], demoteNotes: true).items
        let afterSettled = PCodeToolGrouper.project(
            rawItems: rawWithNote, groupTools: true, expandedGroupIDs: [], absorbPulses: [:],
            heldOpenIDs: [], demoteNotes: true).items
        #expect(!whileHeld.contains { $0.id.hasPrefix(PCodeToolGrouper.digestIDPrefix) })
        #expect(!afterSettled.contains { $0.id.hasPrefix(PCodeToolGrouper.digestIDPrefix) })

        // Case 2: workflow parents with zero background jobs and zero sub-agents never section.
        func runningWorkflow(_ id: String) -> PCodeTranscriptItem {
            PCodeTranscriptItem(
                id: "call-\(id)",
                payload: .tool(PCodePeekToolCall(
                    id: abs(id.hashValue % 100_000), name: "run_workflow", detail: id, failed: false,
                    elapsedSeconds: nil, command: "", isRunning: true, startedAt: Date()), isExpanded: false),
                spacingAfter: 5)
        }
        let noListedRaw = [
            Self.sectionRead("a1"), Self.sectionRead("a2"),
            runningWorkflow("wf1"),
            Self.sectionRead("b1"), Self.sectionRead("b2"),
            runningWorkflow("wf2"),
            Self.sectionRead("c1"), Self.sectionRead("c2"),
        ]
        let noListed = Self.sectioned(noListedRaw).items
        #expect(!noListed.contains { $0.id.hasPrefix(PCodeToolGrouper.digestIDPrefix) })
    }

    @Test func narrationOnlyStretchWithJobsDoesNotSectionIntoZeroTools() {
        let raw = [
            Self.sectionProse("n1", "First note."),
            Self.sectionJob("j1", purpose: "Build"),
            Self.sectionProse("n2", "Second note."),
            Self.sectionJob("j2", purpose: "Test"),
            Self.sectionProse("n3", "Third note."),
            Self.sectionJob("j3", purpose: "Lint"),
        ]
        let projected = PCodeToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: [], absorbPulses: [:],
            heldOpenIDs: [], demoteNotes: true).items
        #expect(!projected.contains { $0.id.hasPrefix(PCodeToolGrouper.digestIDPrefix) })
        // Defensive: even if constructed directly, a notes-only payload never says "0 tools".
        let notesOnly = PCodeToolGroupPayload(entries: [], isExpanded: false, noteCount: 3)
        #expect(notesOnly.plainSummaryText == "3 notes")
    }

    @Test func anchorStaysStableWhenLeadingRowStartsLiveAndSettles() {
        // Stretch starts with a held-open read before three settled chunks split by jobs.
        let raw = [
            Self.sectionRead("lead"),
            Self.sectionJob("j0", purpose: "Prep"),
        ] + Self.stripedStretch()
        let before = Self.sectioned(raw, heldOpenIDs: ["call-lead"]).items
        let digestID = PCodeToolGrouper.digestIDPrefix + "call-lead"
        #expect(before.contains { $0.id == digestID })

        let expandedWhileLive = Self.sectioned(raw, expanded: [digestID], heldOpenIDs: ["call-lead"]).items
        let expandedAfterSettle = Self.sectioned(raw, expanded: [digestID], heldOpenIDs: []).items
        #expect(expandedWhileLive.contains { $0.id == digestID })
        #expect(expandedAfterSettle.contains { $0.id == digestID })
        if case .toolGroup(let payload) = expandedAfterSettle.first(where: { $0.id == digestID })?.payload {
            #expect(payload.isExpanded)
        } else {
            Issue.record("Expected expanded digest to keep its ID and stay expanded after leading row settled")
        }
    }

    @Test func liftedHeldOpenRowInsideExpandedInnerGroupIsNotDoubleCountedInDigest() {
        let raw = [
            Self.sectionRead("a1"), Self.sectionRead("a2"),
            Self.sectionJob("j1", purpose: "Build"),
            Self.sectionRead("b1"), Self.sectionRead("b2"), Self.sectionRead("b3"),
            Self.sectionJob("j2", purpose: "Test"),
            Self.sectionRead("c1"), Self.sectionRead("c2"),
        ]
        let projected = Self.sectioned(raw, expanded: ["tool-group-call-b1"], heldOpenIDs: ["call-b3"]).items
        #expect(projected.last?.id == "call-b3")
        guard case .toolGroup(let digest) = projected.first(where: { $0.id == Self.sectionDigestID })?.payload else {
            Issue.record("Expected collapsed digest")
            return
        }
        #expect(!digest.entries.contains { $0.id == "call-b3" })
        #expect(digest.totalCount == 6)
        #expect(digest.plainSummaryText == "6 reads")
    }

    @Test @MainActor func offscreenHeldOpenRowDoesNotTriggerSectioningAboveVisibleAnswer() async throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 220)
        let window = NSWindow(contentRect: scrollView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.minimumRunningLookSeconds = 0
        doc.minimumLiveCardSeconds = 0.15
        let reducer = PCodeTranscriptEventReducer(documentView: doc)

        for n in 0..<6 {
            reducer.apply(.turnStarted(prompt: "Old \(n)", isSide: false, runID: "old-\(n)"), reveal: false)
            reducer.apply(.message(markdown: "Old answer \(n)."), reveal: false)
            reducer.apply(.turnEnded(status: .complete), reveal: false)
        }

        reducer.apply(.turnStarted(prompt: "Work", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.toolStarted(callID: "a1", parentCallID: "", name: "read_file", detail: "a1.swift", command: "", purpose: ""), reveal: true)
        reducer.apply(.toolSummary(callID: "a1", parentCallID: "", name: "read_file", detail: "a1.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "1\n2\n3\n4", isBackgroundJob: false), reveal: true)
        // Expand `call-a1` so it stays held open while the rest of the stretch arrives.
        doc.toggleExpansionForAccessibility(id: "call-a1")

        reducer.apply(.toolStarted(callID: "j1", parentCallID: "", name: "shell", detail: "make 1", command: "make 1", purpose: "Build 1"), reveal: false)
        reducer.apply(.toolSummary(callID: "j1", parentCallID: "", name: "shell", detail: "make 1 → j1 · exit 0", command: "make 1", failed: false, elapsedSeconds: 5, error: "", result: "ok\n[j1 · exit 0 · 5s]", isBackgroundJob: true, exitCode: 0), reveal: false)
        reducer.apply(.toolStarted(callID: "b1", parentCallID: "", name: "read_file", detail: "b1.swift", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolSummary(callID: "b1", parentCallID: "", name: "read_file", detail: "b1.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "b2", parentCallID: "", name: "read_file", detail: "b2.swift", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolSummary(callID: "b2", parentCallID: "", name: "read_file", detail: "b2.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "j2", parentCallID: "", name: "shell", detail: "make 2", command: "make 2", purpose: "Build 2"), reveal: false)
        reducer.apply(.toolSummary(callID: "j2", parentCallID: "", name: "shell", detail: "make 2 → j2 · exit 0", command: "make 2", failed: false, elapsedSeconds: 5, error: "", result: "ok\n[j2 · exit 0 · 5s]", isBackgroundJob: true, exitCode: 0), reveal: false)
        reducer.apply(.toolStarted(callID: "c1", parentCallID: "", name: "read_file", detail: "c1.swift", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolSummary(callID: "c1", parentCallID: "", name: "read_file", detail: "c1.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.toolStarted(callID: "c2", parentCallID: "", name: "read_file", detail: "c2.swift", command: "", purpose: ""), reveal: false)
        reducer.apply(.toolSummary(callID: "c2", parentCallID: "", name: "read_file", detail: "c2.swift", command: "", failed: false, elapsedSeconds: 0.01, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        reducer.apply(.message(markdown: "Here is the final answer."), reveal: false)
        doc.scrollToBottomAndPin()
        doc.layoutSubtreeIfNeeded()

        // Collapse `call-a1` off-screen above the viewport; flushing held-open folds must NOT
        // section the visible rows below it and pull the visible answer upward.
        let bGroupIdx = try #require(doc.indexOfItem(id: "tool-group-call-b1"))
        let bGroupY = doc.layoutEngine.entries[bGroupIdx].yOffset
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: bGroupY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        doc.prepareContent(in: doc.visibleRect)
        doc.toggleExpansionForAccessibility(id: "call-a1")
        doc.layoutSubtreeIfNeeded()

        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        func screenY(_ id: String) -> CGFloat? {
            guard let idx = doc.indexOfItem(id: id) else { return nil }
            return doc.layoutEngine.entries[idx].yOffset - scrollView.contentView.bounds.origin.y
        }
        let beforeY = try #require(screenY(answerID))
        try await Task.sleep(nanoseconds: 350_000_000)
        doc.layoutSubtreeIfNeeded()
        #expect(try #require(screenY(answerID)) >= beforeY - 0.5)
    }

    @Test @MainActor func streamingChunkAndTogglePreserveSectionedSpacing() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.minimumLiveCardSeconds = 0
        doc.minimumRunningLookSeconds = 0

        // Stretch ends with `d2` carrying turn-end spacing (22pt); `j3` starts mid-stretch
        // with raw spacing 5pt and moves to the end of the tail, inheriting 22pt.
        let running = PCodeTranscriptItem(
            id: "call-j3",
            payload: .tool(PCodePeekToolCall(
                id: 303, name: "shell", detail: "make ci → j3 · still running", failed: false,
                elapsedSeconds: nil, command: "make ci", output: "step 1",
                isRunning: true, startedAt: Date(timeIntervalSinceNow: -20), isBackgroundJob: true,
                exitCode: nil, purpose: "Watch CI", streamsOutput: true, jobID: "j3"), isExpanded: true),
            spacingAfter: 5)
        var raw = [
            Self.sectionRead("a1"), Self.sectionRead("a2"),
            Self.sectionJob("j1", purpose: "Build"),
            Self.sectionRead("b1"), Self.sectionRead("b2"),
            running,
            Self.sectionJob("j2", purpose: "Test"),
            Self.sectionRead("c1"), Self.sectionRead("c2"),
        ]
        raw[raw.count - 1] = raw[raw.count - 1].withSpacingAfter(22)
        doc.setItems(raw + [Self.sectionProse("answer", "Waiting on CI.")], pinToBottom: true)
        doc.layoutSubtreeIfNeeded()

        let digestIdxBefore = try #require(doc.indexOfItem(id: Self.sectionDigestID))
        let jobIdxBefore = try #require(doc.indexOfItem(id: "call-j3"))
        #expect(doc.items[digestIdxBefore].spacingAfter == 5)
        #expect(doc.items[jobIdxBefore].spacingAfter == 22)

        // Streaming output chunk updates `j3` in place without clobbering `j3` or `digest` spacing.
        let chunk = PCodeTranscriptItem(
            id: "call-j3",
            payload: .tool(PCodePeekToolCall(
                id: 303, name: "shell", detail: "make ci → j3 · still running", failed: false,
                elapsedSeconds: nil, command: "make ci", output: "step 1\nstep 2",
                isRunning: true, startedAt: Date(timeIntervalSinceNow: -20), isBackgroundJob: true,
                exitCode: nil, purpose: "Watch CI", streamsOutput: true, jobID: "j3"), isExpanded: true),
            spacingAfter: 5)
        doc.upsertItem(chunk, reveal: false)
        let digestIdxAfter = try #require(doc.indexOfItem(id: Self.sectionDigestID))
        let jobIdxAfter = try #require(doc.indexOfItem(id: "call-j3"))
        #expect(doc.items[digestIdxAfter].spacingAfter == 5)
        #expect(doc.items[jobIdxAfter].spacingAfter == 22)

        // Expanding a listed job in Commands whose raw item carried turn-end spacing stays 5pt
        // (both when it ends Commands before the digest and when it stacked flush onto another job).
        let lastJobRaw = Self.sectionJob("j1", purpose: "Build").withSpacingAfter(22)
        doc.setItems(
            [
                Self.sectionRead("a1"), Self.sectionRead("a2"),
                Self.sectionJob("j2", purpose: "Test"),
                Self.sectionRead("b1"), Self.sectionRead("b2"),
                Self.sectionJob("j3", purpose: "Lint"),
                Self.sectionRead("c1"), Self.sectionRead("c2"),
                lastJobRaw,
            ],
            pinToBottom: true)
        doc.toggleExpansionForAccessibility(id: "call-j1")
        let j1Idx = try #require(doc.indexOfItem(id: "call-j1"))
        #expect(doc.items[j1Idx].spacingAfter == 5)

        let stackedTurnEnd = Self.sectionJob("j1", purpose: "Build").withSpacingAfter(22)
        doc.setItems(
            [
                Self.sectionRead("a1"), Self.sectionRead("a2"),
                stackedTurnEnd,
                Self.sectionRead("b1"), Self.sectionRead("b2"),
                Self.sectionJob("j2", purpose: "Test"),
                Self.sectionRead("c1"), Self.sectionRead("c2"),
            ],
            pinToBottom: true)
        let j1StackedIdx = try #require(doc.indexOfItem(id: "call-j1"))
        #expect(doc.items[j1StackedIdx].spacingAfter == 0)
        doc.toggleExpansionForAccessibility(id: "call-j1")
        #expect(doc.items[j1StackedIdx].spacingAfter == 5)
    }

    @Test @MainActor func narrowCollapsedRowKeepsExitCodeWhenFullHoverMetaDoesNotFit() {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let snap = PCodeTypography.shared.snapshot
        let bigOutput = (1...1420).map { "line \($0)" }.joined(separator: "\n")
        let failed = PCodePeekToolCall(
            id: 12, name: "shell", detail: "Run combined suite → j12 · exit 2", failed: false,
            elapsedSeconds: 169, command: "pytest", output: bigOutput, isRunning: false,
            isBackgroundJob: true, exitCode: 2, purpose: "Run combined suite", jobID: "j12")
        let fullMeta = PCodeToolCardView.trailingMetaText(for: failed, isExpanded: false)
        let restingMeta = PCodeToolCardView.restingMetaText(for: failed, isExpanded: false)
        #expect(fullMeta == "j12 · 1420 lines · exit 2")
        #expect(restingMeta == "exit 2")

        let header = PCodeToolRowHeader.self
        let clockWidth = header.durationWidth("2m 49s")
        let fullWidth = header.metaWidth(fullMeta!)
        let restingWidth = header.metaWidth(restingMeta!)
        // Pick a row width where `restingMeta` fits `metaRoom` but `fullMeta` does not.
        let targetMetaRoom = ceil((restingWidth + fullWidth) * 0.5)
        let baseOverhead = header.textX + PCodeToolCardView.minCollapsedTextWidth
            + header.durationGap + clockWidth + header.hugTrailingPad + header.trailingInset
        let narrowWidth = baseOverhead + targetMetaRoom

        let card = PCodeToolCardView(frame: .zero)
        let attr = PCodeToolCardView.attributedText(for: failed, isExpanded: false, typography: snap, theme: theme)
        _ = card.configure(
            call: failed, isExpanded: false, attributedText: attr,
            width: narrowWidth, theme: theme, selectedRange: nil, onToggle: {})
        #expect(!card.metaLabel.isHidden)
        #expect(card.metaLabel.stringValue == "exit 2")
        card.setHovered(true)
        #expect(card.metaLabel.stringValue == "exit 2")

        // Also verify direnv preamble lines are skipped in the live output line.
        let withDirenv = PCodePeekToolCall(
            id: 13, name: "shell", detail: "make test", failed: false, elapsedSeconds: nil,
            command: "make test",
            output: "direnv: loading ~/.envrc\ndirenv: export +GH_TOKEN\nRunning tests...\ndirenv: unloading",
            isRunning: true, startedAt: Date(timeIntervalSinceNow: -5), isBackgroundJob: false)
        #expect(PCodeToolCardView.latestOutputLine(for: withDirenv) == "Running tests...")
    }

    @Test func sectioningWithDemotedNotesAndDelegateHeadings() {
        let raw = [
            Self.sectionRead("a1"), Self.sectionRead("a2"),
            Self.sectionProse("note-a", "Checking the first batch."),
            Self.sectionRead("a3"),
            Self.sectionAgent("w1", task: "First review"),
            Self.sectionAgent("w2", task: "Second review"),
            Self.sectionRead("b1"), Self.sectionRead("b2"),
            Self.sectionJob("j1", purpose: "Verify build"),
            Self.sectionRead("c1"), Self.sectionRead("c2"),
        ]
        let projected = PCodeToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: [], absorbPulses: [:],
            heldOpenIDs: [], demoteNotes: true)
        let items = projected.items
        // The earlier `agents-*` heading is replaced by the section's `section-agents-*` heading.
        #expect(!items.contains { $0.id.hasPrefix("agents-") })
        #expect(items.map(\.id) == [
            "section-commands-call-a1", "call-j1",
            "section-agents-call-a1", "call-w1", "call-w2",
            Self.sectionDigestID,
        ])
        guard case .toolGroup(let digest) = items.last?.payload else {
            Issue.record("Expected digest")
            return
        }
        #expect(digest.noteCount == 1)
        #expect(digest.plainSummaryText == "7 reads · 1 note")
        #expect(projected.groupIDByRawItemID["note-a"] == Self.sectionDigestID)
    }

    @Test @MainActor func expandingDigestWithSingleRemainingToolGroupInlinesItsCalls() throws {
        func edit(_ id: String) -> PCodeTranscriptItem {
            PCodeTranscriptItem(
                id: "call-\(id)",
                payload: .diff(PCodeDiffPayload(
                    callID: id, path: "\(id).swift", operation: "edit", patch: "+1",
                    added: 1, removed: 0, isPreview: false, truncated: false, depth: 0), isExpanded: false),
                spacingAfter: 5)
        }
        let raw = [
            edit("e1"),
            Self.sectionJob("j1", purpose: "Build"),
            edit("e2"),
            Self.sectionJob("j2", purpose: "Test"),
            Self.sectionRead("r1"), Self.sectionRead("r2"),
            Self.sectionJob("j3", purpose: "Lint"),
        ]
        let digestID = PCodeToolGrouper.digestIDPrefix + "call-e1"
        let expanded = PCodeToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: [digestID], absorbPulses: [:],
            expansion: .init(automatic: [.edits]))
        // Edits moved into `section-edits-*`, leaving only the single read group in the digest;
        // expanding the digest lists the reads directly at depth 1 without a duplicate `2 reads` pill.
        #expect(!expanded.items.contains { $0.id == "tool-group-call-r1" })
        let r1 = try #require(expanded.items.first { $0.id == "call-r1" })
        let r2 = try #require(expanded.items.first { $0.id == "call-r2" })
        #expect(r1.depth == 1 && r2.depth == 1)
        #expect(r1.spacingAfter == 4 && r2.spacingAfter == 4)
        #expect(expanded.groupIDByRawItemID["call-r1"] == digestID)
        #expect(expanded.groupIDByRawItemID["call-r2"] == digestID)

        // Spacing stays identical even if the unrendered inner group ID was also in `expandedGroupIDs`.
        let alsoInnerExpanded = PCodeToolGrouper.project(
            rawItems: raw, groupTools: true, expandedGroupIDs: [digestID, "tool-group-call-r1"],
            absorbPulses: [:], expansion: .init(automatic: [.edits]))
        #expect(alsoInnerExpanded.items.first { $0.id == "call-r2" }?.spacingAfter == 4)

        // Work steps and hover peek list the individual reads rather than repeating `2 reads`.
        guard case .toolGroup(let digest) = expanded.items.first(where: { $0.id == digestID })?.payload else {
            Issue.record("Expected digest payload")
            return
        }
        #expect(digest.workSteps.contains { if case .entry(let e) = $0 { return e.id == "call-r1" }; return false })
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let peekText = PCodeRowPeekContent.group(digest, typography: PCodeTypography.shared.snapshot, theme: theme).string
        #expect(peekText.contains("r1.swift"))
        #expect(peekText.contains("r2.swift"))

        // `revealItem` from a collapsed single-group digest expands it directly to depth 1.
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.autoExpand = [.edits]
        doc.setItems(raw, pinToBottom: false)
        #expect(doc.indexOfItem(id: "call-r2") == nil)
        #expect(doc.revealItem(callID: "r2"))
        #expect(doc.items.first { $0.id == "call-r2" }?.depth == 1)
    }
}
