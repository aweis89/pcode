import Combine
import Foundation
import Testing
@testable import Ghostty

/// The "Switching" table in `dev/session-display.md`, one test per row.
struct PCodeSessionViewModePolicyTests {
    private typealias Policy = PCodeSessionViewModePolicy

    private func reduce(_ state: Policy.State = .init(), _ events: Policy.Event...) -> Policy.State {
        events.reduce(state) { Policy.reduce($0, $1) }
    }

    @Test func splitStaysVisibleAcrossFollowUpsUntilClosed() {
        let split = reduce(.init(), .manualSwitch(.split))
        for following in [true, false] {
            #expect(reduce(split, .promptSubmitted, .turnStarted,
                .turnEnded(followingLive: following, hasAnswer: true, failed: false)) == split)
        }
        #expect(reduce(split, .manualSwitch(.activity)).mode == .activity)
        #expect(reduce(split, .openedForReview).mode == .results)
    }

    @Test func revealingActivityKeepsTheSplitPreference() {
        let suite = "PCodeSplitRevealTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeSessionViewModeStore(defaults: defaults)
        let state = PCodeSessionViewModeState(store: store)
        state.select(.split, sessionID: "s")
        state.reveal(.activity)
        #expect(state.mode == .split)
        state.turnEnded(sessionID: "s", followingLive: false, hasAnswer: true, failed: false)
        #expect(store.choice(for: "s") == .split)
    }

    @Test func resultsTrayReservesSpaceForActivityAndWorkers() {
        let large = PCodeAgentOverviewSize(height: 900, shell: false, fraction: 0.5)
        #expect(large.resultsHeight(half: false, barHeight: 30) == 300)
        #expect(large.resultsHeight(half: true, barHeight: 0) == 450)
        let small = PCodeAgentOverviewSize(height: 400, shell: true, fraction: 0.5)
        #expect(small.resultsHeight(half: true, barHeight: 30) == 70)
    }

    @Test func startingAPromptShowsActivity() {
        let results = Policy.State(mode: .results)
        #expect(reduce(results, .promptSubmitted).mode == .activity)
        #expect(reduce(results, .promptSubmitted, .turnStarted).mode == .activity)
    }

    @Test func aTurnThatStartsByItselfLeavesTheReaderInResults() {
        // A continuation or a scheduled prompt: nobody asked to watch it.
        let reading = reduce(.init(), .opened(running: false, hasAnswer: true, manual: nil), .turnStarted)
        #expect(reading.mode == .results)
        let chosen = reduce(.init(), .manualSwitch(.results), .turnStarted)
        #expect(chosen == .init(mode: .results, isManual: true))
        // It ends there too, with the new answer.
        #expect(reduce(reading, .turnEnded(followingLive: true, hasAnswer: true, failed: false)).mode == .results)
    }

    @Test func aFollowUpSentFromResultsShowsActivity() {
        // Mid-turn the reader switched to Results by hand, then steered the turn.
        let state = reduce(.init(), .turnStarted, .manualSwitch(.results), .promptSubmitted)
        #expect(state.mode == .activity)
        #expect(!state.isManual)
    }

    @Test func openingARunningSessionShowsActivity() {
        let state = reduce(.init(mode: .results), .opened(running: true, hasAnswer: true, manual: nil))
        #expect(state.mode == .activity)
    }

    @Test func openingAnIdleSessionShowsResults() {
        let state = reduce(.init(), .opened(running: false, hasAnswer: true, manual: nil))
        #expect(state.mode == .results)
        #expect(!state.isManual)
    }

    @Test func aSessionWithNoFinishedAnswerShowsActivity() {
        let state = reduce(.init(mode: .results), .opened(running: false, hasAnswer: false, manual: nil))
        #expect(state.mode == .activity)
    }

    @Test func aTurnEndingWhileFollowingLiveShowsResults() {
        let state = reduce(
            .init(), .turnStarted, .turnEnded(followingLive: true, hasAnswer: true, failed: false))
        #expect(state.mode == .results)
        #expect(!state.offersResults)
    }

    @Test func aTurnEndingWhileReadingEarlierActivityStaysAndOffersResults() {
        let state = reduce(
            .init(), .turnStarted, .turnEnded(followingLive: false, hasAnswer: true, failed: false))
        #expect(state.mode == .activity)
        #expect(state.offersResults)
        // Taking the offer, or the next turn, clears it.
        #expect(!reduce(state, .manualSwitch(.results)).offersResults)
        #expect(!reduce(state, .turnStarted).offersResults)
    }

    @Test func aFailedTurnOrOneWithNothingToReadStaysInActivity() {
        let failed = reduce(
            .init(), .turnStarted, .turnEnded(followingLive: true, hasAnswer: true, failed: true))
        #expect(failed.mode == .activity)
        #expect(!failed.offersResults)
        let empty = reduce(
            .init(), .turnStarted, .turnEnded(followingLive: true, hasAnswer: false, failed: false))
        #expect(empty.mode == .activity)
        #expect(!empty.offersResults)
    }

    @Test func aManualSwitchIsKeptWhenTheSessionIsOpenedAgain() {
        let manual = reduce(.init(mode: .results), .manualSwitch(.activity))
        #expect(manual.isManual)
        // Reopened idle with an answer: the default would be Results.
        let reopened = reduce(manual, .opened(running: false, hasAnswer: true, manual: .activity))
        #expect(reopened.mode == .activity)
        #expect(reopened.isManual)
        // And the other way round for a running session.
        let running = reduce(.init(), .opened(running: true, hasAnswer: true, manual: .results))
        #expect(running.mode == .results)
    }

    @Test func aManualSwitchLastsUntilTheNextPromptOrTurnEnd() {
        let manualResults = reduce(.init(), .turnStarted, .manualSwitch(.results))
        #expect(reduce(manualResults, .promptSubmitted) == .init(mode: .activity))
        // Activity chosen by hand is a default again once the next turn starts.
        #expect(reduce(.init(mode: .results), .manualSwitch(.activity), .turnStarted) == .init(mode: .activity))
        // Already in Results when the turn ends: it stays there, as a default again.
        let ended = reduce(manualResults, .turnEnded(followingLive: false, hasAnswer: true, failed: false))
        #expect(ended == .init(mode: .results))

        // Activity by hand, pinned to the live end: the turn end applies the default.
        let manualActivity = reduce(.init(mode: .results), .manualSwitch(.activity))
        let after = reduce(manualActivity, .turnEnded(followingLive: true, hasAnswer: true, failed: false))
        #expect(after == .init(mode: .results))
    }

    @Test func savedChoicesArePerSessionAndCapped() {
        let suite = "PCodeSessionViewModeStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeSessionViewModeStore(defaults: defaults)
        #expect(store.choice(for: "a") == nil)
        store.set(.results, for: "a")
        store.set(.activity, for: "b")
        #expect(store.choice(for: "a") == .results)
        #expect(store.choice(for: "b") == .activity)
        store.set(nil, for: "a")
        #expect(store.choice(for: "a") == nil)
        for index in 0..<(PCodeSessionViewModeStore.limit + 5) { store.set(.results, for: "s\(index)") }
        #expect(store.choice(for: "b") == nil)
        #expect(store.choice(for: "s\(PCodeSessionViewModeStore.limit + 4)") == .results)
    }

    /// The app attached to a session after a relaunch: it read as idle when it was opened,
    /// then its history showed a turn still running. A running session opens on Activity,
    /// unless the reader has chosen since.
    @Test func aSessionFoundRunningAfterItOpenedIdleMovesToActivity() {
        let suite = "PCodeSessionViewModeStateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeSessionViewModeStore(defaults: defaults)

        let state = PCodeSessionViewModeState(store: store)
        state.opened(sessionID: "s", running: false, hasAnswer: true)
        #expect(state.mode == .results)
        state.attachedMidTurn(sessionID: "s")
        #expect(state.mode == .activity)

        // A choice made by hand in between stands.
        let chosen = PCodeSessionViewModeState(store: store)
        chosen.opened(sessionID: "t", running: false, hasAnswer: true)
        chosen.select(.results, sessionID: "t")
        chosen.attachedMidTurn(sessionID: "t")
        #expect(chosen.mode == .results)

        // So does a saved one, and a session that was known to be running already.
        let saved = PCodeSessionViewModeState(store: store)
        saved.opened(sessionID: "t", running: false, hasAnswer: true)
        saved.attachedMidTurn(sessionID: "t")
        #expect(saved.mode == .results)
        let running = PCodeSessionViewModeState(store: store)
        running.opened(sessionID: "u", running: true, hasAnswer: true)
        running.turnEnded(sessionID: "u", followingLive: true, hasAnswer: true, failed: false)
        running.attachedMidTurn(sessionID: "u")
        #expect(running.mode == .results)
    }

    @Test func thePaneStateAppliesItsDefaultOnceHistoryLoads() {
        let suite = "PCodeSessionViewModeStateTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeSessionViewModeStore(defaults: defaults)

        // Selected before the journal was read: nothing to show yet.
        let state = PCodeSessionViewModeState(store: store)
        state.opened(sessionID: "s", running: false, hasAnswer: false)
        #expect(state.mode == .activity)
        state.historyChanged(sessionID: "s", running: false, hasAnswer: true)
        #expect(state.mode == .results)

        // Once the reader or a turn decided, late history changes nothing.
        let decided = PCodeSessionViewModeState(store: store)
        decided.opened(sessionID: "t", running: false, hasAnswer: false)
        decided.turnStarted(sessionID: "t")
        #expect(!decided.awaitsHistory)
        decided.historyChanged(sessionID: "t", running: false, hasAnswer: true)
        #expect(decided.mode == .activity)

        // A manual choice is saved for the session and dropped at the next turn end.
        decided.select(.results, sessionID: "t")
        #expect(store.choice(for: "t") == .results)
        let reopened = PCodeSessionViewModeState(store: store)
        reopened.opened(sessionID: "t", running: true, hasAnswer: true)
        #expect(reopened.mode == .results)
        // A turn starting by itself keeps the choice; its end drops it.
        reopened.turnStarted(sessionID: "t")
        #expect(store.choice(for: "t") == .results)
        reopened.turnEnded(sessionID: "t", followingLive: true, hasAnswer: true, failed: false)
        #expect(store.choice(for: "t") == nil)

        // A reveal (a search hit in the transcript) shows Activity without saving it.
        reopened.reveal(.activity)
        #expect(reopened.mode == .activity)
        #expect(store.choice(for: "t") == nil)
    }

    @Test func onlyTheSessionsOwnInteractivePaneSwitchesViews() {
        typealias Placement = PCodeSessionViewSwitcherPlacement
        #expect(Placement.applies(interactive: true, isConductor: false, inPeek: false, isBlank: false))
        #expect(!Placement.applies(interactive: false, isConductor: false, inPeek: false, isBlank: false))
        #expect(!Placement.applies(interactive: true, isConductor: true, inPeek: false, isBlank: false))
        #expect(!Placement.applies(interactive: true, isConductor: false, inPeek: true, isBlank: false))
        #expect(!Placement.applies(interactive: true, isConductor: false, inPeek: false, isBlank: true))
    }

    @Test func openingForReviewLandsOnResultsWithoutSavingAManualChoice() {
        let suite = "PCodeSessionViewModeStateReviewTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeSessionViewModeStore(defaults: defaults)

        let policy = reduce(.init(mode: .activity, isManual: true, offersResults: true), .openedForReview)
        #expect(policy == .init(mode: .results, isManual: false, offersResults: false))

        let state = PCodeSessionViewModeState(store: store)
        state.opened(sessionID: "s1", running: true, hasAnswer: true)
        #expect(state.mode == .activity)
        state.openForReview()
        #expect(state.mode == .results)
        #expect(!state.isManual)
        #expect(!state.awaitsHistory)
        #expect(store.choice(for: "s1") == nil)
        // Late mid-turn attach does not pull the reader away from the review they opened.
        state.attachedMidTurn(sessionID: "s1")
        #expect(state.mode == .results)
    }

    @Test func openingForWorkerQuestionLandsOnActivityWithoutSavingAManualChoice() {
        let suite = "PCodeSessionViewModeStateWorkerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PCodeSessionViewModeStore(defaults: defaults)

        let policy = reduce(.init(mode: .results, isManual: true, offersResults: true), .openedForWorkerQuestion)
        #expect(policy == .init(mode: .activity, isManual: false, offersResults: false))

        let state = PCodeSessionViewModeState(store: store)
        state.opened(sessionID: "s1", running: false, hasAnswer: true)
        #expect(state.mode == .results)
        state.openForWorkerQuestion()
        #expect(state.mode == .activity)
        #expect(!state.isManual)
        #expect(!state.awaitsHistory)
        #expect(store.choice(for: "s1") == nil)
    }

    @Test @MainActor func paneOpenForWorkerQuestionHydratesAndSelectsWaitingWorker() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "s-worker")
        pane.viewMode.openForReview()
        #expect(pane.viewMode.mode == .results)

        // Feed a live turn with a waiting worker into the closed-inspector pane and open for its question.
        pane.applyInspectorEvent(.turnStarted(prompt: "Check this", isSide: false, runID: "t1"))
        pane.applyInspectorEvent(.toolStarted(
            callID: "call-w1", parentCallID: "", name: "delegate_task",
            detail: "Reviewer", command: "", purpose: "Review changes"))
        pane.applyInspectorEvent(.workerStatus(
            callID: "call-w1", workerID: "w1", question: "Ship with flag?",
            answered: nil, status: "waiting"))
        pane.openForWorkerQuestion()
        #expect(pane.viewMode.mode == .activity)
        #expect(pane.activeAgentsUI.selectedAgentID == "call-w1")
    }

    @Test @MainActor func paneOpenForWorkerQuestionBeforeEventsArriveResolvesWhenWorkerArrives() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "s-woken")
        pane.viewMode.openForReview()
        // Woken session: openForWorkerQuestion runs before the host connects and delivers agents.
        pane.openForWorkerQuestion()
        #expect(pane.viewMode.mode == .activity)
        #expect(pane.activeAgentsUI.selectedAgentID == nil)

        pane.applyInspectorEvent(.turnStarted(prompt: "Check", isSide: false, runID: "t1"))
        pane.applyInspectorEvent(.toolStarted(
            callID: "call-w2", parentCallID: "", name: "delegate_task",
            detail: "Reviewer", command: "", purpose: "Review"))
        pane.applyInspectorEvent(.workerStatus(
            callID: "call-w2", workerID: "w2", question: "Need answer",
            answered: nil, status: "waiting"))
        #expect(pane.activeAgentsUI.selectedAgentID == "call-w2")
    }

    @Test @MainActor func flushDeferredInspectorEventsHydratesIdleSessionStoresForResults() {
        let dir = FileManager.default.temporaryDirectory.path
        let session = PCodeComposerSession(
            directory: dir,
            resumeSessionID: nil,
            launchHostID: "deadbeef",
            existingHostID: "deadbeef")
        defer { session.stop() }
        let pane = PCodeSessionPane(composer: session, directory: dir, sessionID: "s-idle")
        pane.inspectorState.close()
        var bufferedCount = 0
        var paneChangedCount = 0
        let bufferedSub = pane.deferredInspectorEventsBuffered.sink { bufferedCount += 1 }
        let changeSub = pane.objectWillChange.sink { _ in paneChangedCount += 1 }
        defer {
            bufferedSub.cancel()
            changeSub.cancel()
        }
        let history: [PCodeHostEvent] = [
            .turnStarted(prompt: "Verify changes", isSide: false, runID: "t1"),
            .toolStarted(
                callID: "cmd-1", parentCallID: "", name: "shell",
                detail: "make lint", command: "make lint", purpose: ""),
            .toolSummary(
                callID: "cmd-1", parentCallID: "", name: "shell",
                detail: "make lint", command: "make lint", failed: false,
                elapsedSeconds: 1.2, error: "", result: "ok", isBackgroundJob: false, exitCode: 0),
            .toolStarted(
                callID: "ag-1", parentCallID: "", name: "delegate_task",
                detail: "Reviewer", command: "", purpose: "Audit diff"),
            .toolSummary(
                callID: "ag-1", parentCallID: "", name: "delegate_task",
                detail: "Reviewer", command: "", failed: false,
                elapsedSeconds: 3.4, error: "", result: "Looks good", isBackgroundJob: false),
            .turnEnded(status: .complete),
        ]
        // Closed inspector defers settled history for unselected/background panes and signals
        // the non-@Published subject without firing pane.objectWillChange on buffered tool events.
        pane.applyInspectorEvent(.history(history))
        #expect(bufferedCount == 1)
        #expect(pane.agentsStore.agents.isEmpty)
        #expect(pane.commandsStore.commands.isEmpty)
        let changesAfterHistory = paneChangedCount
        pane.applyInspectorEvent(.toolStarted(
            callID: "cmd-2", parentCallID: "", name: "shell",
            detail: "ls", command: "ls", purpose: ""))
        #expect(paneChangedCount == changesAfterHistory)
        #expect(bufferedCount == 1)

        // When Results appears (or receives deferredInspectorEventsBuffered), flushing hydrates both stores.
        pane.flushDeferredInspectorEvents()
        #expect(pane.agentsStore.agents.count == 1)
        #expect(pane.commandsStore.commands.count == 2)
        let results = PCodeSessionResults.build(
            tree: pane.treeStore.tree,
            agents: pane.agentsStore.agents,
            commands: pane.commandsStore.commands)
        #expect(results.verifications.count == 1)
        #expect(results.verifications[0].kind == .lint)
        #expect(results.workerOutcomes.count == 1)
    }
}

struct PCodeSessionResultsTests {
    private static func tree(_ records: [[String: Any]]) -> PCodeConversationTree {
        var data = Data()
        for record in records {
            data.append(try! JSONSerialization.data(withJSONObject: record))
            data.append(0x0A)
        }
        return PCodeConversationTree.parse(journalData: data)
    }

    private static func turn(
        _ id: String, parent: String?, prompt: String, answer: String?, end: String? = "turn_completed",
        time: String = "2026-12-18T10:00:00.123456+00:00"
    ) -> [[String: Any]] {
        var records: [[String: Any]] = [
            ["kind": "turn_started", "run_id": id, "parent_id": parent ?? NSNull(), "prompt": prompt]
        ]
        if let answer { records.append(["kind": "Message", "run_id": id, "markdown": answer]) }
        if let end { records.append(["kind": end, "run_id": id, "time": time]) }
        return records
    }

    @Test func theLatestFinishedAnswerLeadsAndOlderOnesFollowNewestFirst() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "First\nquestion", answer: "One")
                + Self.turn("t2", parent: "t1", prompt: "Second question", answer: "Two")
                + Self.turn("t3", parent: "t2", prompt: "Third question", answer: "**Three**"))
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t3")
        #expect(results.latest?.markdown == "**Three**")
        #expect(results.latest?.title == "Third question")
        #expect(results.previous.map(\.id) == ["t2", "t1"])
        // Titled by the prompt, on one line.
        #expect(results.previous.map(\.title) == ["Second question", "First question"])
        #expect(results.pending == nil)
        #expect(results.latest?.endedAt != nil)
    }

    @Test func theAnswerIsTheTurnsLastMessageNotAnEarlierOne() {
        // A progress note, a tool call, a reply to steering, then the final message.
        let tree = Self.tree([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Do it"],
            ["kind": "Message", "run_id": "t1", "markdown": "Looking around first."],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "c1", "name": "read_file"],
            ["kind": "Message", "run_id": "t1", "markdown": "Yes, I saw your note."],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "c2", "name": "shell"],
            ["kind": "Message", "run_id": "t1", "markdown": "All done."],
            ["kind": "turn_completed", "run_id": "t1"],
        ])
        #expect(PCodeSessionResults.build(tree: tree).latest?.markdown == "All done.")
    }

    @Test func aMessageFollowedByToolCallsIsNotAnAnswer() {
        // The transcript shows that message as a note and gives the turn no answer row.
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "First", answer: "One") + [
                ["kind": "turn_started", "run_id": "t2", "parent_id": "t1", "prompt": "Second"],
                ["kind": "Message", "run_id": "t2", "markdown": "Let me check."],
                ["kind": "ToolStarted", "run_id": "t2", "call_id": "c1", "name": "shell"],
                // A sub-agent's nested call says nothing about the parent's message.
                ["kind": "turn_completed", "run_id": "t2"],
            ])
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t1")
        #expect(results.pending == .noAnswer(.completed))

        let nested = Self.tree([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "First"],
            ["kind": "Message", "run_id": "t1", "markdown": "Final."],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "n1", "parent_call_id": "c0", "name": "shell"],
            ["kind": "turn_completed", "run_id": "t1"],
        ])
        #expect(PCodeSessionResults.build(tree: nested).latest?.markdown == "Final.")
    }

    @Test func aRunningTurnIsNeverShownAsTheAnswer() {
        var tree = Self.tree(Self.turn("t1", parent: nil, prompt: "First", answer: "One"))
        tree.upsertLiveTurn(id: "t2", parentID: "t1", prompt: "Second", isSide: false)
        tree.updateLiveTurn(id: "t2", response: "Half a thought so f")
        let results = PCodeSessionResults.build(tree: tree, isRunning: true)
        #expect(results.pending == .working)
        #expect(results.latest?.id == "t1")
        #expect(results.previous.isEmpty)
        #expect(!PCodeSessionResults.hasAnswer(in: PCodeConversationTree()))
        #expect(PCodeSessionResults.hasAnswer(in: tree))
    }

    @Test func failedAndCancelledTurnsHaveNoAnswer() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "First", answer: "One")
                + Self.turn("t2", parent: "t1", prompt: "Second", answer: "Partial", end: "turn_failed"))
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t1")
        #expect(results.pending == .noAnswer(.failed))

        let only = Self.tree(Self.turn("t1", parent: nil, prompt: "First", answer: "Partial", end: "turn_cancelled"))
        #expect(PCodeSessionResults.build(tree: only).latest == nil)
        #expect(!PCodeSessionResults.hasAnswer(in: only))
        // An older answer does not make the turn that just ended worth switching for.
        #expect(PCodeSessionResults.hasAnswer(in: tree))
        #expect(!PCodeSessionResults.latestTurnHasAnswer(in: tree))
    }

    @Test func theTurnEndCheckReadsTheLiveTreeAsTheTurnCompletes() {
        var tree = PCodeConversationTree()
        tree.upsertLiveTurn(id: "t1", parentID: nil, prompt: "First", isSide: false)
        tree.updateLiveTurn(id: "t1", response: "The answer.")
        #expect(!PCodeSessionResults.latestTurnHasAnswer(in: tree))
        tree.updateLiveTurn(id: "t1", status: .completed)
        #expect(PCodeSessionResults.latestTurnHasAnswer(in: tree))
        tree.updateLiveTurn(id: "t1", incrementTools: true)
        #expect(!PCodeSessionResults.latestTurnHasAnswer(in: tree))
    }

    @Test func sideTurnsAreLeftOut() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "Main", answer: "Main answer") + [
                ["kind": "turn_started", "run_id": "s1", "parent_id": "t1", "prompt": "/btw aside", "aside": true],
                ["kind": "Message", "run_id": "s1", "markdown": "Side answer"],
                ["kind": "turn_completed", "run_id": "s1"],
            ])
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t1")
        #expect(results.previous.isEmpty)
    }

    @Test func aContinuationIsTitledByThePromptThatStartedIt() {
        var tree = Self.tree(Self.turn("t1", parent: nil, prompt: "Ship the feature", answer: "Started workers."))
        tree.upsertLiveTurn(
            id: "t2", parentID: "t1", prompt: "Continue", isSide: false, continuation: .checkpoint)
        tree.updateLiveTurn(id: "t2", response: "Everything is merged.", status: .completed)
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t2")
        #expect(results.latest?.title == "Ship the feature")
        #expect(results.latest?.isContinuation == true)
        #expect(results.latest?.transcriptTurnID == "t1")
        #expect(results.previous.map(\.id) == ["t1"])
    }

    @Test func onlyTheActiveBranchCounts() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "Root", answer: "Root answer")
                + Self.turn("t2", parent: "t1", prompt: "Old branch", answer: "Old")
                + Self.turn("t3", parent: "t1", prompt: "New branch", answer: "New"))
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t3")
        #expect(results.previous.map(\.id) == ["t1"])
    }

    @Test func emptySectionsAreOmitted() {
        let empty = PCodeSessionResults.build(tree: PCodeConversationTree())
        #expect(empty.isEmpty)
        #expect(empty.needsYou.isEmpty)
        #expect(empty.work == nil)
        #expect(empty.latest == nil)
        #expect(empty.completedSteps.isEmpty && empty.remainingSteps.isEmpty)

        // A session whose work is only "the agent ran": no work card.
        let session = PCodeWorkSnapshot(sessionID: "s", status: .done, reason: "")
        let results = PCodeSessionResults.build(
            tree: Self.tree(Self.turn("t1", parent: nil, prompt: "Q", answer: "A")), review: session)
        #expect(results.work == nil)
        #expect(results.needsYou.isEmpty)
        #expect(!results.isEmpty)
    }

    @Test func aPullRequestMapsOntoTheWorkCard() {
        var snapshot = PCodeWorkSnapshot(sessionID: "s", status: .review, reason: "Ready to merge")
        snapshot.source = .pullRequest
        snapshot.branch = "feature/results"
        snapshot.base = "main"
        snapshot.url = "https://github.com/example/repo/pull/42"
        snapshot.number = 42
        snapshot.title = "Add the Results view"
        snapshot.checks = "SUCCESS"
        snapshot.reviews = "APPROVED"
        let checkedAt = Date(timeIntervalSince1970: 1_797_640_941)
        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(), review: snapshot, reviewCheckedAt: checkedAt,
            reviewable: snapshot.showsChange,
            changes: [
                PCodeFileDiff(path: "a.swift", kind: .modified, added: 3, removed: 1),
                PCodeFileDiff(path: "b.swift", kind: .added, added: 7),
            ])
        let work = results.work
        #expect(work?.pullRequest?.number == 42)
        #expect(work?.pullRequest?.title == "Add the Results view")
        #expect(work?.pullRequest?.url?.absoluteString == "https://github.com/example/repo/pull/42")
        #expect(work?.pullRequest?.status == .review)
        #expect(work?.pullRequest?.branch == "feature/results")
        #expect(work?.pullRequest?.base == "main")
        #expect(work?.pullRequest?.branchSummary == "feature/results → main")
        #expect(work?.pullRequest?.checksLabel == "Checks passed")
        #expect(work?.pullRequest?.reviewLabel == "Approved on GitHub")
        #expect(work?.pullRequest?.checkedAt == checkedAt)
        #expect(work?.branch == "feature/results")
        #expect(work?.base == "main")
        #expect(work?.branchSummary == "feature/results → main")
        #expect(work?.canReview == true)
        #expect(work?.changes?.fileCount == 2)
        #expect(work?.changes?.added == 10)
        #expect(work?.changes?.removed == 1)
        #expect(work?.changes?.files.map(\.path) == ["a.swift", "b.swift"])
        #expect(work?.changes?.files.map(\.kind) == [.modified, .added])
        // Ready for review is something the user has to do.
        #expect(results.needsYou == [.work(status: .review, reason: "Ready to merge")])
    }

    @Test func localChangesAloneMakeAWorkCardWithoutAPullRequest() {
        var snapshot = PCodeWorkSnapshot(sessionID: "s", status: .waiting, reason: "")
        snapshot.source = .local
        snapshot.branch = "fix/thing"
        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(), review: snapshot, reviewable: snapshot.showsChange,
            changes: [PCodeFileDiff(path: "a.swift", added: 1)])
        #expect(results.work?.pullRequest == nil)
        #expect(results.work?.changes?.fileCount == 1)
        #expect(results.work?.canReview == true)
        #expect(results.needsYou.isEmpty)

        let editsOnly = PCodeSessionResults.build(
            tree: PCodeConversationTree(), changes: [PCodeFileDiff(path: "a.swift", added: 1)])
        #expect(editsOnly.work?.changes?.fileCount == 1)
        #expect(editsOnly.work?.canReview == false)
    }

    @Test func needsYouListsAttentionApprovalsWorkerQuestionsAndBlockedWork() {
        let attention = PCodeSessionAttention(id: "a1", sessionID: "s", kind: "question", message: "Which one?")
        let blocked = PCodeWorkSnapshot(sessionID: "s", status: .blocked, reason: "Checks failed")
        let agents = [
            PCodeInspectorAgentItem(
                id: "call-1", workerID: "w2", role: "Reviewer", status: .waiting, pendingQuestion: " Keep the flag? "),
            PCodeInspectorAgentItem(id: "call-2", role: "Builder", status: .running),
            // A question a finished worker once asked is no longer waiting on anyone.
            PCodeInspectorAgentItem(id: "call-3", role: "Done", status: .completed, pendingQuestion: "Old?"),
        ]
        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(), review: blocked, attention: attention,
            approval: (title: "Run outside the sandbox?", message: "docker build ."), agents: agents)
        #expect(results.needsYou == [
            .attention(attention),
            .approval(title: "Run outside the sandbox?", message: "docker build ."),
            .workerQuestion(agentID: "call-1", worker: "w2", question: "Keep the flag?"),
            .work(status: .blocked, reason: "Checks failed"),
        ])
        #expect(Set(results.needsYou.map(\.id)).count == 4)
    }

    @Test func thePlanSplitsIntoCompletedAndRemaining() {
        func step(_ id: String, _ status: String) -> PCodePlanItem {
            PCodePlanItem(id: id, content: "Step \(id)", status: status, activeForm: "", size: nil)
        }
        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(),
            plan: [
                step("1", "completed"), step("2", "in_progress"), step("3", "pending"),
                step("4", "blocked"), step("5", "cancelled"), step("6", "completed"),
            ])
        #expect(results.completedSteps.map(\.id) == ["1", "6"])
        #expect(results.remainingSteps.map(\.id) == ["2", "3", "4"])
        #expect(results.cancelledStepCount == 1)
        #expect(!results.isEmpty)
    }

    @Test func journalTimesParseWithMicroseconds() {
        let date = PCodeConversationTree.journalTime(["time": "2026-12-19T00:42:21.321889+00:00"])
        #expect(date == Date(timeIntervalSince1970: 1_797_640_941))
        #expect(PCodeConversationTree.journalTime(["time": "2026-12-19T00:42:21Z"]) == date)
        #expect(PCodeConversationTree.journalTime([:]) == nil)
    }

    @Test func answersExposeTurnNumberAndBranchForkEligibility() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "First", answer: "One")
                + Self.turn("t2", parent: "t1", prompt: "Second", answer: "Two")
                + Self.turn("t3", parent: "t2", prompt: "Third", answer: "Three"))
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t3")
        #expect(results.latest?.turnNumber == 3)
        #expect(results.latest?.isHead == true)
        #expect(results.latest?.canBranch == false)
        #expect(results.latest?.canFork == true)

        #expect(results.previous.map(\.id) == ["t2", "t1"])
        #expect(results.previous.map(\.turnNumber) == [2, 1])
        #expect(results.previous.allSatisfy { !$0.isHead && $0.canBranch && $0.canFork })

        // Synthetic live turns cannot be branched or forked until persisted.
        var syntheticTree = PCodeConversationTree()
        syntheticTree.upsertLiveTurn(id: "__live_turn_1", parentID: nil, prompt: "Live", isSide: false)
        syntheticTree.updateLiveTurn(id: "__live_turn_1", response: "Done", status: .completed)
        let syntheticResults = PCodeSessionResults.build(tree: syntheticTree)
        #expect(syntheticResults.latest?.isSyntheticLive == true)
        #expect(syntheticResults.latest?.canBranch == false)
        #expect(syntheticResults.latest?.canFork == false)
    }

    private static func makeSessionInfo(
        id: String,
        project: String = "/tmp/repo",
        updated: String = "2026-12-18T10:00:00Z",
        status: String = "complete"
    ) throws -> PCodeSessionInfo {
        let json = """
        {"id":"\(id)","workspace":"\(project)","updated":"\(updated)","turns":2,"status":"\(status)"}
        """
        return try JSONDecoder().decode(PCodeSessionInfo.self, from: Data(json.utf8))
    }

    @Test func pastPullRequestsDeduplicateAgainstLivePRAndCarryLiveStatus() throws {
        let session = try Self.makeSessionInfo(id: "s-pr")
        let rLive = PCodePastPR.Receipt(
            sessionID: "s-pr", project: "/tmp/repo", repo: "Example/Repo",
            number: 42, recordedAt: "2026-12-18T10:00:00Z")
        let rOld = PCodePastPR.Receipt(
            sessionID: "s-pr", project: "/tmp/repo", repo: "example/repo",
            number: 17, recordedAt: "2026-12-17T08:00:00Z")
        let rNewer = PCodePastPR.Receipt(
            sessionID: "s-pr", project: "/tmp/repo", repo: "example/repo",
            number: 39, recordedAt: "2026-12-18T09:00:00Z")
        let rows = [rLive, rOld, rNewer].compactMap { PCodePastPR($0, session: session) }
        #expect(rows.count == 3)

        var live = PCodeWorkSnapshot(sessionID: "s-pr", status: .review, reason: "Ready")
        live.source = .pullRequest
        live.number = 42
        live.url = "https://github.com/example/repo/pull/42"

        let mergedStatus = PCodePastPR.Status(
            repo: "example/repo", number: 39, state: .merged, isDraft: false,
            title: "Earlier prep PR", branch: "prep", base: "main")
        let draftStatus = PCodePastPR.Status(
            repo: "example/repo", number: 17, state: .open, isDraft: true,
            title: "WIP spike", branch: "spike", base: "main")
        let checks: [PCodePastPR.CheckID: PCodePastPR.Check] = [
            rows[2].checkID: .live(mergedStatus),
            rows[1].checkID: .live(draftStatus),
        ]

        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(),
            review: live,
            pastPRs: rows,
            pastPRChecks: checks)

        // PR #42 is deduplicated against the live PR (case-insensitively via PCodePastPR.liveID).
        #expect(results.pastPullRequests.map(\.number) == [39, 17])
        #expect(results.pastPullRequests[0].statusLabel == "Merged")
        #expect(results.pastPullRequests[0].title == "Earlier prep PR")
        #expect(results.pastPullRequests[0].branchSummary == "prep → main")
        #expect(results.pastPullRequests[1].statusLabel == "Draft")
        #expect(results.pastPullRequests[1].title == "WIP spike")
    }

    @Test func prHistorySingleSessionScanPreservesOtherCachedSessions() async throws {
        let sessionA = try Self.makeSessionInfo(id: "sessA")
        let sessionB = try Self.makeSessionInfo(id: "sessB")

        final class Counter: @unchecked Sendable {
            var calls: [[String]] = []
        }
        let counter = Counter()
        let actor = PCodePRHistory(
            run: { args, _ in
                counter.calls.append(args)
                let ids = Array(args.dropFirst())
                let lines = ids.map { id -> String in
                    let num = id == "sessA" ? 10 : 20
                    return "{\"sessionID\":\"\(id)\",\"project\":\"/tmp/repo\",\"repo\":\"org/repo\",\"number\":\(num),\"recordedAt\":\"2026-12-18T10:00:00Z\"}"
                }
                return (0, lines.joined(separator: "\n"))
            },
            trusted: { _ in true })

        // Prime cache with both sessions via full scan.
        await actor.scan([sessionA, sessionB], hidden: [], excluded: []) { _ in }
        #expect(counter.calls.count == 1)

        // Single-session scan for sessA hits cache and must not evict sessB.
        let singleA = await actor.scan(session: sessionA)
        #expect(!singleA.failed)
        #expect(singleA.rows.map(\.number) == [10])
        #expect(counter.calls.count == 1)

        // Single-session scan for sessB still hits cache!
        let singleB = await actor.scan(session: sessionB)
        #expect(!singleB.failed)
        #expect(singleB.rows.map(\.number) == [20])
        #expect(counter.calls.count == 1)
    }

    @Test func generatedDocumentsFilterNewlyAddedDocumentExtensions() {
        let diffs = [
            PCodeFileDiff(path: "docs/report.md", absolutePath: "/repo/docs/report.md", kind: .added, added: 42),
            PCodeFileDiff(path: "notes.txt", kind: .added, added: 5),
            PCodeFileDiff(path: "out/chart.svg", kind: .added, added: 18),
            PCodeFileDiff(path: "out/preview.png", kind: .added, added: 0),
            PCodeFileDiff(path: "out/summary.html", kind: .added, added: 100),
            PCodeFileDiff(path: "out/deck.pdf", kind: .added, added: 0),
            // Modified doc and added source files are NOT generated documents.
            PCodeFileDiff(path: "README.md", kind: .modified, added: 3),
            PCodeFileDiff(path: "src/app.swift", kind: .added, added: 80),
            PCodeFileDiff(path: "deleted.md", kind: .deleted, removed: 12),
        ]
        let results = PCodeSessionResults.build(tree: PCodeConversationTree(), changes: diffs)
        #expect(results.documents.map(\.path) == [
            "docs/report.md", "notes.txt", "out/chart.svg",
            "out/preview.png", "out/summary.html", "out/deck.pdf",
        ])
        #expect(results.documents.first?.name == "report.md")
        #expect(results.documents.first?.absolutePath == "/repo/docs/report.md")
        #expect(results.documents.first?.fileExtension == "md")
    }

    @Test func browserArtifactsFilterBlankPagesAndCancelledDownloads() {
        let p1 = PCodeSessionResults.BrowserPage(
            id: UUID(), title: "Docs", url: "https://example.com/docs", isActive: true)
        let blank = PCodeSessionResults.BrowserPage(
            id: UUID(), title: "New Tab", url: "about:blank", isActive: false)
        let empty = PCodeSessionResults.BrowserPage(
            id: UUID(), title: "", url: "   ", isActive: false)
        let dlDone = PCodeSessionResults.BrowserDownload(
            id: "d1", name: "report.pdf", state: .completed,
            destination: URL(fileURLWithPath: "/tmp/report.pdf"), byteCount: 2048, date: Date())
        let dlCancelled = PCodeSessionResults.BrowserDownload(
            id: "d2", name: "aborted.zip", state: .cancelled,
            destination: nil, byteCount: nil, date: Date())

        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(),
            browserPages: [p1, blank, empty],
            browserDownloads: [dlDone, dlCancelled])
        #expect(results.browser?.pages == [p1])
        #expect(results.browser?.downloads == [dlDone])
        #expect(!results.isEmpty)

        let onlyBlank = PCodeSessionResults.build(
            tree: PCodeConversationTree(),
            browserPages: [blank, empty],
            browserDownloads: [dlCancelled])
        #expect(onlyBlank.browser == nil)
        #expect(onlyBlank.isEmpty)
    }

    @Test func verificationClassifierRecognizesTestLintTypecheckBuildAndRejectsOrdinaryCommands() {
        typealias Kind = PCodeSessionResults.VerificationResult.Kind
        #expect(PCodeSessionResults.classifyVerificationCommand("uv run pytest -n0 tests/test_a.py") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("cd app && FOO=1 uv run --no-sync pytest") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("python3 -m pytest tests/") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("make app-test ONLY=\"PCodeSessionResultsTests\"") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("xcodebuild test -scheme Ghostty") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("xcodebuild build -scheme Ghostty") == .build)
        #expect(PCodeSessionResults.classifyVerificationCommand("cargo test --workspace") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("cargo clippy --all-targets") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("cargo check") == .build)
        #expect(PCodeSessionResults.classifyVerificationCommand("go test ./...") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("go vet ./...") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("npm run test:unit") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("pnpm vitest run") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("npx jest src/") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("npm run lint") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("make lint") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("make docs") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("ruff check src/") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("mypy src/") == .typecheck)
        #expect(PCodeSessionResults.classifyVerificationCommand("pyright") == .typecheck)
        #expect(PCodeSessionResults.classifyVerificationCommand("tsc --noEmit") == .typecheck)
        #expect(PCodeSessionResults.classifyVerificationCommand("swift test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("swift build") == .build)
        // Compound command prioritizes test over lint.
        #expect(PCodeSessionResults.classifyVerificationCommand("ruff check src/ && pytest tests/") == .test)
        // Quoted env vars, toolchains, and value-taking flags before subcommands.
        #expect(PCodeSessionResults.classifyVerificationCommand("FOO=\"a b\" pytest tests/") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("pnpm --filter app test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("npm --prefix web run lint") == .lint)
        #expect(PCodeSessionResults.classifyVerificationCommand("cargo +nightly test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("cargo --manifest-path foo/Cargo.toml clippy") == .lint)

        // Ordinary shell commands must not be classified as verification.
        #expect(PCodeSessionResults.classifyVerificationCommand("git status") == nil)
        #expect(PCodeSessionResults.classifyVerificationCommand("git log --grep=pytest") == nil)
        #expect(PCodeSessionResults.classifyVerificationCommand("rg xcodebuild app/") == nil)
        #expect(PCodeSessionResults.classifyVerificationCommand("echo running pytest") == nil)
        #expect(PCodeSessionResults.classifyVerificationCommand("cat tests/test_foo.py") == nil)
        #expect(PCodeSessionResults.classifyVerificationCommand("ls -la") == nil)
        #expect(PCodeSessionResults.classifyVerificationCommand("make -C build clean") == nil)
    }

    @Test func verificationSummaryOnlySupersedesMatchingRetries() {
        let commands: [PCodeInspectorCommandItem] = [
            .init(id: "1", toolKind: .shell, command: "pytest", status: .failed, sequence: 1),
            .init(id: "2", toolKind: .shell, command: "pytest a.py", status: .succeeded, sequence: 2),
            .init(id: "3", toolKind: .shell, command: "make lint", status: .running, sequence: 3),
        ]
        let runs = PCodeSessionResults.verifications(from: commands)
        #expect(PCodeSessionResults.verificationSummaries(from: runs).map(\.label) == ["Tests failed", "Lint running"])
        let retry = PCodeInspectorCommandItem(
            id: "4", toolKind: .shell, command: "pytest", status: .succeeded, sequence: 4)
        let history = PCodeSessionResults.verifications(from: commands + [retry])
        #expect(history.count == 4)
        #expect(PCodeSessionResults.verificationSummaries(from: history).map(\.label) == ["Tests passed", "Lint running"])
    }

    @Test func verificationRetriesRespectWorkerAndStartOrder() {
        let failed = PCodeInspectorCommandItem(id: "main", command: "pytest", status: .failed, sequence: 2)
        let older = PCodeInspectorCommandItem(
            id: "old", command: "pytest", status: .succeeded, sequence: 3, createdSequence: 1)
        let worker = PCodeInspectorCommandItem(
            id: "other", parentCallID: "worker", command: "pytest", status: .succeeded, sequence: 4)
        for pass in [older, worker] {
            let runs = PCodeSessionResults.verifications(from: [failed, pass])
            #expect(PCodeSessionResults.verificationSummaries(from: runs).first?.label == "Tests failed")
        }
    }

    @Test func verificationResultsCaptureObservedStatusExitCodeSnippetAndTurnAttribution() {
        let cmds = [
            PCodeInspectorCommandItem(
                id: "c1", toolKind: .shell, command: "make lint",
                output: "All checks passed!\n", status: .succeeded, exitCode: 0,
                elapsedSeconds: 1.8, sequence: 1, turnID: "t1", turnTitle: "Add feature"),
            PCodeInspectorCommandItem(
                id: "c2", toolKind: .shell, command: "git status",
                output: "M a.swift", status: .succeeded, exitCode: 0,
                elapsedSeconds: 0.1, sequence: 2, turnID: "t1", turnTitle: "Add feature"),
            PCodeInspectorCommandItem(
                id: "c3", toolKind: .shell, command: "uv run pytest tests/test_x.py",
                output: "line 1\nline 2\nFAILED tests/test_x.py::test_a\n1 failed in 0.5s\n",
                status: .exitedNonZero, exitCode: 1,
                elapsedSeconds: 0.5, sequence: 3, turnID: "t2", turnTitle: "Fix edge case"),
            PCodeInspectorCommandItem(
                id: "c4", toolKind: .mcp, mcpServer: "github", mcpTool: "pytest",
                command: "pytest", status: .succeeded, sequence: 4),
        ]
        let results = PCodeSessionResults.build(tree: PCodeConversationTree(), commands: cmds)
        #expect(results.verifications.map(\.id) == ["c3", "c1"])
        #expect(results.verifications[0].kind == .test)
        #expect(results.verifications[0].status == .failed(exitCode: 1))
        #expect(results.verifications[0].turnTitle == "Fix edge case")
        #expect(results.verifications[0].outputSnippet.contains("1 failed in 0.5s"))
        #expect(results.verifications[1].kind == .lint)
        #expect(results.verifications[1].status == .passed)
        #expect(results.verifications[1].elapsedSeconds == 1.8)
        #expect(!results.isEmpty)
    }

    @Test func workerOutcomesSummarizeFinishedSubAgentsWithTurnAttributionAndReviewVerdict() {
        let agents = [
            PCodeInspectorAgentItem(
                id: "a1", workerID: "w1", role: "worker · code reviewer",
                review: "Approved with minor notes", status: .completed,
                elapsedSeconds: 14.2, reportMarkdown: "## Findings\nLooks solid.",
                sequence: 1, createdSequence: 1, turnID: "t1", turnTitle: "Implement Phase 3"),
            PCodeInspectorAgentItem(
                id: "a2", workerID: "w2", role: "Test runner",
                status: .failed, elapsedSeconds: 5.0, reportMarkdown: "",
                error: "Build timed out", sequence: 2, createdSequence: 2,
                turnID: "t2", turnTitle: "Verify build"),
            // Still running / waiting workers belong in Activity / Needs you, not Worker outcomes.
            PCodeInspectorAgentItem(
                id: "a3", workerID: "w3", role: "Researcher",
                status: .running, sequence: 3, createdSequence: 3),
        ]
        let results = PCodeSessionResults.build(tree: PCodeConversationTree(), agents: agents)
        #expect(results.workerOutcomes.map(\.id) == ["a2", "a1"])
        #expect(results.workerOutcomes[0].status == .failed)
        #expect(results.workerOutcomes[0].error == "Build timed out")
        #expect(results.workerOutcomes[0].turnTitle == "Verify build")

        #expect(results.workerOutcomes[1].title == "Code reviewer")
        #expect(results.workerOutcomes[1].status == .completed)
        #expect(results.workerOutcomes[1].reviewVerdict == "Approved with minor notes")
        #expect(results.workerOutcomes[1].reportMarkdown == "## Findings\nLooks solid.")
        #expect(results.workerOutcomes[1].turnTitle == "Implement Phase 3")
        #expect(!results.isEmpty)
    }

    @Test func verificationClassifierHandlesCaseSensitiveBooleanFlagsAndOptionalJobsCount() {
        #expect(PCodeSessionResults.classifyVerificationCommand("make -w test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("make -i test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("make -j test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("make -j 4 test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("make -C sub app-build") == .build)
        #expect(PCodeSessionResults.classifyVerificationCommand("npm -f test") == .test)
        #expect(PCodeSessionResults.classifyVerificationCommand("pnpm -F web typecheck") == .typecheck)
    }
}
