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

    /// A history ending inside an open turn that delegated is applied to the worker store
    /// with the Inspector shut, so the strip has its agents after the app attaches mid-turn.
    /// Settled histories stay deferred.
    @Test func onlyAnOpenLatestMainTurnHydratesSubAgentsWithInspectorShut() {
        let completed: [PCodeHostEvent] = [
            .turnStarted(prompt: "one", isSide: false, runID: "r1"),
            .toolStarted(callID: "d0", parentCallID: "", name: "delegate_task", detail: "old", command: "", purpose: ""),
            .turnEnded(status: .complete),
        ]
        let backgroundWorkerStillActive: [PCodeHostEvent] = completed + [
            .workerStatus(
                callID: "d0", workerID: "w1", question: "Proceed?", answered: false,
                status: "waiting", fallback: nil, tokens: nil, review: nil,
                workspace: nil, model: nil, lead: nil, reason: nil),
        ]
        let backgroundWorkerFinished: [PCodeHostEvent] = backgroundWorkerStillActive + [
            .workerStatus(
                callID: "d0", workerID: "w1", question: nil, answered: true,
                status: "done", fallback: nil, tokens: nil, review: nil,
                workspace: nil, model: nil, lead: nil, reason: nil),
        ]
        let openWithSubAgent: [PCodeHostEvent] = [
            .turnStarted(prompt: "one", isSide: false, runID: "r1"),
            .toolStarted(callID: "d0", parentCallID: "", name: "delegate_task", detail: "live", command: "", purpose: ""),
        ]
        let openWithoutSubAgent: [PCodeHostEvent] = completed + [
            .turnStarted(prompt: "two", isSide: false, runID: "r2"),
            .toolStarted(callID: "c1", parentCallID: "", name: "shell", detail: "make test", command: "make test", purpose: ""),
        ]
        #expect(!PCodeSessionPane.latestOpenTurnHasSubAgents(completed))
        #expect(PCodeSessionPane.latestOpenTurnHasSubAgents(backgroundWorkerStillActive))
        #expect(!PCodeSessionPane.latestOpenTurnHasSubAgents(backgroundWorkerFinished))
        #expect(PCodeSessionPane.latestOpenTurnHasSubAgents(openWithSubAgent))
        #expect(!PCodeSessionPane.latestOpenTurnHasSubAgents(openWithoutSubAgent))
        // A completed side turn while the main turn is still open does not close the main turn.
        #expect(PCodeSessionPane.latestOpenTurnHasSubAgents(openWithSubAgent + [
            .turnStarted(prompt: "aside", isSide: true, runID: "s1"),
            .turnEnded(status: .complete),
        ]))
        #expect(PCodeSessionPane.latestOpenTurnHasSubAgents(openWithoutSubAgent + [
            .toolStarted(callID: "d1", parentCallID: "", name: "delegate_task", detail: "new", command: "", purpose: ""),
        ]))
        #expect(!PCodeSessionPane.latestOpenTurnHasSubAgents([]))
    }

    @Test func hostStatusSplitsIntoPhaseAndTarget() {
        var state = PCodeHostClientState()
        state.promptState = "running"
        state.promptKind = "user"
        state.status = "Running command · running the test suite…"
        #expect(state.phase == "Running command")
        #expect(state.phaseTarget == "running the test suite")
        state.status = "Waiting for model…"
        #expect(state.phaseTarget.isEmpty)
        // A `!command` or an idle session has no tool target.
        state.status = "Reading · acme/orders.py…"
        state.promptKind = "command"
        #expect(state.phaseTarget.isEmpty)
        state.promptKind = "user"
        state.promptState = ""
        #expect(state.phaseTarget.isEmpty)
    }

    @Test func activityStripDetailPrioritizesWorkerQuestionsAndShowsTheToolTarget() {
        func detail(
            busy: Bool = true, phase: String = "Running command", hostPhase: String = "Running command",
            target: String = "", questions: Int = 0
        ) -> PCodeActivityStripDetail? {
            PCodeActivityStripDetail.detail(
                busy: busy, phase: phase, hostPhase: hostPhase, target: target, workerQuestions: questions)
        }
        #expect(detail(busy: false, target: "swift test", questions: 1) == nil)
        #expect(detail(phase: "Waiting for 2 sub-agents", hostPhase: "Waiting for 2 sub-agents", questions: 1)
            == .workerQuestions(1))
        #expect(PCodeActivityStripDetail.workerQuestions(1).text == "1 needs your answer")
        #expect(PCodeActivityStripDetail.workerQuestions(2).text == "2 need your answer")

        // Worker questions beat the tool's target.
        #expect(detail(target: "swift test", questions: 2) == .workerQuestions(2))

        // The target shows beside the host's own phase: first line only, bounded.
        #expect(detail(target: "pytest tests/test_a.py\necho done") == .target("pytest tests/test_a.py"))
        #expect(detail(target: "") == nil)
        // Not beside a phase the strip worded itself.
        #expect(detail(phase: "Working with 2 agents", target: "pytest") == nil)
        #expect(detail(phase: "Waiting for approval", target: "rm -rf build") == nil)

        let long = String(repeating: "a", count: PCodeActivityStripDetail.targetLimit + 20)
        if case .target(let shown) = detail(target: long) {
            #expect(shown.count == PCodeActivityStripDetail.targetLimit)
            #expect(shown.hasSuffix("…"))
        } else {
            Issue.record("Expected a truncated target")
        }
    }

    @Test func bottomStripWorkerSummaryStepsAsideWhenActiveAgentsStripIsVisible() {
        let activeWorker = Self.agent(id: "w1", status: .running, turnIndex: 2)
        let oldFinishedWorker = Self.agent(id: "w0", status: .completed, turnIndex: 1)

        #expect(PCodeActiveAgents.hasEntries(agents: [activeWorker], currentTurnIndex: 2))
        #expect(!PCodeActiveAgents.hasEntries(agents: [oldFinishedWorker], currentTurnIndex: 2))
        #expect(PCodeActiveAgents.hasEntries(agents: [oldFinishedWorker], currentTurnIndex: 1))

        // Hidden in Activity while the top Active Agents strip already shows the team.
        #expect(!PCodeActivityStripDetail.showsWorkerSummary(
            busy: true, hasWorkerActivity: true, activeAgentsStripVisible: true))
        // Visible in Results (and non-switching panes like Conductor/Peek) where the top strip is absent.
        #expect(PCodeActivityStripDetail.showsWorkerSummary(
            busy: true, hasWorkerActivity: true, activeAgentsStripVisible: false))
        #expect(!PCodeActivityStripDetail.showsWorkerSummary(
            busy: false, hasWorkerActivity: true, activeAgentsStripVisible: false))
        #expect(!PCodeActivityStripDetail.showsWorkerSummary(
            busy: true, hasWorkerActivity: false, activeAgentsStripVisible: false))
    }
}
