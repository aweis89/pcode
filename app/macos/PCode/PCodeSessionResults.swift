import Foundation

/// What a session's Results view shows (`dev/session-display.md`), as a value built from the
/// stores the rest of the app already keeps: the conversation tree, the plan, the review
/// item, the attention flag and the sub-agents. It holds no state of its own, and reads no
/// AppKit, so it can be built and checked without a window.
struct PCodeSessionResults: Equatable {
    /// One finished answer, named by the prompt that produced it.
    struct Answer: Identifiable, Equatable {
        /// The turn that wrote it.
        let id: String
        /// The turn whose prompt row the transcript can scroll to: `id`, or for a
        /// continuation the turn the user started.
        let transcriptTurnID: String
        /// The originating prompt, on one line.
        let title: String
        /// The model's own Markdown, never a summary of it.
        let markdown: String
        let endedAt: Date?
        /// Written by a turn the session continued on its own (a worker reported back).
        let isContinuation: Bool
    }

    /// Something only the user can move forward. Each case maps onto an existing action.
    enum NeedsYou: Identifiable, Equatable {
        case attention(PCodeSessionAttention)
        case approval(title: String, message: String)
        case workerQuestion(agentID: String, worker: String, question: String)
        /// Work that is ready for review or blocked (`PCodeWorkSnapshot.Status.needsAction`).
        case work(status: PCodeWorkSnapshot.Status, reason: String)

        var id: String {
            switch self {
            case .attention(let attention): return "attention-\(attention.id)"
            case .approval: return "approval"
            case .workerQuestion(let agentID, _, _): return "worker-\(agentID)"
            case .work: return "work"
            }
        }
    }

    struct PullRequest: Equatable {
        let number: Int
        let title: String
        let url: URL?
        let status: PCodeWorkSnapshot.Status
        let checksLabel: String
        let reviewLabel: String
    }

    struct LocalChanges: Equatable {
        let fileCount: Int
        let added: Int
        let removed: Int
    }

    /// The work associated with the session. Verified state only: what GitHub and git report.
    struct Work: Equatable {
        var pullRequest: PullRequest?
        var branch = ""
        /// A change the existing review sheet can open (`showReview(sessionID:)`).
        var canReview = false
        var changes: LocalChanges?
    }

    /// Why the newest turn has no answer of its own.
    enum Pending: Equatable {
        /// A turn is running: Results never shows a half-written message as the answer.
        case working
        /// The newest turn ended without a final answer (failed, cancelled, interrupted, or
        /// its last message was followed by more tool calls).
        case noAnswer(PCodeConversationTurnNode.Status)
    }

    var needsYou: [NeedsYou] = []
    var work: Work?
    /// The newest finished answer; while a turn runs, the one before it.
    var latest: Answer?
    /// Older finished answers, newest first.
    var previous: [Answer] = []
    var pending: Pending?
    /// Plan steps the model marked completed. Its claim, not verified state.
    var completedSteps: [PCodePlanItem] = []
    /// Plan steps not yet done: pending, in progress or blocked.
    var remainingSteps: [PCodePlanItem] = []
    var cancelledStepCount = 0

    var hasAnswers: Bool { latest != nil }

    var isEmpty: Bool {
        needsYou.isEmpty && work == nil && latest == nil && pending == nil
            && completedSteps.isEmpty && remainingSteps.isEmpty
    }

    // MARK: Building

    /// - Parameters:
    ///   - isRunning: the pane's own activity (running or waiting on the user), which is
    ///     the truth for "a turn is in flight"; the tree only learns it from live events.
    ///   - review: `workspace.reviewItems[sessionID]`.
    ///   - reviewable: the review sheet can open on that item right now.
    static func build(
        tree: PCodeConversationTree,
        plan: [PCodePlanItem] = [],
        isRunning: Bool = false,
        review: PCodeWorkSnapshot? = nil,
        reviewable: Bool = false,
        attention: PCodeSessionAttention? = nil,
        approval: (title: String, message: String)? = nil,
        agents: [PCodeInspectorAgentItem] = [],
        changes: [PCodeFileDiff] = []
    ) -> PCodeSessionResults {
        var results = PCodeSessionResults()

        let answers = answers(in: tree)
        results.latest = answers.first
        results.previous = Array(answers.dropFirst())
        results.pending = pending(in: tree, isRunning: isRunning)

        if let attention { results.needsYou.append(.attention(attention)) }
        if let approval {
            results.needsYou.append(.approval(title: approval.title, message: approval.message))
        }
        for agent in agents {
            guard let question = agent.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !question.isEmpty, agent.isActive else { continue }
            results.needsYou.append(.workerQuestion(
                agentID: agent.id, worker: workerLabel(agent), question: question))
        }
        if let review, review.status.needsAction {
            results.needsYou.append(.work(status: review.status, reason: review.reason))
        }

        results.work = work(review: review, reviewable: reviewable, changes: changes)

        for step in plan {
            switch PCodePlanProgress.Status(step.status) {
            case .completed: results.completedSteps.append(step)
            case .cancelled: results.cancelledStepCount += 1
            case .pending, .inProgress, .blocked: results.remainingSteps.append(step)
            }
        }
        return results
    }

    /// The finished answers on the active branch, newest first. Side (`/btw`) turns and
    /// compactions are not answers to the session's own prompts and are left out.
    ///
    /// The source is `PCodeConversationTurnNode.finalAnswer`, which applies the transcript's
    /// own rule for the row it gives the copy button, rather than `response` (the last
    /// message of any turn, finished or not).
    static func answers(in tree: PCodeConversationTree) -> [Answer] {
        var found: [Answer] = []
        var origin: (id: String, prompt: String)?
        for id in tree.activePath() {
            guard let node = tree.nodesByID[id], node.kind == .turn, !node.isSide else { continue }
            if !node.continuation || origin == nil {
                origin = (node.id, node.prompt)
            }
            guard let markdown = node.finalAnswer else { continue }
            let prompt = node.continuation ? (origin?.prompt ?? node.prompt) : node.prompt
            let title = PCodeConversationTurnNode.singleLineExcerpt(prompt, limit: 160)
            found.append(Answer(
                id: node.id,
                transcriptTurnID: node.continuation ? (origin?.id ?? node.id) : node.id,
                title: title.isEmpty ? "Untitled prompt" : title,
                markdown: markdown,
                endedAt: node.endedAt,
                isContinuation: node.continuation))
        }
        return found.reversed()
    }

    /// Whether the session has anything for Results to lead with. `lenient` counts the
    /// newest turn's last message before the tree has seen the turn complete: at the moment
    /// a turn ends the pane's activity can flip ahead of the journal re-read.
    static func hasAnswer(in tree: PCodeConversationTree, lenient: Bool = false) -> Bool {
        let turns = mainTurns(in: tree)
        if turns.contains(where: { $0.finalAnswer != nil }) { return true }
        guard lenient, let last = turns.last else { return false }
        return !last.toolAfterResponse && last.status != .failed && last.status != .cancelled
            && !last.response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// As the inspector names a worker: its id, else its role.
    private static func workerLabel(_ agent: PCodeInspectorAgentItem) -> String {
        let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !workerID.isEmpty { return workerID }
        let role = agent.role.trimmingCharacters(in: .whitespacesAndNewlines)
        return role.isEmpty ? agent.id : role
    }

    private static func mainTurns(in tree: PCodeConversationTree) -> [PCodeConversationTurnNode] {
        tree.activePath().compactMap { tree.nodesByID[$0] }.filter { $0.kind == .turn && !$0.isSide }
    }

    private static func pending(in tree: PCodeConversationTree, isRunning: Bool) -> Pending? {
        if isRunning { return .working }
        guard let last = mainTurns(in: tree).last, last.finalAnswer == nil else { return nil }
        return .noAnswer(last.status)
    }

    private static func work(
        review: PCodeWorkSnapshot?, reviewable: Bool, changes: [PCodeFileDiff]
    ) -> Work? {
        var work = Work()
        if let review {
            work.branch = review.branch
            work.canReview = reviewable
            if review.source == .pullRequest, review.number > 0 {
                work.pullRequest = PullRequest(
                    number: review.number,
                    title: review.title,
                    url: review.prURL,
                    status: review.status,
                    checksLabel: review.checksLabel,
                    reviewLabel: review.githubReviewLabel)
            }
        }
        if !changes.isEmpty {
            work.changes = LocalChanges(
                fileCount: changes.count,
                added: changes.reduce(0) { $0 + $1.added },
                removed: changes.reduce(0) { $0 + $1.removed })
        }
        guard work.pullRequest != nil || work.changes != nil || work.canReview else { return nil }
        return work
    }
}
