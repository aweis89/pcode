import CoreGraphics
import Testing
@testable import Pcode

/// When finished work folds, decided over plain values: no view, clock or timer involved.
struct PCodeFoldingDecisionTests {
    private static func call(_ id: String, running: Bool = false, open: Bool = false) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .tool(PCodePeekToolCall(
                id: 1, name: "read_file", detail: id, failed: false, elapsedSeconds: running ? nil : 1,
                command: "", output: "text", isRunning: running), isExpanded: open),
            spacingAfter: 5)
    }

    private static func diff(_ id: String, open: Bool) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "call-\(id)",
            payload: .diff(
                PCodeDiffPayload(
                    callID: id, path: "a.swift", operation: "edit", patch: "+x", added: 1, removed: 0,
                    isPreview: false, truncated: false, depth: 0),
                isExpanded: open),
            spacingAfter: 5)
    }

    private static func prose(_ message: String, answer: Bool = false) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: "\(message)-b0",
            payload: .prose(markdown: message, referenceDefinitions: "", copyMarkdown: message, showCopyButton: answer),
            spacingAfter: 10)
    }

    private static let prompt = PCodeTranscriptItem(
        id: "p", payload: .prompt(label: "", text: "Go", isSide: false), isMainTurnPrompt: true)

    /// `raw` with `shown` (all of them by default) on display, 100pt each, and nothing in view.
    private static func context(
        _ raw: [PCodeTranscriptItem], shown: [PCodeTranscriptItem]? = nil,
        viewport: CGRect = CGRect(x: 0, y: 100_000, width: 500, height: 400), selected: ClosedRange<Int>? = nil,
        groupTools: Bool = true, movesAnswer: Set<String> = []
    ) -> PCodeFoldContext {
        let rows = shown ?? raw
        func index(_ items: [PCodeTranscriptItem]) -> [String: Int] {
            Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        }
        return PCodeFoldContext(
            settings: .init(groupTools: groupTools, foldsSections: false),
            runs: PCodeToolRuns(rows: raw, hidesThinking: false), rawIndexByID: index(raw),
            rows: rows, indexByID: index(rows),
            entries: rows.enumerated().map { offset, item in
                .init(id: item.id, yOffset: CGFloat(offset) * 100, height: 100, spacingAfter: 0,
                      isMeasured: true, minHeight: 0)
            },
            groupIDByRawItemID: [:], narrationIDByRawItemID: [:], heldCardIDs: [], viewport: viewport,
            selectedRows: selected, followsBottom: true, wouldMoveVisibleAnswer: movesAnswer.contains)
    }

    private static func isNear(_ value: Double?, _ expected: Double) -> Bool {
        value.map { abs($0 - expected) < 0.0001 } ?? false
    }

    // MARK: Cards

    @Test func aStreamOfCallsFoldsInBatchesAndSparesTheLatest() throws {
        var holds = PCodeCardHolds()
        let tail = Self.context([Self.call("a"), Self.call("b"), Self.call("c")])
        let firstSettled = holds.settled("call-a", rawIndex: 0, at: 0, in: tail)
        let first = try #require(firstSettled.timer)
        #expect(Self.isNear(first.delay, 0.3))
        let secondSettled = holds.settled("call-b", rawIndex: 1, at: 0.2, in: tail)
        let second = try #require(secondSettled.timer)
        #expect(Self.isNear(second.delay, 0.3))
        // Never later than 0.6s after the batch began.
        let thirdSettled = holds.settled("call-c", rawIndex: 2, at: 0.5, in: tail)
        let third = try #require(thirdSettled.timer)
        #expect(Self.isNear(third.delay, 0.1))
        #expect(!holds.isCurrent(first) && !holds.isCurrent(second) && holds.isCurrent(third))

        let anyWaited = holds.beginFold()
        #expect(anyWaited)
        let due = holds.takeFoldable(sparingRecent: true, at: 0.6, in: tail, isInOpenGroup: { _ in false })
        #expect(due.ids == ["call-a", "call-b"])
        #expect(holds.heldIDs == ["call-c"])
        #expect(Self.isNear(due.timer?.delay, 0.2))
        // Prose is about to land: nothing is spared.
        let rest = holds.takeFoldable(sparingRecent: false, at: 0.6, in: tail, isInOpenGroup: { _ in false })
        #expect(rest.ids == ["call-c"])
        let anyLeft = holds.beginFold()
        #expect(!anyLeft)
    }

    @Test func aCardTheReaderNeedsWaitsForTheSlowCheck() throws {
        let rows = [Self.call("open", open: true), Self.call("selected"), Self.call("aboveAnswer"), Self.call("free")]
        let context = Self.context(rows, selected: 1...1, movesAnswer: ["call-aboveAnswer"])
        var holds = PCodeCardHolds()
        for (index, row) in rows.enumerated() { _ = holds.settled(row.id, rawIndex: index, at: 0, in: context) }
        let due = holds.takeFoldable(sparingRecent: true, at: 5, in: context, isInOpenGroup: { _ in false })
        #expect(due.ids == ["call-free"])
        #expect(due.timer?.delay == holds.heldCardRecheckSeconds)
        #expect(holds.heldIDs == ["call-open", "call-selected", "call-aboveAnswer"])
        // One that already shows inside an open group is let go where it is.
        let later = holds.takeFoldable(sparingRecent: true, at: 9, in: context, isInOpenGroup: { $0 == 0 })
        #expect(later.ids.isEmpty)
        #expect(!holds.isHeld("call-open"))
    }

    @Test func aCardWithRowsBelowFoldsAtOnceUnlessItMayNot() {
        let rows = [Self.call("a"), Self.call("b"), Self.prose("later")]
        var holds = PCodeCardHolds()
        let now = holds.settled("call-b", rawIndex: 1, at: 0, in: Self.context(rows))
        #expect(now.foldsNow && now.batchIDs.isEmpty && now.timer == nil)
        let waits = holds.settled("call-b", rawIndex: 1, at: 0, in: Self.context(rows, movesAnswer: ["call-b"]))
        #expect(!waits.foldsNow && waits.timer != nil && holds.isHeld("call-b"))
        // Settling its neighbour takes it along once nothing is in the way.
        let both = holds.settled("call-a", rawIndex: 0, at: 1, in: Self.context(rows))
        #expect(both.foldsNow)
        #expect(both.batchIDs == ["call-a", "call-b"])
        #expect(holds.heldIDs.isEmpty)
    }

    @Test func aCardWaitsForANeighbourStillInItsRunningLook() {
        let rows = [Self.call("a"), Self.call("b", running: true), Self.prose("later")]
        var holds = PCodeCardHolds()
        holds.started("call-b", at: 0)
        guard case .startedWaiting = holds.deferSettle(Self.call("b"), isLive: true, isDrawnRunning: true, at: 0.1)
        else { Issue.record("expected the settle to wait"); return }
        let settlement = holds.settled("call-a", rawIndex: 0, at: 0.1, in: Self.context(rows))
        #expect(!settlement.foldsNow)
        #expect(Self.isNear(settlement.timer?.delay, 0.6))
        // A second one relies on the timer already standing.
        let second = holds.settled("call-a", rawIndex: 0, at: 0.2, in: Self.context(rows))
        #expect(second.timer == nil)
    }

    @Test func aQuickCallKeepsItsRunningLookAndTheNewestResultWins() {
        var holds = PCodeCardHolds()
        holds.started("call-a", at: 10)
        guard case .startedWaiting(let timer) = holds.deferSettle(
            Self.call("a"), isLive: true, isDrawnRunning: true, at: 10.2)
        else { Issue.record("expected the settle to wait"); return }
        #expect(Self.isNear(timer.delay, 0.4))
        guard case .keptWaiting = holds.deferSettle(
            Self.diff("a", open: false), isLive: true, isDrawnRunning: true, at: 10.3)
        else { Issue.record("expected the later result to wait too"); return }
        #expect(holds.isCurrent(timer))
        // The reader opened the row meanwhile.
        let shown = holds.takeDeferredSettle("call-a", replacing: Self.call("a", running: true, open: true))
        #expect(shown?.payload == Self.diff("a", open: true).payload)
        #expect(!holds.isCurrent(timer))

        // Long enough on screen, or not live: applied at once.
        guard case .applyNow = holds.deferSettle(Self.call("a"), isLive: true, isDrawnRunning: true, at: 10.7),
              case .applyNow = holds.deferSettle(Self.call("a"), isLive: false, isDrawnRunning: true, at: 10.1)
        else { Issue.record("expected both to apply now"); return }
    }

    @Test func timersDieWithTheWindowAndWithTheRows() throws {
        let context = Self.context([Self.call("a")])
        var holds = PCodeCardHolds()
        let settlement = holds.settled("call-a", rawIndex: 0, at: 0, in: context)
        let timer = try #require(settlement.timer)
        let unneeded = holds.resumeFoldTimer()
        #expect(unneeded == nil)
        holds.cancelFoldTimer()
        #expect(!holds.isCurrent(timer) && holds.isHeld("call-a"))
        let resumedTimer = holds.resumeFoldTimer()
        let resumed = try #require(resumedTimer)
        #expect(holds.isCurrent(resumed))

        holds.started("call-b", at: 0)
        guard case .startedWaiting(let look) = holds.deferSettle(
            Self.call("b"), isLive: true, isDrawnRunning: true, at: 0)
        else { Issue.record("expected the settle to wait"); return }
        holds.reset(showing: [Self.call("c", running: true)], at: 3)
        #expect(!holds.isCurrent(resumed) && !holds.isCurrent(look))
        #expect(holds.heldIDs.isEmpty && holds.deferredIDs.isEmpty)
        #expect(holds.runningSince("call-b") == nil)
        #expect(holds.runningSince("call-c") == 3)
        let afterReset = holds.resumeFoldTimer()
        #expect(afterReset == nil)
    }

    @Test func turningGroupingOffLetsEveryCardGo() {
        var holds = PCodeCardHolds()
        let rows = [Self.call("a")]
        _ = holds.settled("call-a", rawIndex: 0, at: 0, in: Self.context(rows))
        let due = holds.takeFoldable(
            sparingRecent: false, at: 0, in: Self.context(rows, groupTools: false), isInOpenGroup: { _ in false })
        #expect(due.ids.isEmpty && due.timer == nil && holds.heldIDs.isEmpty)
    }

    // MARK: Turns

    private static func turn(_ middle: PCodeTranscriptItem) -> [PCodeTranscriptItem] {
        [prompt, prose("note"), call("a"), prose("note2"), middle, prose("answer", answer: true)]
    }

    private static func fold(
        _ folding: inout PCodeTranscriptFolding, _ raw: [PCodeTranscriptItem], shown: [PCodeTranscriptItem]? = nil,
        _ turnFolds: PCodeTranscriptFolding.TurnFolds, viewport: CGRect? = nil, pulsing: String? = nil
    ) -> [String] {
        let context = viewport.map { context(raw, shown: shown, viewport: $0) } ?? context(raw, shown: shown)
        return folding.project(
            in: context, turnFolds: turnFolds, bypassCommandSectionHolds: false,
            inheritSplitWorkGroupOpenState: false, pulsingRow: pulsing, run: { $0.project(raw) }
        ).items.map(\.id)
    }

    @Test func aFinishedTurnWaitsUntilItIsAskedForAndOutOfView() {
        var folding = PCodeTranscriptFolding()
        let rows = Self.turn(Self.call("b"))
        let folded = ["p", "turn-work-p", "answer-b0"]
        #expect(Self.fold(&folding, rows, shown: [], .none) == folded)

        #expect(Self.fold(&folding, rows, .none).contains("note-b0"))
        #expect(folding.isHoldingTurn("p"))
        let onScreen = CGRect(x: 0, y: 150, width: 500, height: 400)
        #expect(Self.fold(&folding, rows, .clearOfReader, viewport: onScreen).contains("note-b0"))
        #expect(!folding.canFoldHeldWork(in: Self.context(rows, viewport: onScreen)))
        #expect(folding.canFoldHeldWork(in: Self.context(rows)))
        #expect(Self.fold(&folding, rows, .clearOfReader) == folded)
        #expect(!folding.isHoldingTurn("p"))
        // The setting folds it wherever it is.
        #expect(Self.fold(&folding, rows, .all, viewport: onScreen) == folded)
    }

    @Test func onlyADiffTheReaderOpenedKeepsItsTurnOpen() {
        let rows = Self.turn(Self.diff("b", open: true))
        var folding = PCodeTranscriptFolding()
        #expect(!Self.fold(&folding, rows, .clearOfReader).contains("call-b"))

        folding.readerToggledDiff("preview-b")
        folding.renameDiff("preview-b", to: "call-b")
        #expect(Self.fold(&folding, rows, .clearOfReader).contains("call-b"))
        #expect(folding.isHoldingTurn("p"))
    }

    @Test func theReadersOwnChoicesDecideWhatIsOpenUntilAReset() {
        let rows = Self.turn(Self.call("b"))
        var folding = PCodeTranscriptFolding()
        folding.turnElapsed = ["p": 60]
        folding.openGroup("turn-work-p")
        folding.toggleEvent("job")
        #expect(folding.isGroupOpen("turn-work-p") && folding.isEventToggled("job"))
        #expect(Self.fold(&folding, rows, shown: [], .none).contains("note-b0"))
        folding.closeGroup("turn-work-p")
        #expect(Self.fold(&folding, rows, shown: [], .none) == ["p", "turn-work-p", "answer-b0"])
        folding.toggleEvent("job")
        #expect(!folding.isEventToggled("job"))

        folding.openGroup("turn-work-p")
        _ = Self.fold(&folding, rows, .none)
        folding.reset()
        #expect(!folding.isGroupOpen("turn-work-p"))
        // The turn's time arrives ahead of its rows, so it stays.
        #expect(folding.inputs(in: Self.context(rows)).turnElapsed == ["p": 60])
    }

    @Test func onlyAClosedGroupPulsesAsACardFoldsIn() {
        let rows = [Self.call("a"), Self.call("b")]
        var folding = PCodeTranscriptFolding()
        #expect(Self.fold(&folding, rows, .none, pulsing: "call-b") == ["tool-group-call-a"])
        #expect(folding.inputs(in: Self.context(rows)).absorbPulses == ["tool-group-call-a": 1])
        folding.openGroup("tool-group-call-a")
        _ = Self.fold(&folding, rows, .none, pulsing: "call-b")
        #expect(folding.inputs(in: Self.context(rows)).absorbPulses == ["tool-group-call-a": 1])
    }

    @Test func checksCostNothingUntilSomethingIsHeldAndNeverStack() {
        var folding = PCodeTranscriptFolding()
        var asked = 0
        func context(_ rows: [PCodeTranscriptItem]) -> PCodeFoldContext {
            asked += 1
            return Self.context(rows)
        }
        let rows = Self.turn(Self.call("b"))
        // Outside `#expect`, which would build the context itself.
        let wantedWithNothingHeld = folding.wantsCheck(in: context(rows))
        #expect(!wantedWithNothingHeld)
        #expect(asked == 0)
        _ = Self.fold(&folding, rows, .none)
        #expect(folding.wantsCheck(in: context(rows)))
        folding.checkScheduled()
        #expect(!folding.wantsCheck(in: context(rows)))
        folding.checkStarted()
        #expect(folding.wantsCheck(in: context(rows)))
    }
}
