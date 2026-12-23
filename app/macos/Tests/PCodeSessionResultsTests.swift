import Combine
import Foundation
import Testing
@testable import Pcode

/// Where a session's result shows (`dev/session-display.md`) and how a pane routes to it.
struct PCodeSessionResultPlacementTests {















    /// The app attached to a session after a relaunch: it read as idle when it was opened,
    /// then its history showed a turn still running. A running session opens on Activity,
    /// unless the reader has chosen since.


    @Test func onlyTheSessionsOwnInteractivePaneEndsItsTranscriptInTheResult() {
        typealias Placement = PCodeSessionResultPlacement
        #expect(Placement.applies(interactive: true, isConductor: false, inPeek: false, isBlank: false))
        #expect(!Placement.applies(interactive: false, isConductor: false, inPeek: false, isBlank: false))
        #expect(!Placement.applies(interactive: true, isConductor: true, inPeek: false, isBlank: false))
        #expect(!Placement.applies(interactive: true, isConductor: false, inPeek: true, isBlank: false))
        #expect(!Placement.applies(interactive: true, isConductor: false, inPeek: false, isBlank: true))
    }

    @Test func peekLeadsWithTheResultOfAFinishedSessionOnly() {
        func applies(
            inPeek: Bool = true, isConductor: Bool = false, isBlank: Bool = false, isRunning: Bool = false,
            hasAnswer: Bool = true, readingTranscript: Bool = false
        ) -> Bool {
            PCodePeekResultPlacement.applies(
                inPeek: inPeek, interactive: true, isConductor: isConductor, isBlank: isBlank,
                isRunning: isRunning, hasAnswer: hasAnswer, readingTranscript: readingTranscript)
        }
        #expect(applies())
        #expect(!applies(inPeek: false))
        #expect(!applies(isConductor: true))
        #expect(!applies(isBlank: true))
        // A running session shows what it is doing; one with no answer has no result to lead with.
        #expect(!applies(isRunning: true))
        #expect(!applies(hasAnswer: false))
        #expect(!applies(readingTranscript: true))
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
        // Feed a live turn with a waiting worker into the closed-inspector pane and open for its question.
        pane.applyInspectorEvent(.turnStarted(prompt: "Check this", isSide: false, runID: "t1"))
        pane.applyInspectorEvent(.toolStarted(
            callID: "call-w1", parentCallID: "", name: "delegate_task",
            detail: "Reviewer", command: "", purpose: "Review changes"))
        pane.applyInspectorEvent(.workerStatus(
            callID: "call-w1", workerID: "w1", question: "Ship with flag?",
            answered: nil, status: "waiting"))
        pane.openForWorkerQuestion()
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
        // Woken session: openForWorkerQuestion runs before the host connects and delivers agents.
        pane.openForWorkerQuestion()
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

    @Test @MainActor func flushDeferredInspectorEventsHydratesIdleSessionStoresForTheResult() {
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

        // When the result appears (or receives deferredInspectorEventsBuffered), flushing hydrates both stores.
        pane.flushDeferredInspectorEvents()
        #expect(pane.agentsStore.agents.count == 1)
        #expect(pane.commandsStore.commands.count == 2)
        // An observed command is not a result on its own: only an attached check shows.
        let unattached = PCodeSessionResults.build(
            tree: pane.treeStore.tree, commands: pane.commandsStore.commands)
        #expect(unattached.checks.isEmpty)
        #expect(!unattached.hasOutcome)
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

    @Test func theLatestFinishedAnswerIsTheResult() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "First\nquestion", answer: "One")
                + Self.turn("t2", parent: "t1", prompt: "Second question", answer: "Two")
                + Self.turn("t3", parent: "t2", prompt: "Third question", answer: "**Three**"))
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t3")
        #expect(results.latest?.markdown == "**Three**")
        #expect(results.latest?.title == "Third question")
        // Only the latest answer is a result; earlier ones stay in the transcript.
        #expect(PCodeSessionResults.answers(in: tree).map(\.id) == ["t3", "t2", "t1"])
        // Titled by the prompt, on one line.
        #expect(PCodeSessionResults.answers(in: tree).map(\.title) == ["Third question", "Second question", "First question"])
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

    @Test func aMessageSentToTheUserIsAnEarlierReplyAndTheRecapLeads() throws {
        let long = String(repeating: "The cache is keyed by hash. ", count: 40)
        let tree = Self.tree([
            ["kind": "turn_started", "run_id": "t1", "parent_id": NSNull(), "prompt": "Do it"],
            ["kind": "Message", "run_id": "t1", "markdown": long, "phase": "to_user"],
            ["kind": "ResponseEnd", "run_id": "t1", "tool_calls": 2],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "c1", "name": "shell"],
            ["kind": "steering", "run_id": "t1", "prompt": "Why a hash?"],
            ["kind": "Message", "run_id": "t1", "markdown": "Let me check."],
            ["kind": "ResponseEnd", "run_id": "t1", "tool_calls": 1],
            ["kind": "ToolStarted", "run_id": "t1", "call_id": "c2", "name": "grep"],
            ["kind": "Message", "run_id": "t1", "markdown": "To share it.", "phase": "to_user"],
            ["kind": "ResponseEnd", "run_id": "t1", "tool_calls": 1],
            ["kind": "Message", "run_id": "t1", "markdown": "All done."],
            ["kind": "ResponseEnd", "run_id": "t1", "tool_calls": 0],
            ["kind": "turn_completed", "run_id": "t1"],
        ])
        let latest = try #require(PCodeSessionResults.build(tree: tree).latest)
        #expect(latest.markdown == "All done.")
        #expect(latest.fuller == nil)
        #expect(latest.earlierReplies.map(\.markdown) == [long, "Let me check.", "To share it."])
        #expect(latest.earlierReplies.map(\.question) == [nil, "Why a hash?", "Why a hash?"])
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
        #expect(PCodeSessionResults.answers(in: tree).dropFirst().map(\.id) == ["t1"])
    }

    @Test func onlyTheActiveBranchCounts() {
        let tree = Self.tree(
            Self.turn("t1", parent: nil, prompt: "Root", answer: "Root answer")
                + Self.turn("t2", parent: "t1", prompt: "Old branch", answer: "Old")
                + Self.turn("t3", parent: "t1", prompt: "New branch", answer: "New"))
        let results = PCodeSessionResults.build(tree: tree)
        #expect(results.latest?.id == "t3")
        #expect(PCodeSessionResults.answers(in: tree).dropFirst().map(\.id) == ["t1"])
    }

    @Test func emptySectionsAreOmitted() {
        let empty = PCodeSessionResults.build(tree: PCodeConversationTree())
        #expect(empty.isEmpty)
        #expect(empty.work == nil)
        #expect(empty.latest == nil)

        // A session whose work is only "the agent ran": no work card.
        let session = PCodeWorkSnapshot(sessionID: "s", status: .done, reason: "")
        let results = PCodeSessionResults.build(
            tree: Self.tree(Self.turn("t1", parent: nil, prompt: "Q", answer: "A")), review: session)
        #expect(results.work == nil)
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

        let editsOnly = PCodeSessionResults.build(
            tree: PCodeConversationTree(), changes: [PCodeFileDiff(path: "a.swift", added: 1)])
        #expect(editsOnly.work?.changes?.fileCount == 1)
        #expect(editsOnly.work?.canReview == false)
    }

    @Test func changesCarryWhetherTheyAreInTheDefaultBranch() {
        let changes = [PCodeFileDiff(path: "a.swift", added: 1)]
        let unmerged = PCodeSessionResults.build(
            tree: PCodeConversationTree(), changes: changes, mergeState: .unmerged(base: "master"))
        #expect(unmerged.work?.changes?.mergeState == .unmerged(base: "master"))
        #expect(unmerged.work?.changes?.mergeState?.label == "Not merged into master")
    }

    private static func branchPR(
        _ number: Int, _ state: PCodeBranchPR.State, base: String = "dev"
    ) -> PCodeBranchPR {
        PCodeBranchPR(
            number: number, title: "Ship it", url: "https://github.com/example/repo/pull/\(number)", state: state,
            isDraft: false, branch: "topic", base: base, checks: "SUCCESS", reviews: "REVIEW_REQUIRED")
    }

    @Test func theBranchsPullRequestShowsWithoutABoardReview() {
        let changes = [PCodeFileDiff(path: "a.swift", added: 1)]
        func work(_ state: PCodeBranchPR.State, _ local: PCodeMergeState) -> PCodeSessionResults.Work? {
            PCodeSessionResults.build(
                tree: PCodeConversationTree(), branchPR: Self.branchPR(69, state), changes: changes,
                mergeState: local).work
        }
        let open = work(.open, .unmerged(base: "dev"))
        #expect(open?.pullRequest?.number == 69)
        #expect(open?.pullRequest?.state == .open)
        #expect(open?.pullRequest?.status == nil)
        #expect(open?.pullRequest?.branchSummary == "topic → dev")
        #expect(open?.pullRequest?.url?.absoluteString == "https://github.com/example/repo/pull/69")
        #expect(open?.pullRequest?.checksLabel == "Checks passed")
        #expect(open?.canReview == false)
        #expect(open?.changes?.mergeState == .unmerged(base: "dev"))

        #expect(work(.merged, .merged(base: "dev", pushed: nil))?.pullRequest?.state == .merged)
    }

    @Test func theBranchsPullRequestSettlesAnOutdatedReview() {
        var review = PCodeWorkSnapshot(sessionID: "s", status: .review, reason: "")
        review.source = .pullRequest
        review.number = 69
        review.prState = "OPEN"
        func shown(_ pr: PCodeBranchPR?) -> PCodeSessionResults.PullRequest? {
            PCodeSessionResults.build(tree: PCodeConversationTree(), review: review, branchPR: pr).work?.pullRequest
        }
        // The same PR in the same state: the review says more about it.
        #expect(shown(nil)?.status == .review)
        #expect(shown(Self.branchPR(69, .open))?.status == .review)
        // Merged since, or the session's next PR.
        #expect(shown(Self.branchPR(69, .merged))?.state == .merged)
        #expect(shown(Self.branchPR(70, .open))?.number == 70)
        #expect(shown(Self.branchPR(70, .open))?.status == nil)

        // A finished review doesn't speak for a commit made since; an open one is updated.
        func applies(_ head: String?) -> Bool {
            PCodeSessionResults.pullRequest(review: review, branchPR: nil, head: head) != nil
        }
        review.head = "aaa"
        #expect(applies("bbb"))
        review.prState = "MERGED"
        #expect(applies("aaa"))
        #expect(applies(nil))
        #expect(!applies("bbb"))
    }

    @MainActor @Test func branchPullRequestsAreAskedForOncePerCheckoutAndKeptOnFailure() async throws {
        final class Fake: @unchecked Sendable {
            var status: Int32 = 0
            var calls: [[String]] = []
        }
        let fake = Fake()
        let row = #"{"number":69,"title":"T","url":"https://github.com/e/r/pull/69","state":"OPEN","isDraft":false,"branch":"topic","base":"dev","checks":"NONE","reviews":"NONE"}"#
        let store = PCodeBranchPRs(
            run: { args, _ in fake.calls.append(args); return (fake.status, "direnv: loading\n" + row) },
            trusted: { $0 == "/p" })

        await store.refreshIfDue(project: "/untrusted", directory: "/w", checkout: "topic 1")
        #expect(fake.calls.isEmpty)

        await store.refreshIfDue(project: "/p", directory: "/w", checkout: "topic 1")
        await store.refreshIfDue(project: "/p", directory: "/w", checkout: "topic 1")
        #expect(fake.calls == [["--branch-pr", "/p", "/w"]])
        let entry = try #require(store.entry(for: "/w", checkout: "topic 1"))
        #expect(entry.pr?.number == 69)
        #expect(!entry.isDue(checkout: "topic 1", now: entry.attemptedAt.addingTimeInterval(29)))
        #expect(entry.isDue(checkout: "topic 1", now: entry.attemptedAt.addingTimeInterval(30)))
        #expect(!entry.isDue(checkout: "topic 1", now: entry.attemptedAt.addingTimeInterval(4), prompted: true))
        #expect(entry.isDue(checkout: "topic 1", now: entry.attemptedAt.addingTimeInterval(5), prompted: true))

        // An answer never carries over to a later commit.
        #expect(entry.isDue(checkout: "topic 2", now: entry.attemptedAt))
        #expect(store.entry(for: "/w", checkout: "topic 2") == nil)

        fake.status = 1
        await #expect(throws: PCodeBranchPRError.self) {
            try await store.refresh(project: "/p", directory: "/w", checkout: "topic 1")
        }
        let kept = store.entry(for: "/w", checkout: "topic 1")
        #expect(kept?.pr?.number == 69)
        #expect(kept?.checkedAt == entry.checkedAt)
    }

    @Test func aWorktreeIsComparedWithTheBranchItWasMadeFrom() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("pcode-recorded-base-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo"), tree = root.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: String..., in directory: URL) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-c", "user.email=test@example.com", "-c", "user.name=Test"] + arguments
            process.currentDirectoryURL = directory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        }
        func write(_ name: String, in directory: URL) throws {
            try "x\n".write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try git("add", name, in: directory)
            try git("commit", "-q", "-m", name, in: directory)
        }
        try git("init", "-q", "-b", "master", in: repo)
        try write("a.txt", in: repo)
        try git("checkout", "-q", "-b", "dev", in: repo)
        try write("dev.txt", in: repo)
        // What origin has that nobody pulled yet, which the worktree starts from.
        try git("checkout", "-q", "--detach", in: repo)
        try write("theirs.txt", in: repo)
        try git("update-ref", "refs/remotes/origin/dev", "HEAD", in: repo)
        try git("checkout", "-q", "dev", in: repo)
        try git("worktree", "add", "-q", "--no-track", "-b", "topic", tree.path, "origin/dev", in: repo)
        try write("mine.txt", in: tree)

        let provider = PCodeGitDiffProvider()
        let mine = [tree.appendingPathComponent("mine.txt").path]
        #expect(await provider.mergeState(in: tree.path, absolutePaths: mine) == .unmerged(base: "master"))
        #expect(await provider.mergeState(in: tree.path, absolutePaths: mine, base: "dev") == .unmerged(base: "dev"))

        try "dev\n".write(
            to: repo.appendingPathComponent(".git/worktrees/tree/pcode-base"), atomically: true, encoding: .utf8)
        #expect(await provider.mergeState(in: tree.path, absolutePaths: mine) == .unmerged(base: "dev"))
        // GitHub knows of a merge before anyone fetches it. It speaks for this branch's
        // commits only, not for another repository's or for edits made since.
        func merged(_ paths: [String]) async -> PCodeMergeState? {
            await provider.mergeState(in: tree.path, absolutePaths: paths, base: "dev", pullRequestMerged: true)
        }
        #expect(await merged(mine) == .merged(base: "dev", pushed: nil))
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main", in: other)
        try write("b.txt", in: other)
        try git("checkout", "-q", "-b", "side", in: other)
        try write("c.txt", in: other)
        #expect(await merged(mine + [other.appendingPathComponent("c.txt").path]) == .unmerged(base: "main"))
        try "edited\n".write(toFile: mine[0], atomically: true, encoding: .utf8)
        #expect(await merged(mine) == .uncommitted(base: "dev"))
        try git("checkout", "-q", "--", "mine.txt", in: tree)
        // A pull request can aim elsewhere.
        #expect(await provider.mergeState(in: tree.path, absolutePaths: mine, base: "master") == .unmerged(base: "master"))
        let branch = await provider.fetchBranchDiff(in: tree.path)
        #expect(branch.baseBranchName == "dev")
        #expect(branch.files.map(\.path) == ["mine.txt"])

        let before = await provider.worktreeCheckout(in: tree.path)
        #expect(before?.hasPrefix("refs/heads/topic ") == true)
        #expect(await provider.worktreeCheckout(in: repo.path) == nil)
        try git("update-ref", "refs/remotes/origin/dev", "topic", in: repo)
        #expect(await provider.mergeState(in: tree.path, absolutePaths: mine) == .merged(base: "dev", pushed: true))
        try write("more.txt", in: tree)
        #expect(await provider.worktreeCheckout(in: tree.path) != before)
        try git("checkout", "-q", "--detach", in: tree)
        #expect(await provider.worktreeCheckout(in: tree.path) == nil)
    }

    @Test func mergeStateFollowsTheChangesIntoTheDefaultBranch() async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("pcode-merge-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ arguments: String..., in directory: URL? = nil) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-c", "user.email=test@example.com", "-c", "user.name=Test"] + arguments
            process.currentDirectoryURL = directory ?? repo
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        }
        let file = repo.appendingPathComponent("a.txt")
        let build = repo.appendingPathComponent("build")
        try git("init", "-q", "-b", "master")
        try "build/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "one\n".write(to: file, atomically: true, encoding: .utf8)
        try git("add", ".")
        try git("commit", "-q", "-m", "initial")
        try git("checkout", "-q", "-b", "feature")

        let provider = PCodeGitDiffProvider()
        func state(_ paths: [URL] = [file]) async -> PCodeMergeState? {
            await provider.mergeState(in: repo.path, absolutePaths: paths.map(\.path))
        }

        try "two\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(await state() == .uncommitted(base: "master"))

        try git("commit", "-q", "-am", "change")
        #expect(await state() == .unmerged(base: "master"))

        try git("checkout", "-q", "master")
        try git("merge", "-q", "--ff-only", "feature")
        try git("checkout", "-q", "feature")
        #expect(await state() == .merged(base: "master", pushed: nil))

        // Files Git doesn't track say nothing about merging, even where Git reports their
        // whole ignored folder as one entry; files outside any repo neither.
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        let logs = ["a.log", "b.log"].map { build.appendingPathComponent($0) }
        for log in logs { try "log\n".write(to: log, atomically: true, encoding: .utf8) }
        #expect(await state(logs) == nil)
        #expect(await state([file] + logs) == .merged(base: "master", pushed: nil))
        #expect(await state([URL(fileURLWithPath: "/nonexistent-pcode-dir/elsewhere.txt")]) == nil)

        // A squash merge leaves HEAD outside master with the same content.
        try "three\n".write(to: file, atomically: true, encoding: .utf8)
        try git("commit", "-q", "-am", "another")
        #expect(await state() == .unmerged(base: "master"))
        try git("checkout", "-q", "master")
        try git("merge", "-q", "--squash", "feature")
        try git("commit", "-q", "-m", "squashed")
        try git("checkout", "-q", "feature")
        #expect(await state() == .merged(base: "master", pushed: nil))

        // Files in a nested repository (a worktree under the session's checkout) are judged
        // there, and the one furthest from merged wins.
        let inner = repo.appendingPathComponent("inner")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let innerFile = inner.appendingPathComponent("b.txt")
        try git("init", "-q", "-b", "master", in: inner)
        try "one\n".write(to: innerFile, atomically: true, encoding: .utf8)
        try git("add", ".", in: inner)
        try git("commit", "-q", "-m", "initial", in: inner)
        try "two\n".write(to: innerFile, atomically: true, encoding: .utf8)
        #expect(await state([file, innerFile]) == .uncommitted(base: "master"))
    }


    private static func workItem(_ artifacts: [[String: String]]) throws -> PCodeTrackedWorkItem {
        let object: [String: Any] = [
            "id": "w1", "session_id": "s1", "work_type": "implementation", "title": "Ship it",
            "state": "Verifying", "status": "active", "summary": "", "next_step": "", "question": "",
            "updated_at": "2026-12-19T10:00:00+00:00", "wake_event": "", "wake_token": "",
            "actions": [String](), "artifacts": artifacts, "board": true, "inbox": true, "revision": 1,
        ]
        return try JSONDecoder().decode(
            PCodeTrackedWorkItem.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func command(
        _ id: String, _ command: String, status: PCodeInspectorCommandItem.Status,
        exitCode: Int? = nil, sequence: Int
    ) -> PCodeInspectorCommandItem {
        PCodeInspectorCommandItem(
            id: id, command: command, status: status, exitCode: exitCode,
            elapsedSeconds: 2, sequence: sequence, createdSequence: sequence)
    }

    @Test func noCommandShowsUnlessTheAgentAttachedItAsACheck() throws {
        let commands = [
            Self.command("c1", "make lint", status: .succeeded, exitCode: 0, sequence: 1),
            Self.command("c2", "uv run pytest -n0 tests/test_x.py", status: .exitedNonZero, exitCode: 1, sequence: 2),
        ]
        // Commands ran, but nothing names one as a criterion: no check, nothing to show.
        let plain = PCodeSessionResults.build(tree: PCodeConversationTree(), commands: commands)
        #expect(plain.checks.isEmpty)
        #expect(plain.isEmpty)

        // A reference is not a check either.
        let referenced = try Self.workItem([["kind": "file", "value": "make lint", "label": ""]])
        #expect(PCodeSessionResults.build(
            tree: PCodeConversationTree(), commands: commands, trackedWork: [referenced]).checks.isEmpty)
    }

    @Test func anAttachedCheckCarriesWhatTheAppSawTheCommandDo() throws {
        let item = try Self.workItem([
            ["kind": "check", "value": "make lint", "label": "Lint"],
            ["kind": "Check", "value": "uv run pytest -n0 tests/test_x.py", "label": ""],
            ["kind": "check", "value": "make docs", "label": ""],
            ["kind": "pr", "value": "https://example.com/pr/1", "label": ""],
        ])
        let commands = [
            Self.command("c1", "make lint", status: .exitedNonZero, exitCode: 2, sequence: 1),
            // The most recently started run of a command is its result, and it matches as
            // one step of a longer line.
            Self.command("c2", "cd app && make lint 2>&1", status: .succeeded, exitCode: 0, sequence: 3),
            Self.command("c3", "uv  run pytest -n0 tests/test_x.py", status: .exitedNonZero, exitCode: 1, sequence: 2),
            // A different target is not the named check.
            Self.command("c4", "make docs-serve", status: .succeeded, exitCode: 0, sequence: 4),
        ]
        let results = PCodeSessionResults.build(
            tree: PCodeConversationTree(), commands: commands, trackedWork: [item])
        #expect(results.checks.map(\.command) == ["make lint", "uv run pytest -n0 tests/test_x.py", "make docs"])
        #expect(results.checks.map(\.observed) == [.passed, .failed(exitCode: 1), nil])
        #expect(results.checks(for: item).count == 3)
        #expect(results.commandsLoaded)
        #expect(PCodeResultCard.checkStatusText(results.checks[0], commandsLoaded: true) == "Passed · 2s")
        #expect(PCodeResultCard.checkStatusText(results.checks[2], commandsLoaded: true) == "Not observed")

        // A closed session has no command history: the check is the agent's report, with
        // nothing said about whether it ran.
        let closed = PCodeSessionResults.build(tree: PCodeConversationTree(), trackedWork: [item])
        #expect(closed.checks.map(\.observed) == [nil, nil, nil])
        #expect(!closed.commandsLoaded)
        #expect(PCodeResultCard.checkStatusText(closed.checks[0], commandsLoaded: false) == "Reported")
    }

    @Test func aCheckNeverBorrowsAnotherCommandsExitStatus() throws {
        let item = try Self.workItem([["kind": "check", "value": "make lint", "label": ""]])
        func observed(_ command: String, failed: Bool = false) -> PCodeSessionResults.Check.Observed? {
            let run = Self.command(
                "c", command, status: failed ? .exitedNonZero : .succeeded, exitCode: failed ? 1 : 0, sequence: 1)
            return PCodeSessionResults.build(
                tree: PCodeConversationTree(), commands: [run], trackedWork: [item]).checks.first?.observed
        }
        #expect(observed("make lint") == .passed)
        #expect(observed("make lint", failed: true) == .failed(exitCode: 1))
        #expect(observed("(cd app && make lint && make docs)") == .passed)
        // Piped onward or followed by `||` or `;`: it ran, but exit 0 is not its own.
        #expect(observed("make lint | tail -5") == .ran)
        #expect(observed("make lint || true") == .ran)
        #expect(observed("make lint; echo done") == .ran)
        // A failing line only blames its last step.
        #expect(observed("make lint && make test", failed: true) == .ran)
        #expect(observed("make format && make lint", failed: true) == .failed(exitCode: 1))
        // The words inside another command, or a different invocation, are not the check.
        #expect(observed("echo make lint") == nil)
        #expect(observed("git commit -m \"make lint\"") == nil)
        #expect(observed("make lint-all") == nil)
        #expect(observed("make lint FIX=1") == nil)
        #expect(PCodeSessionResults.shellSteps("a 'b c' > out.txt 2>&1 | d").map(\.words) == [["a", "b c"], ["d"]])
    }

    private static func glance(
        _ pr: (state: PCodeBranchPR.State, checks: String)? = nil, merge: PCodeMergeState? = nil,
        lines: Bool = true
    ) -> PCodeWorkGlance? {
        var work = PCodeSessionResults.Work()
        if let pr {
            work.pullRequest = PCodeSessionResults.PullRequest(
                number: 412, title: "Tidy", url: nil, status: nil, state: pr.state,
                checksLabel: pr.checks, reviewLabel: "")
        }
        if lines {
            work.changes = PCodeSessionResults.LocalChanges(fileCount: 4, added: 120, removed: 38, mergeState: merge)
        }
        return PCodeWorkGlance(work: work)
    }

    @Test func theGlanceSaysWhereTheChangesStand() {
        #expect(PCodeWorkGlance(work: nil) == nil)
        #expect(Self.glance(lines: false) == nil)
        // While it works there are only the counts.
        let live = Self.glance()
        #expect(live?.lines == .init(files: 4, added: 120, removed: 38))
        #expect(live?.status == nil)

        #expect(Self.glance(merge: .merged(base: "main", pushed: true))?.status?.text == "Merged")
        #expect(Self.glance(merge: .merged(base: "main", pushed: false))?.status?.text == "Not pushed")
        #expect(Self.glance(merge: .uncommitted(base: "main"))?.status?.tone == .attention)

        // A pull request speaks for the changes in it.
        let merged = Self.glance((.merged, "Checks failed"), merge: .unmerged(base: "main"))
        #expect(merged?.status?.text == "#412 Merged")
        #expect(merged?.status?.tone == .good)
        // But not for edits made since.
        for state in [PCodeBranchPR.State.merged, .open] {
            let dirty = Self.glance((state, "Checks passed"), merge: .uncommitted(base: "main"))
            #expect(dirty?.status?.text == "Uncommitted")
            #expect(dirty?.status?.help.contains("#412") == true)
        }
        #expect(Self.glance((.open, "Checks passed"))?.status?.tone == .good)
        #expect(Self.glance((.open, "Checks pending"))?.status?.tone == .neutral)
        #expect(Self.glance((.open, "Checks: SUCCESS · Actions: FAILURE"))?.status?.tone == .bad)
        #expect(Self.glance((.open, "No checks reported"))?.status?.text == "#412 Open")
    }

    private static func created(_ number: Int, _ repo: String = "o/other", confirmed: Bool = true) -> PCodeCreatedPR {
        PCodeCreatedPR(
            repo: repo, number: number, url: URL(string: "https://github.com/\(repo)/pull/\(number)")!,
            isConfirmed: confirmed, startedAt: Date(timeIntervalSince1970: 1_790_000_000))
    }

    @Test func createdPullRequestsShowBesideTheStatusAndNeverDecideIt() throws {
        func work(_ prs: [PCodeCreatedPR], own: PCodeBranchPR? = nil, merge: PCodeMergeState? = nil) -> PCodeSessionResults.Work? {
            let status = PCodeCreatedPRs.Status(
                repo: "o/other", number: 1, title: "T", state: .merged, isDraft: false, createdAt: "", checks: "SUCCESS",
                reviews: "NONE")
            return PCodeSessionResults.build(
                tree: PCodeConversationTree(), branchPR: own, mergeState: merge,
                createdPRs: prs.map { .init($0, status: status) }).work
        }
        // On its own it is still worth showing.
        let alone = try #require(PCodeWorkGlance(work: work([Self.created(1)])))
        #expect(alone.lines == nil && alone.status == nil)
        #expect(alone.otherPullRequests == 1 && alone.otherPullRequestsText == nil)
        #expect(alone.accessibilityLabel == "1 pull request")
        #expect(PCodeWorkGlance(work: work([Self.created(1), Self.created(2)]))?.otherPullRequestsText == "2")

        // The branch's own is said once, however its link is written.
        let own = PCodeBranchPR(
            number: 69, title: "T", url: "https://github.com/O/Repo/pull/69", state: .open, isDraft: false,
            branch: "topic", base: "dev", checks: "NONE", reviews: "NONE")
        let both = try #require(work([Self.created(69, "o/repo"), Self.created(69)], own: own))
        #expect(both.otherCreatedPRs.map(\.repo) == ["o/other"])
        let glance = try #require(PCodeWorkGlance(work: both))
        #expect(glance.status?.text == "#69 Open")
        #expect(glance.otherPullRequestsText == "+1")

        // Uncommitted changes come first, and the mark stays.
        var dirty = both
        dirty.changes = .init(fileCount: 1, added: 1, removed: 0, mergeState: .uncommitted(base: "dev"))
        #expect(PCodeWorkGlance(work: dirty)?.status?.text == "Uncommitted")
        #expect(PCodeWorkGlance(work: dirty)?.otherPullRequestsText == "2")

        // One merged elsewhere doesn't make these changes merged.
        var elsewhere = try #require(work([Self.created(1)]))
        elsewhere.changes = .init(fileCount: 1, added: 1, removed: 0, mergeState: .unmerged(base: "dev"))
        #expect(PCodeWorkGlance(work: elsewhere)?.status?.text == "Not merged")
        #expect(elsewhere.pullRequest == nil)
    }

    @Test func createdPullRequestsAreReadFromTheSession() throws {
        let sessions = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-prs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: sessions) }
        try FileManager.default.createDirectory(
            at: sessions.appendingPathComponent("s1"), withIntermediateDirectories: true)
        #expect(PCodeCreatedPR.load(sessionID: "s1", sessions: sessions).isEmpty)
        try """
            {"repo":"o/r","number":8,"confirmed":false,"startedAt":100.5,"endedAt":101}
            {"repo":"o/r","number":9,"confirmed":true,"startedAt":200,"endedAt":201}
            {"repo":"O/R","number":8,"confirmed":true,"startedAt":300,"endedAt":301}
            {"repo":"o/..","number":1,"confirmed":true,"startedAt":1,"endedAt":2}
            {"repo":"o/r/x?y","number":1,"confirmed":true,"startedAt":1,"endedAt":2}
            {"repo":"o/r","numb
            """.write(to: sessions.appendingPathComponent("s1/pull-requests.jsonl"), atomically: true, encoding: .utf8)
        let found = PCodeCreatedPR.load(sessionID: "s1", sessions: sessions)
        #expect(found.map(\.number) == [9, 8])
        #expect(found.last?.isConfirmed == true)
        #expect(found.last?.startedAt == Date(timeIntervalSince1970: 100.5))
    }

    @MainActor @Test func createdPullRequestsAreAskedAboutByRepository() async throws {
        final class Fake: @unchecked Sendable {
            var status: Int32 = 0
            var calls: [[String]] = []
        }
        let fake = Fake()
        @Sendable func row(_ repo: String, _ number: Int, _ createdAt: String) -> String {
            #"{"repo":"\#(repo)","number":\#(number),"title":"T","state":"OPEN","isDraft":false,"createdAt":"\#(createdAt)","checks":"FAILURE","reviews":"NONE"}"#
        }
        let store = PCodeCreatedPRs(
            run: { args, _ in
                fake.calls.append(args)
                return (fake.status, [
                    "direnv: loading", row(args[2], 1, "2020-01-01T00:00:00Z"), row(args[2], 2, "2030-01-01T00:00:00Z"),
                ].joined(separator: "\n"))
            },
            trusted: { $0 == "/p" })
        #expect(PCodeWorkWatch.CreatedCheck(
            project: "/p", sessionID: "b", created: .init(sessionID: "a", prs: [Self.created(1)])).created.isEmpty)
        let prs = [
            Self.created(2), Self.created(1, "o/two", confirmed: false), Self.created(2, "o/two", confirmed: false),
            Self.created(3, "o/two"),
        ]

        await store.refreshIfDue(prs, project: "/untrusted")
        #expect(fake.calls.isEmpty)
        #expect(store.shown(prs, project: "/untrusted").allSatisfy { $0.isUnavailable })
        // One that may be older waits for GitHub's answer.
        #expect(store.shown(prs, project: "/p").map(\.id) == [prs[0], prs[3]].map(\.id))
        #expect(store.shown(prs, project: "/untrusted").count == 4)

        await store.refreshIfDue(prs, project: "/p")
        #expect(Set(fake.calls) == [
            ["--session-pr-status", "/p", "o/other", "2"], ["--session-pr-status", "/p", "o/two", "1", "2", "3"],
        ])
        // The unconfirmed one made long before the command was only found by it.
        let shown = store.shown(prs, project: "/p")
        #expect(shown.map(\.id) == [prs[0], prs[2], prs[3]].map(\.id))
        #expect(shown.map(\.isUnavailable) == [false, false, true])
        #expect(shown.first?.checksLabel == "Checks failed" && shown.first?.reviewLabel == "")

        await store.refreshIfDue(prs, project: "/p")
        #expect(fake.calls.count == 2)
        fake.status = 1
        await store.refreshIfDue(prs, project: "/p", now: Date().addingTimeInterval(61))
        #expect(fake.calls.count == 4)
        #expect(store.shown(prs, project: "/p") == shown)
    }

    @Test func theGlanceSaysHowOldAnOpenPullRequestIs() {
        let now = Date()
        func status(_ state: PCodeBranchPR.State, hours: Double) -> PCodeWorkGlance.Status? {
            var work = PCodeSessionResults.Work()
            work.pullRequest = .init(
                number: 12, title: "Fix", url: nil, status: nil, state: state, checksLabel: "Checks passed",
                reviewLabel: "", checkedAt: now.addingTimeInterval(-hours * 3600))
            return PCodeWorkGlance(work: work, now: now)?.status
        }
        #expect(status(.open, hours: 0.1)?.text == "#12 Checks")
        #expect(status(.open, hours: 5)?.text == "#12 Checks · 5h ago")
        // Old news isn't good news.
        #expect(status(.open, hours: 5)?.tone == .neutral)
        #expect(status(.open, hours: 72)?.text == "#12 Checks · 3d ago")
        #expect(status(.merged, hours: 72)?.text == "#12 Merged")
    }

    @Test @MainActor func onlyAnOpenPullRequestCarriesOverToTheNextCommit() throws {
        func entry(_ state: PCodeBranchPR.State) -> PCodeBranchPRs.Entry {
            PCodeBranchPRs.Entry(
                checkout: "refs/heads/topic 1",
                pr: PCodeBranchPR(
                    number: 7, title: "T", url: "", state: state, isDraft: false, branch: "topic", base: "main",
                    checks: "SUCCESS", reviews: "APPROVED"),
                checkedAt: Date(), attemptedAt: Date())
        }
        func carried(_ state: PCodeBranchPR.State, to new: String) -> PCodeBranchPRs.Entry? {
            PCodeWorkWatch.carriedOver(entry(state), from: "refs/heads/topic 1", to: new)
        }
        let open = try #require(carried(.open, to: "refs/heads/topic 2"))
        #expect(open.pr?.number == 7)
        // Not with what was said of the commit before.
        #expect(open.pr?.checks == "" && open.pr?.reviews == "")
        #expect(carried(.open, to: "refs/heads/other 2") == nil)
        #expect(carried(.merged, to: "refs/heads/topic 2") == nil)

        // GitHub couldn't be asked: the open one stays up. Once it answers, that answer wins.
        func shown(_ checkedAt: Date?) -> PCodeBranchPRs.Entry? {
            PCodeWorkWatch.shown(
                PCodeBranchPRs.Entry(checkout: "refs/heads/topic 2", pr: nil, checkedAt: checkedAt, attemptedAt: Date()),
                carrying: entry(.open), from: "refs/heads/topic 1", to: "refs/heads/topic 2")
        }
        #expect(shown(nil)?.pr?.number == 7)
        #expect(shown(Date())?.pr == nil)
    }

    @Test func theLiveLineNamesTheStepInFlight() {
        func step(_ status: String) -> PCodePlanItem {
            PCodePlanItem(id: status, content: "Fix it", status: status, activeForm: "Fixing it", size: nil)
        }
        #expect(PCodePlanProgress.liveLabel([step("completed"), step("in_progress")]) == "· Fixing it · 1/2")
        #expect(PCodePlanProgress.liveLabel([step("completed"), step("pending")]) == nil)
        #expect(PCodePlanProgress.liveLabel([]) == nil)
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

        #expect(PCodeSessionResults.answers(in: tree).dropFirst().map(\.id) == ["t2", "t1"])
        #expect(PCodeSessionResults.answers(in: tree).dropFirst().map(\.turnNumber) == [2, 1])
        #expect(PCodeSessionResults.answers(in: tree).dropFirst().allSatisfy { !$0.isHead && $0.canBranch && $0.canFork })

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








}
