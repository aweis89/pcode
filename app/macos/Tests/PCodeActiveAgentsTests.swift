import Foundation
import Testing
@testable import Ghostty

struct PCodeActiveAgentsTests {
    private static func agent(
        id: String,
        title: String = "worker",
        purpose: String? = nil,
        status: PCodeInspectorAgentItem.Status = .running,
        phase: String = "Working",
        startedAt: Date? = Date(timeIntervalSinceNow: -10),
        elapsed: TimeInterval? = nil,
        question: String? = nil,
        turnIndex: Int? = 1,
        sequence: Int = 1,
        model: String? = nil,
        livePlan: [PCodePlanItem] = []
    ) -> PCodeInspectorAgentItem {
        PCodeInspectorAgentItem(
            id: id,
            parentAgentID: nil,
            workerID: id,
            role: purpose ?? title,
            detail: purpose ?? title,
            activityPhase: phase,
            model: model,
            livePlan: livePlan,
            status: status,
            startedAt: startedAt,
            elapsedSeconds: elapsed,
            nestedCalls: [],
            reportMarkdown: "",
            pendingQuestion: question,
            sequence: sequence,
            createdSequence: sequence,
            turnIndex: turnIndex)
    }

    @Test @MainActor func hiddenWhenCurrentTurnHasNoWorkers() {
        let empty = PCodeActiveAgents.build(agents: [], currentTurnIndex: 1, mainBusy: true, mainPhase: "Generating")
        #expect(!empty.isVisible)
        #expect(empty.entries.isEmpty)

        // Finished workers from an earlier turn do not show on a new turn.
        let earlier = Self.agent(id: "w1", status: .completed, elapsed: 4, turnIndex: 1)
        let nextTurn = PCodeActiveAgents.build(
            agents: [earlier], currentTurnIndex: 2, mainBusy: true, mainPhase: "Generating")
        #expect(!nextTurn.isVisible)
    }

    @Test @MainActor func ordersMainThenWaitingThenRunningAndCollapsesFinished() {
        let done = Self.agent(id: "w1", purpose: "survey code", status: .completed, elapsed: 5, sequence: 1)
        let running = Self.agent(id: "w2", purpose: "run tests", status: .running, phase: "Running shell", sequence: 2)
        let asking = Self.agent(
            id: "w3", purpose: "migrate db", status: .running, phase: "Thinking",
            question: "Drop legacy column?", sequence: 3)
        let failed = Self.agent(id: "w4", purpose: "lint", status: .failed, elapsed: 2, sequence: 4)

        let collapsed = PCodeActiveAgents.build(
            agents: [done, running, asking, failed],
            currentTurnIndex: 1,
            mainBusy: true,
            mainPhase: "Waiting for 2 agents",
            mainStartedAt: Date(timeIntervalSinceNow: -20))

        #expect(collapsed.isVisible)
        #expect(collapsed.entries.map(\.id) == [PCodeActiveAgents.mainID, "w3", "w2"])
        #expect(collapsed.entries[0].title == "Main")
        #expect(collapsed.entries[0].operation == "Waiting for 2 agents")
        #expect(collapsed.entries[1].state == .waiting)
        #expect(collapsed.entries[1].operation == "Needs an answer")
        #expect(collapsed.entries[1].question == "Drop legacy column?")
        #expect(collapsed.questionCount == 1)
        #expect(collapsed.finishedCount == 2)
        #expect(collapsed.failedCount == 1)
        #expect(collapsed.finishedLabel == "1 done · 1 failed")

        // Expanding finished workers appends them after running ones in creation order.
        let expanded = PCodeActiveAgents.build(
            agents: [done, running, asking, failed],
            currentTurnIndex: 1,
            mainBusy: true,
            mainPhase: "Waiting for 2 agents",
            finishedExpanded: true)
        #expect(expanded.entries.map(\.id) == [PCodeActiveAgents.mainID, "w3", "w2", "w1", "w4"])
        #expect(expanded.entries[3].state == .done)
        #expect(expanded.entries[4].state == .failed)
    }

    @Test @MainActor func staysVisibleForCurrentTurnAfterTurnEndsAndResetsSelectionNextTurn() {
        let done = Self.agent(id: "w1", purpose: "audit api", status: .completed, elapsed: 6, turnIndex: 1, sequence: 1)
        let idleSameTurn = PCodeActiveAgents.build(
            agents: [done], currentTurnIndex: 1, mainBusy: false, selection: "w1")
        #expect(idleSameTurn.isVisible)
        #expect(idleSameTurn.entries.map(\.id) == [PCodeActiveAgents.mainID, "w1"])
        #expect(idleSameTurn.entries[0].state == .idle)
        #expect(idleSameTurn.entries[0].operation == "Idle")
        #expect(idleSameTurn.selectedID == "w1")
        #expect(idleSameTurn.selectedWorkerID == "w1")

        // Once the next turn starts, the old worker is gone and selection resets to Main.
        let ui = PCodeActiveAgentsUIState()
        ui.select("w1")
        ui.finishedExpanded = true
        let nextTurn = PCodeActiveAgents.build(
            agents: [done], currentTurnIndex: 2, mainBusy: true, mainPhase: "Thinking", selection: ui.selectedAgentID)
        #expect(!nextTurn.isVisible)
        #expect(nextTurn.selectedID == PCodeActiveAgents.mainID)
        #expect(nextTurn.selectedWorkerID == nil)

        ui.reconcile(with: nextTurn)
        #expect(ui.selectedAgentID == nil)
        #expect(!ui.finishedExpanded)
    }

    @Test @MainActor func runningWorkerIncludesActivePlanStepInOperation() {
        let step = PCodePlanItem(id: "s1", content: "Write tests", status: "in_progress", activeForm: "Writing tests", size: nil)
        let worker = Self.agent(
            id: "w1", purpose: "add tests", status: .running, phase: "Editing",
            turnIndex: 1, sequence: 1, livePlan: [step])
        let model = PCodeActiveAgents.build(agents: [worker], currentTurnIndex: 1, mainBusy: true)
        #expect(model.entries.last?.operation == "Editing · Writing tests")
    }

    @Test func runningCommandsTracksOnlyTopLevelForegroundCommands() {
        var commands = PCodeRunningCommands()
        // Nested and background commands are ignored.
        commands.apply(.toolStarted(
            callID: "nested", parentCallID: "w1", name: "shell", detail: "ls", command: "ls", purpose: ""))
        commands.apply(.toolStarted(
            callID: "bg", parentCallID: "", name: "shell", detail: "make watch", command: "make watch",
            purpose: "", isBackgroundJob: true))
        #expect(commands.only == nil)

        // One foreground command surfaces as `.only`.
        commands.apply(.toolStarted(
            callID: "c1", parentCallID: "", name: "shell", detail: "swift test", command: "swift test", purpose: ""))
        #expect(commands.only == "swift test")

        // A second concurrent foreground command clears `.only` (host shows "2 tools running").
        commands.apply(.toolStarted(
            callID: "c2", parentCallID: "", name: "shell", detail: "git status", command: "git status", purpose: ""))
        #expect(commands.only == nil)

        // Settling c1 leaves c2 as `.only`.
        commands.apply(.toolSummary(
            callID: "c1", parentCallID: "", name: "shell", detail: "swift test", command: "swift test",
            failed: false, elapsedSeconds: 1.0, error: "", result: "ok", isBackgroundJob: false))
        #expect(commands.only == "git status")

        // Turn end clears all running commands.
        commands.apply(.turnEnded(status: .complete))
        #expect(commands.only == nil)
    }

    @Test func activityStripDetailPrioritizesWorkerQuestionsAndShowsLoneCommand() {
        #expect(PCodeActivityStripDetail.detail(
            busy: false, phase: "Working", command: "swift test", workerQuestions: 1) == nil)
        #expect(PCodeActivityStripDetail.detail(
            busy: true, phase: "Waiting for 2 agents", command: nil, workerQuestions: 1) == .workerQuestions(1))
        #expect(PCodeActivityStripDetail.workerQuestions(1).text == "1 needs your answer")
        #expect(PCodeActivityStripDetail.workerQuestions(2).text == "2 need your answer")

        // Worker questions beat a lone command.
        #expect(PCodeActivityStripDetail.detail(
            busy: true, phase: "Working", command: "swift test", workerQuestions: 2) == .workerQuestions(2))

        // Lone command shows on "Working", using only the first line and bounded to commandLimit.
        #expect(PCodeActivityStripDetail.detail(
            busy: true, phase: "Working", command: "pytest tests/test_a.py\necho done", workerQuestions: 0)
            == .command("pytest tests/test_a.py"))
        #expect(PCodeActivityStripDetail.detail(
            busy: true, phase: "Generating", command: "pytest", workerQuestions: 0) == nil)

        let longCmd = String(repeating: "a", count: PCodeActivityStripDetail.commandLimit + 20)
        if case .command(let shown) = PCodeActivityStripDetail.detail(
            busy: true, phase: "Working", command: longCmd, workerQuestions: 0)
        {
            #expect(shown.count == PCodeActivityStripDetail.commandLimit)
            #expect(shown.hasSuffix("…"))
        } else {
            Issue.record("Expected truncated command detail")
        }
    }
}
