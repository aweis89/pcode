import Foundation
import Testing
@testable import Ghostty

/// The "Switching" table in `dev/session-display.md`, one test per row.
struct PCodeSessionViewModePolicyTests {
    private typealias Policy = PCodeSessionViewModePolicy

    private func reduce(_ state: Policy.State = .init(), _ events: Policy.Event...) -> Policy.State {
        events.reduce(state) { Policy.reduce($0, $1) }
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
        snapshot.url = "https://github.com/example/repo/pull/42"
        snapshot.number = 42
        snapshot.title = "Add the Results view"
        snapshot.checks = "SUCCESS"
        snapshot.reviews = "APPROVED"
        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(), review: snapshot, reviewable: snapshot.showsChange,
            changes: [PCodeFileDiff(path: "a.swift", added: 3, removed: 1), PCodeFileDiff(path: "b.swift", added: 7)])
        let work = results.work
        #expect(work?.pullRequest?.number == 42)
        #expect(work?.pullRequest?.title == "Add the Results view")
        #expect(work?.pullRequest?.url?.absoluteString == "https://github.com/example/repo/pull/42")
        #expect(work?.pullRequest?.status == .review)
        #expect(work?.pullRequest?.checksLabel == "Checks passed")
        #expect(work?.pullRequest?.reviewLabel == "Approved on GitHub")
        #expect(work?.branch == "feature/results")
        #expect(work?.canReview == true)
        #expect(work?.changes == .init(fileCount: 2, added: 10, removed: 1))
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
}
