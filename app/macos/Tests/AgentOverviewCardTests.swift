import Foundation
import Testing
@testable import Pcode

@MainActor
struct AgentOverviewCardTests {
    @Test func directMessagesAvoidDuplicateSubmissionsAndKeepFailedDrafts() {
        let agent = InspectorAgentItem(id: "call", workerID: " w2 ", role: "Review")
        let steering = AgentOverviewSteering()
        var requests: [[String]] = []
        var complete: ((Result<String, Error>) -> Void)?
        let actions = InspectorActions(manageWorker: { verb, worker, text, done in
            requests.append([verb, worker, text])
            complete = done
        })
        steering.draft = "  \n"
        steering.submit(agent, actions: actions)
        steering.draft = "  Check warnings  "
        steering.submit(agent, actions: actions)
        steering.submit(agent, actions: actions)
        #expect(requests == [["message", "w2", "Check warnings"]])
        #expect(steering.busy)
        complete?(.failure(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Offline"])))
        #expect(!steering.busy)
        #expect(steering.error == "Offline")
        #expect(steering.draft == "  Check warnings  ")
        steering.submit(agent, actions: actions)
        #expect(steering.error == nil)
        complete?(.success("Queued"))
        #expect(steering.draft.isEmpty)
        #expect(requests.count == 2)
    }

    @Test func answersRouteByQuestionOrStatusButNeverToFinishedWorkers() {
        let steering = AgentOverviewSteering()
        var verbs: [String] = []
        let actions = InspectorActions(manageWorker: { verb, _, _, done in
            verbs.append(verb)
            done(.success("OK"))
        })
        for status in [InspectorAgentItem.Status.waiting, .running, .completed] {
            let agent = InspectorAgentItem(
                id: "call", workerID: "w1", role: "Review", status: status,
                pendingQuestion: status == .running ? "Continue?" : nil)
            steering.draft = "Yes"
            steering.submit(agent, actions: actions)
        }
        #expect(verbs == ["answer", "answer"])
        #expect(steering.draft == "Yes")
    }

    @Test func nestedWorkersAndUnavailableRPCUseMainComposer() {
        let steering = AgentOverviewSteering()
        var prompts: [String] = []
        let nested = InspectorAgentItem(id: "child", workerID: "w1.2", role: "Review", status: .waiting)
        let root = InspectorAgentItem(id: "root", workerID: "w1", role: "Plan")
        steering.draft = "Continue"
        steering.submit(nested, actions: InspectorActions(
            prefillWorkerAction: { prompts.append($0) },
            manageWorker: { _, _, _, _ in Issue.record("Nested worker reached top-level RPC") }))
        #expect(steering.draft.isEmpty)
        steering.draft = "Pause"
        steering.submit(root, actions: InspectorActions(prefillWorkerAction: { prompts.append($0) }))
        #expect(prompts == ["Answer worker w1.2 (Review): Continue", "Message worker w1 (Plan): Pause"])
        #expect(steering.draft.isEmpty)
    }

    @Test func compactMetadataFallsBackPastEmptyModels() {
        // Empty model strings fall back to worker ID or metadata rather than returning "".
        #expect(AgentOverviewCard.compactMetadataText(model: "", workerID: "w2", fallback: "meta") == "w2")
        #expect(AgentOverviewCard.compactMetadataText(model: "", workerID: "", fallback: "meta") == "meta")
        #expect(AgentOverviewCard.compactMetadataText(
            model: "anthropic:claude-sonnet-4-6", workerID: "w2", fallback: "meta") == "Anthropic: Sonnet 4.6")
    }
}
