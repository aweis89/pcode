import AppKit
import Foundation
import Testing
@testable import Pcode

/// Activity is for watching work happen (`dev/session-display.md`): notes at full size,
/// thinking readable, live edits and command output on screen, failures never buried.
extension PCodeTranscriptTests {
    private static func liveCall(
        _ id: Int,
        _ name: String = "shell",
        output: String = "",
        running: Bool = false,
        failed: Bool = false,
        exitCode: Int? = nil,
        isBackgroundJob: Bool = false,
        streamsOutput: Bool = false
    ) -> PCodePeekToolCall {
        PCodePeekToolCall(
            id: id, name: name, detail: name == "shell" ? "make test" : "f\(id).swift", failed: failed,
            elapsedSeconds: running ? nil : 0.4, command: name == "shell" ? "make test" : "",
            output: output, isRunning: running,
            startedAt: running ? Date(timeIntervalSinceNow: -60) : nil,
            isBackgroundJob: isBackgroundJob, exitCode: exitCode, streamsOutput: streamsOutput)
    }

    private static func liveRow(_ call: PCodePeekToolCall) -> PCodeTranscriptItem {
        PCodeTranscriptItem(id: "call-\(call.id)", payload: .tool(call, isExpanded: false), spacingAfter: 5)
    }

    private static func liveProse(_ id: String, _ text: String) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: id, payload: .prose(markdown: text, referenceDefinitions: "", copyMarkdown: nil), spacingAfter: 10)
    }

    @MainActor private static func activityDoc() -> (PCodeTranscriptScrollView, PCodeTranscriptDocumentView) {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let scrollView = PCodeTranscriptScrollView(typography: .shared, theme: theme)
        scrollView.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        scrollView.layoutSubtreeIfNeeded()
        let doc = scrollView.transcriptDocumentView
        doc.foldsFinishedWork = false
        doc.groupTools = true
        doc.demoteNotes = false
        doc.showThinking = true
        doc.autoExpand = [.edits]
        doc.cardHolds.minimumLiveCardSeconds = 0
        return (scrollView, doc)
    }

    /// Where a row sits in the document. The view is pinned and follows new text, so a row
    /// above shrinking shows as this dropping, whatever the scroll position does.
    @MainActor private static func activityDocumentY(_ id: String, _ doc: PCodeTranscriptDocumentView) -> CGFloat? {
        guard let idx = doc.indexOfItem(id: id) else { return nil }
        return doc.layoutEngine.entries[idx].yOffset
    }

    // MARK: Notes

    @Test func progressNotesAreFullSizeUnlessTheReaderOptsIn() throws {
        let suite = "PCodeLiveActivityTests.notes.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Nothing stored: notes are not dimmed.
        #expect(!PCodeTranscriptPreferences(defaults: defaults).demoteNotes)
        #expect(!PCodeTranscriptPreferences.storedDemoteNotes(defaults))

        // The old switch defaulted to on, so a stored `true` says nothing about what the
        // reader chose. It is dropped, in either state, rather than carried over.
        for legacy in [true, false] {
            defaults.set(legacy, forKey: "PCodeTranscriptDemoteNotes")
            #expect(!PCodeTranscriptPreferences(defaults: defaults).demoteNotes)
            #expect(defaults.object(forKey: "PCodeTranscriptDemoteNotes") == nil)
        }

        // Opting in sticks, under the new key.
        let prefs = PCodeTranscriptPreferences(defaults: defaults)
        prefs.demoteNotes = true
        #expect(PCodeTranscriptPreferences.storedDemoteNotes(defaults))
        #expect(PCodeTranscriptPreferences(defaults: defaults).demoteNotes)
        prefs.demoteNotes = false
        #expect(!PCodeTranscriptPreferences(defaults: defaults).demoteNotes)
    }

    /// A note at full size is the message's own rows: no `.narration` stand-in, no work
    /// group swallowing it, and only the turn's last message carries the copy button.
    @Test @MainActor func fullSizeNotesStayProseAndOnlyTheAnswerGetsTheCopyButton() throws {
        let (scrollView, doc) = Self.activityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Fix it", isSide: false, runID: "r1"), reveal: false)
        reducer.apply(.message(markdown: "Looking at the parser first."), reveal: false)
        for id in ["a", "b"] {
            reducer.apply(.toolSummary(
                callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "",
                failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false), reveal: false)
        }
        reducer.apply(.message(markdown: "Fixed the off-by-one."), reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false)

        #expect(!doc.items.contains { $0.kind == .narration })
        #expect(!doc.items.contains {
            if case .toolGroup(let group) = $0.payload { return group.isWorkGroup }
            return false
        })
        let prose = doc.items.compactMap { item -> (text: String, copies: Bool)? in
            guard case .prose(let markdown, _, _, let showCopyButton, _, _) = item.payload else { return nil }
            return (markdown, showCopyButton)
        }
        #expect(prose.map(\.text) == ["Looking at the parser first.", "Fixed the off-by-one."])
        let answerActions = doc.items.contains { $0.kind == .answerActions }
        #expect(prose.first?.copies == false)
        #expect(prose.last?.copies == true || answerActions)
    }

    // MARK: Thinking

    @Test func thinkingIsSetBackFromTheAnswerButNotMuted() throws {
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        let thinking = PCodeThinkingCardView.thinkingTheme(theme)
        let muted = PCodeThinkingCardView.mutedTheme(theme)
        #expect(thinking.foreground.alphaComponent > muted.foreground.alphaComponent)
        #expect(thinking.foreground.alphaComponent < theme.foreground.alphaComponent)
        #expect(PCodeThinkingCardView.bodyScale > PCodeNarrationRowView.bodyScale)
        #expect(PCodeThinkingCardView.bodyScale < 1)

        let payload = PCodeThinkingPayload(text: "Check the parser before the lexer.", isStreaming: false, elapsedSeconds: 1)
        let text = PCodeThinkingCardView.attributedText(
            for: payload, typography: PCodeTypography.shared.snapshot, theme: theme)
        let color = try #require(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        #expect(abs(color.alphaComponent - PCodeThinkingCardView.foregroundAlpha) < 0.01)
    }

    /// The app shows thinking unless `show_thinking` says `off`: an unset preference, the
    /// terminal's `scrollback` default and its `activity-panel` mode all show it, and a
    /// reader who turned it off is left alone.
    @Test func thinkingShowsUnlessTurnedOff() {
        #expect(PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: nil, composerMode: nil, rememberedHostVisibility: nil,
            defaultVisibility: { PCodeThinkingVisibility.isShown(optionalMode: nil) ?? true }))
        #expect(PCodeThinkingVisibility.isShown(mode: "scrollback"))
        #expect(PCodeThinkingVisibility.isShown(mode: "activity-panel"))
        #expect(!PCodeThinkingVisibility.isShown(mode: "off"))
        #expect(!PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: "off", composerMode: nil, rememberedHostVisibility: true, defaultVisibility: { true }))
    }

    // MARK: Command output

    @Test @MainActor func aRunningCommandStaysOneLineHoweverLongItRunsAndPrints() {
        let output = (1...9).map { "line \($0)" }.joined(separator: "\n")
        let typography = PCodeTypography.shared.snapshot
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        func height(_ call: PCodePeekToolCall) -> CGFloat {
            PCodeToolCardView().configure(
                call: call, isExpanded: false,
                attributedText: PCodeToolCardView.attributedText(
                    for: call, isExpanded: false, typography: typography, theme: theme),
                width: 600, theme: theme, selectedRange: nil, onToggle: {})
        }
        for job in [false, true] {
            let running = Self.liveCall(
                1, output: output, running: true, isBackgroundJob: job, streamsOutput: job)
            let text = PCodeToolCardView.attributedText(
                for: running, isExpanded: false, typography: typography, theme: theme).string
            #expect(!text.contains("\n") && !text.contains("line 9"))
            // Printing and settling never change the row's height.
            #expect(height(running) == height(Self.liveCall(2, output: "", running: true, isBackgroundJob: job)))
            #expect(height(running) == height(Self.liveCall(3, output: output, exitCode: 0, isBackgroundJob: job)))

            // A running row doesn't peek.
            let card = PCodeToolCardView()
            _ = card.configure(
                call: running, isExpanded: false,
                attributedText: PCodeToolCardView.attributedText(
                    for: running, isExpanded: false, typography: typography, theme: theme),
                width: 600, theme: theme, selectedRange: nil, onToggle: {})
            #expect(card.peekAnchorRect == nil)

            // Its output is a click away, while it runs.
            #expect(running.canExpand)
            let opened = PCodeToolCardView.attributedText(
                for: running, isExpanded: true, typography: typography, theme: theme).string
            #expect(opened.contains("line 1\n") && opened.contains("line 9"))
        }
    }

    /// With the shipped fold timing, a finished call folds promptly while one the reader opened
    /// keeps streaming, settles and stays open.
    @Test @MainActor func anOpenedCommandStaysOpenWhileFinishedCallsFold() async throws {
        let (scrollView, doc) = Self.activityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        let shipped = PCodeTranscriptDocumentView(typography: PCodeTypography.shared.snapshot, theme: doc.theme)
        doc.cardHolds.minimumLiveCardSeconds = shipped.cardHolds.minimumLiveCardSeconds
        #expect(shipped.cardHolds.foldQuietSeconds + shipped.cardHolds.minimumRunningLookSeconds <= 1)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        func start(_ id: String) {
            reducer.apply(.toolStarted(
                callID: id, parentCallID: "", name: "shell", detail: "make \(id)", command: "make \(id)", purpose: ""),
                reveal: true)
        }
        func settle(_ id: String, _ result: String) {
            reducer.apply(.toolSummary(
                callID: id, parentCallID: "", name: "shell", detail: "make \(id)", command: "make \(id)", failed: false,
                elapsedSeconds: 1, error: "", result: result, isBackgroundJob: false), reveal: true)
        }
        reducer.apply(.turnStarted(prompt: "Build", isSide: false, runID: "r1"), reveal: false)
        for id in ["a", "b", "open"] { start(id) }

        let rows = (doc.accessibilityChildren() as? [PCodeTranscriptAccessibilityRowElement]) ?? []
        #expect(rows.first { $0.itemID == "call-open" }?.accessibilityPerformPress() == true)
        reducer.apply(.commandOutput(callID: "open", command: "make open", output: "one\ntwo"), reveal: true)
        #expect(doc.isItemExpanded(id: "call-open"))

        settle("a", "ok")
        settle("b", "ok")
        settle("open", "one\ntwo\nthree")
        try await waitForMainCondition { doc.indexOfItem(id: "call-a") == nil && doc.indexOfItem(id: "call-b") == nil }
        try await Task.sleep(for: .milliseconds(700))
        let index = try #require(doc.indexOfItem(id: "call-open"))
        guard case .tool(let call, let isExpanded) = doc.items[index].payload else {
            Issue.record("Expected the opened command's own row")
            return
        }
        #expect(!call.isRunning && isExpanded && call.output.contains("three"))
    }

    // MARK: Failures

    @Test func aFailedCallShowsOnlyItsHeaderUntilOpened() {
        let typography = PCodeTypography.shared.snapshot
        let theme = PCodeTranscriptTheme.make(background: .black, foreground: .white)
        for call in [
            Self.liveCall(1, output: "a\nAssertionError: 1 != 2", exitCode: 1),
            Self.liveCall(2, "read_file", output: "AssertionError: no file", failed: true),
        ] {
            func text(expanded: Bool) -> String {
                PCodeToolCardView.attributedText(
                    for: call, isExpanded: expanded, typography: typography, theme: theme).string
            }
            #expect(!text(expanded: false).contains("\n"))
            #expect(!text(expanded: false).contains("AssertionError"))
            #expect(text(expanded: true).contains("AssertionError"))
        }
    }

    @Test func failedCallsFoldIntoTheGroupAroundThem() throws {
        let rows = [
            Self.liveRow(Self.liveCall(1, "read_file")),
            Self.liveRow(Self.liveCall(2, "read_file", output: "no file", failed: true)),
            Self.liveRow(Self.liveCall(3, output: "FAILED test_x", exitCode: 1)),
            Self.liveRow(Self.liveCall(4, "read_file")),
        ]
        let projection = PCodeToolGrouper.project(
            rawItems: rows, groupTools: true, expandedGroupIDs: [], absorbPulses: [:])
        #expect(projection.items.map(\.kind) == [.toolGroup])
        guard case .toolGroup(let payload) = try #require(projection.items.first).payload else { return }
        #expect(payload.totalCount == 4)
        #expect(payload.failedCount == 1)
    }

    @Test @MainActor func aCallThatFailsLiveFoldsWithItsNeighbours() throws {
        let (scrollView, doc) = Self.activityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Run the tests", isSide: false, runID: "r1"), reveal: false, isLive: true)
        for id in ["a", "b"] {
            reducer.apply(.toolSummary(
                callID: id, parentCallID: "", name: "read_file", detail: "\(id).swift", command: "",
                failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false),
                reveal: false, isLive: true)
        }
        reducer.apply(.toolSummary(
            callID: "t", parentCallID: "", name: "shell", detail: "make test", command: "make test",
            failed: false, elapsedSeconds: 2, error: "", result: "collected 3 items\nFAILED test_x - assert 1 == 2",
            isBackgroundJob: false, exitCode: 1), reveal: false, isLive: true)
        reducer.apply(.toolSummary(
            callID: "c", parentCallID: "", name: "read_file", detail: "c.swift", command: "",
            failed: false, elapsedSeconds: 0.1, error: "", result: "ok", isBackgroundJob: false),
            reveal: false, isLive: true)
        doc.flushHeldOpenToolFolds()
        doc.layoutSubtreeIfNeeded()

        #expect(doc.items.map(\.kind) == [.prompt, .toolGroup])
        guard case .toolGroup(let payload) = try #require(doc.items.last).payload else { return }
        #expect(payload.totalCount == 4)
    }

    // MARK: Live edits

    @Test @MainActor func liveEditsOpenWithTheirDiffAndHistoryStaysFolded() throws {
        let (scrollView, doc) = Self.activityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        #expect(doc.opensLiveEdit(depth: 0, lineCount: nil))
        #expect(doc.opensLiveEdit(depth: 0, lineCount: PCodeTranscriptDocumentView.liveEditOpenLineLimit))
        #expect(!doc.opensLiveEdit(depth: 0, lineCount: PCodeTranscriptDocumentView.liveEditOpenLineLimit + 1))
        #expect(!doc.opensLiveEdit(depth: 1, lineCount: 3))
        doc.autoExpand = []
        #expect(!doc.opensLiveEdit(depth: 0, lineCount: 3))
        doc.autoExpand = [.edits]

        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Edit", isSide: false, runID: "r1"), reveal: false, isLive: true)
        // A streaming preview opens as it starts, and settles into its patch still open.
        reducer.apply(.editPreview(callID: "e1", path: "a.swift", text: "let a = 1", kind: "edit"),
                      reveal: false, isLive: true)
        #expect(doc.isItemExpanded(id: "call-e1"))
        reducer.apply(.editCompleted(
            callID: "e1", parentCallID: "", path: "a.swift", operation: "edit",
            patch: "-let a = 0\n+let a = 1", added: 1, removed: 1, truncated: false), reveal: false, isLive: true)
        #expect(doc.isItemExpanded(id: "call-e1"))
        // An edit with no preview opens too, unless it is long.
        reducer.apply(.editCompleted(
            callID: "e2", parentCallID: "", path: "b.swift", operation: "edit",
            patch: "+let b = 2", added: 1, removed: 0, truncated: false), reveal: false, isLive: true)
        #expect(doc.isItemExpanded(id: "call-e2"))
        let long = (0...PCodeTranscriptDocumentView.liveEditOpenLineLimit).map { "+line \($0)" }.joined(separator: "\n")
        reducer.apply(.editCompleted(
            callID: "e3", parentCallID: "", path: "c.swift", operation: "write",
            patch: long, added: 61, removed: 0, truncated: false), reveal: false, isLive: true)
        #expect(!doc.isItemExpanded(id: "call-e3"))

        // An edit whose toolStarted arrived before editPreview still opens live.
        reducer.apply(.toolStarted(
            callID: "e4", parentCallID: "", name: "edit_file", detail: "d.swift", command: "", purpose: ""),
            reveal: false, isLive: true)
        reducer.apply(.editPreview(callID: "e4", path: "d.swift", text: "+let d = 4", kind: "edit"),
                      reveal: false, isLive: true)
        #expect(doc.isItemExpanded(id: "call-e4"))
        reducer.apply(.editCompleted(
            callID: "e4", parentCallID: "", path: "d.swift", operation: "edit",
            patch: "-let d = 0\n+let d = 4", added: 1, removed: 1, truncated: false), reveal: false, isLive: true)
        #expect(doc.isItemExpanded(id: "call-e4"))

        // The reader closing one is kept when the row updates again.
        doc.toggleExpansionForAccessibility(id: "call-e2")
        #expect(!doc.isItemExpanded(id: "call-e2"))
        reducer.apply(.toolSummary(
            callID: "e2", parentCallID: "", name: "edit_file", detail: "b.swift", command: "",
            failed: false, elapsedSeconds: 0.1, error: "", result: "edited", isBackgroundJob: false),
            reveal: false, isLive: true)
        #expect(!doc.isItemExpanded(id: "call-e2"))

        // Replayed history is a fresh view: edits arrive folded.
        let (historyScroll, history) = Self.activityDoc()
        defer { withExtendedLifetime(historyScroll) {} }
        let replay = PCodeTranscriptEventReducer(documentView: history)
        replay.apply(.editCompleted(
            callID: "e1", parentCallID: "", path: "a.swift", operation: "edit",
            patch: "+let a = 1", added: 1, removed: 0, truncated: false), reveal: false)
        #expect(!history.isItemExpanded(id: "call-e1"))
    }

    /// A live edit that opened with its diff is still open, at the same height, once the
    /// answer has streamed in below it and the turn has ended: nothing above the answer
    /// shrinks on its own.
    @Test @MainActor func anOpenLiveEditNeverShrinksUnderTheAnswer() throws {
        let (scrollView, doc) = Self.activityDoc()
        defer { withExtendedLifetime(scrollView) {} }
        doc.setItems((0..<12).map { Self.liveProse("filler-\($0)", "Earlier paragraph \($0) with some text.") },
                     pinToBottom: true)
        let reducer = PCodeTranscriptEventReducer(documentView: doc)
        reducer.apply(.turnStarted(prompt: "Edit", isSide: false, runID: "r1"), reveal: false, isLive: true)
        reducer.apply(.editPreview(callID: "e1", path: "a.swift", text: "let a = 1\nlet b = 2\nlet c = 3", kind: "edit"),
                      reveal: false, isLive: true)
        reducer.apply(.editCompleted(
            callID: "e1", parentCallID: "", path: "a.swift", operation: "edit",
            patch: "-let a = 0\n+let a = 1\n+let b = 2\n+let c = 3", added: 3, removed: 1, truncated: false),
            reveal: false, isLive: true)
        reducer.apply(.toolSummary(
            callID: "e1", parentCallID: "", name: "edit_file", detail: "a.swift", command: "",
            failed: false, elapsedSeconds: 0.1, error: "", result: "edited", isBackgroundJob: false),
            reveal: false, isLive: true)
        doc.flushHeldOpenToolFolds()
        scrollView.layoutSubtreeIfNeeded()
        let editIndex = try #require(doc.indexOfItem(id: "call-e1"))
        let openHeight = doc.layoutEngine.entries[editIndex].height
        #expect(openHeight > PCodeDiffCardView.headerHeight + 20)

        doc.beginStreamingMessage(id: "answer")
        doc.appendStreamingDelta("Changed the constant.\n\n", reveal: false)
        scrollView.layoutSubtreeIfNeeded()
        let answerID = try #require(doc.items.last(where: { $0.kind == .prose })?.id)
        let before = try #require(Self.activityDocumentY(answerID, doc))

        doc.appendStreamingDelta("Tests still pass.\n\n", reveal: false)
        doc.finishStreamingMessage(reveal: false)
        reducer.apply(.turnEnded(status: .complete), reveal: false, isLive: true)
        doc.flushHeldOpenToolFolds()
        scrollView.layoutSubtreeIfNeeded()

        #expect(doc.isItemExpanded(id: "call-e1"))
        let settledIndex = try #require(doc.indexOfItem(id: "call-e1"))
        #expect(abs(doc.layoutEngine.entries[settledIndex].height - openHeight) < 0.5)
        #expect(try #require(Self.activityDocumentY(answerID, doc)) >= before - 0.5)
    }
}
