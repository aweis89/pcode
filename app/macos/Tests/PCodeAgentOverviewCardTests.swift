import Foundation
import Testing
@testable import Ghostty

@MainActor
struct PCodeAgentOverviewCardTests {
    @Test func directMessagesAvoidDuplicateSubmissionsAndKeepFailedDrafts() {
        let agent = PCodeInspectorAgentItem(id: "call", workerID: " w2 ", role: "Review")
        let steering = PCodeAgentOverviewSteering()
        var requests: [[String]] = []
        var complete: ((Result<String, Error>) -> Void)?
        let actions = PCodeInspectorActions(manageWorker: { verb, worker, text, done in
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
        let steering = PCodeAgentOverviewSteering()
        var verbs: [String] = []
        let actions = PCodeInspectorActions(manageWorker: { verb, _, _, done in
            verbs.append(verb)
            done(.success("OK"))
        })
        for status in [PCodeInspectorAgentItem.Status.waiting, .running, .completed] {
            let agent = PCodeInspectorAgentItem(
                id: "call", workerID: "w1", role: "Review", status: status,
                pendingQuestion: status == .running ? "Continue?" : nil)
            steering.draft = "Yes"
            steering.submit(agent, actions: actions)
        }
        #expect(verbs == ["answer", "answer"])
        #expect(steering.draft == "Yes")
    }

    @Test func nestedWorkersAndUnavailableRPCUseMainComposer() {
        let steering = PCodeAgentOverviewSteering()
        var prompts: [String] = []
        let nested = PCodeInspectorAgentItem(id: "child", workerID: "w1.2", role: "Review", status: .waiting)
        let root = PCodeInspectorAgentItem(id: "root", workerID: "w1", role: "Plan")
        steering.draft = "Continue"
        steering.submit(nested, actions: PCodeInspectorActions(
            prefillWorkerAction: { prompts.append($0) },
            manageWorker: { _, _, _, _ in Issue.record("Nested worker reached top-level RPC") }))
        #expect(steering.draft.isEmpty)
        steering.draft = "Pause"
        steering.submit(root, actions: PCodeInspectorActions(prefillWorkerAction: { prompts.append($0) }))
        #expect(prompts == ["Answer worker w1.2 (Review): Continue", "Message worker w1 (Plan): Pause"])
        #expect(steering.draft.isEmpty)
    }

    @Test func naturalHeightAndLiveQuantizationStayCalmAndExact() {
        #expect(PCodeAgentOverviewCard.naturalHeight(header: 0, content: 100, footer: 0, folded: false) == 0)
        #expect(PCodeAgentOverviewCard.naturalHeight(header: 32, content: 0, footer: 0, folded: false) == 0)
        #expect(PCodeAgentOverviewCard.naturalHeight(header: 32, content: 120, footer: 0, folded: true) == 32)
        #expect(PCodeAgentOverviewCard.naturalHeight(header: 32, content: 120, footer: 40, folded: false) == 193)

        // Live streaming heights respect the 64pt floor, step in 48pt chunks, and never shrink.
        let first = PCodeAgentOverviewCard.quantizedLiveHeight(20, previous: 0)
        #expect(first == PCodeAgentOverviewCard.minimumLiveContentHeight)
        let grown = PCodeAgentOverviewCard.quantizedLiveHeight(100, previous: first)
        #expect(grown == 144)
        #expect(PCodeAgentOverviewCard.quantizedLiveHeight(50, previous: grown) == grown)

        // Empty model strings fall back to worker ID or metadata rather than returning "".
        #expect(PCodeAgentOverviewCard.compactMetadataText(model: "", workerID: "w2", fallback: "meta") == "w2")
        #expect(PCodeAgentOverviewCard.compactMetadataText(model: "", workerID: "", fallback: "meta") == "meta")
        #expect(PCodeAgentOverviewCard.compactMetadataText(
            model: "anthropic:claude-sonnet-4-6", workerID: "w2", fallback: "meta") != "w2")
    }
}
