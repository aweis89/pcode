import Foundation

/// A session's result (`dev/session-display.md`): what needs the user, the final answer, the
/// plan, and the session's work. A value built from stores the rest of the app already keeps:
/// the conversation tree, the plan, the review item, the attention flag, sub-agents, changes
/// and tracked work. No command shows unless the agent attached it to a work item as a check.
/// It holds no state of its own, and reads no AppKit, so it can be built and checked without a window.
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
        /// 1-based turn number on the active branch (used by Fork).
        let turnNumber: Int?
        /// True when this turn is the active branch's current head (Branch is a no-op at head).
        let isHead: Bool
        /// True for placeholder live turns not yet persisted to the journal.
        let isSyntheticLive: Bool

        init(
            id: String,
            transcriptTurnID: String,
            title: String,
            markdown: String,
            endedAt: Date? = nil,
            isContinuation: Bool = false,
            turnNumber: Int? = nil,
            isHead: Bool = false,
            isSyntheticLive: Bool = false
        ) {
            self.id = id
            self.transcriptTurnID = transcriptTurnID
            self.title = title
            self.markdown = markdown
            self.endedAt = endedAt
            self.isContinuation = isContinuation
            self.turnNumber = turnNumber
            self.isHead = isHead
            self.isSyntheticLive = isSyntheticLive
        }

        /// Whether "Branch from here" makes sense for this turn (caller also checks not running).
        var canBranch: Bool { !isHead && !isSyntheticLive }
        /// Whether "Fork session from here" makes sense for this turn.
        var canFork: Bool { !isSyntheticLive }
    }

    struct PullRequest: Equatable {
        let number: Int
        let title: String
        let url: URL?
        let status: PCodeWorkSnapshot.Status
        let branch: String
        let base: String
        let checksLabel: String
        let reviewLabel: String
        let checkedAt: Date?

        init(
            number: Int,
            title: String,
            url: URL?,
            status: PCodeWorkSnapshot.Status,
            branch: String = "",
            base: String = "",
            checksLabel: String,
            reviewLabel: String,
            checkedAt: Date? = nil
        ) {
            self.number = number
            self.title = title
            self.url = url
            self.status = status
            self.branch = branch
            self.base = base
            self.checksLabel = checksLabel
            self.reviewLabel = reviewLabel
            self.checkedAt = checkedAt
        }

        /// `branch → base` when both exist, else `branch`.
        var branchSummary: String {
            if !branch.isEmpty && !base.isEmpty {
                return "\(branch) → \(base)"
            }
            return branch
        }
    }

    struct ChangedFile: Identifiable, Equatable {
        let id: String
        let path: String
        let absolutePath: String?
        let kind: PCodeFileChangeKind
        let added: Int
        let removed: Int
    }

    struct LocalChanges: Equatable {
        let fileCount: Int
        let added: Int
        let removed: Int
        let files: [ChangedFile]

        init(fileCount: Int, added: Int, removed: Int, files: [ChangedFile] = []) {
            self.fileCount = fileCount
            self.added = added
            self.removed = removed
            self.files = files
        }
    }

    /// The primary git/PR work associated with the session. Verified state only: what GitHub
    /// and git report. Kept cleanly modular so tracked work items can slot beside it.
    struct Work: Equatable {
        var pullRequest: PullRequest?
        var branch = ""
        var base = ""
        /// A change the existing review sheet can open (`showReview(sessionID:)`).
        var canReview = false
        var changes: LocalChanges?

        var branchSummary: String {
            if !branch.isEmpty && !base.isEmpty {
                return "\(branch) → \(base)"
            }
            return branch
        }
    }

    /// A completion check the agent attached to a tracked work item (an artifact of kind
    /// `check` whose value is the command). The agent names the criterion; `observed` is what
    /// the app saw that command do, and stays nil when it never saw it run. Commands the
    /// agent did not attach never show in a result.
    struct Check: Identifiable, Equatable {
        enum Observed: Equatable {
            case running
            case passed
            case failed(exitCode: Int?)

            var label: String {
                switch self {
                case .running: return "Running"
                case .passed: return "Passed"
                case .failed(let exitCode): return exitCode.map { "Failed (exit \($0))" } ?? "Failed"
                }
            }
        }

        let id: String
        let workItemID: String
        let label: String
        let command: String
        let observed: Observed?
        let elapsedSeconds: Double?
    }

    /// Why the newest turn has no answer of its own.
    enum Pending: Equatable {
        /// A turn is running: a half-written message is never shown as the answer.
        case working
        /// The newest turn ended without a final answer (failed, cancelled, interrupted, or
        /// its last message was followed by more tool calls).
        case noAnswer(PCodeConversationTurnNode.Status)
    }

    var work: Work?
    var trackedWork: [PCodeTrackedWorkItem] = []
    /// Agent-attached completion checks, in work item and attachment order.
    var checks: [Check] = []
    /// The session's command history was there to check against, so a check with no
    /// observed result was not seen to run (rather than nothing being known about it).
    var commandsLoaded = false
    /// The newest finished answer; while a turn runs, the one before it.
    var latest: Answer?
    var pending: Pending?
    /// Plan steps the model marked completed. Its claim, not verified state.
    var completedSteps: [PCodePlanItem] = []
    /// Plan steps not yet done: pending, in progress or blocked.
    var remainingSteps: [PCodePlanItem] = []
    var cancelledStepCount = 0

    var hasPlan: Bool { !completedSteps.isEmpty || !remainingSteps.isEmpty }

    /// Something to show under the answer: session work, tracked outcomes or a plan.
    var hasOutcome: Bool { work != nil || !trackedWork.isEmpty || hasPlan }

    var isEmpty: Bool {
        latest == nil && pending == nil && !hasOutcome
    }

    func checks(for item: PCodeTrackedWorkItem) -> [Check] {
        checks.filter { $0.workItemID == item.id }
    }

    // MARK: Building

    /// - Parameters:
    ///   - isRunning: the pane's own activity (running or waiting on the user), which is
    ///     the truth for "a turn is in flight"; the tree only learns it from live events.
    ///   - review: `workspace.reviewItems[sessionID]?.snapshot`.
    ///   - reviewCheckedAt: `workspace.reviewItems[sessionID]?.checkedAt`.
    ///   - reviewable: the review sheet can open on that item right now.
    ///   - commands: `pane.commandsStore.commands`, read only to give an attached check its
    ///     observed result. Nil where no command history is loaded (a closed session).
    static func build(
        tree: PCodeConversationTree,
        plan: [PCodePlanItem] = [],
        isRunning: Bool = false,
        review: PCodeWorkSnapshot? = nil,
        reviewCheckedAt: Date? = nil,
        reviewable: Bool = false,
        changes: [PCodeFileDiff] = [],
        commands: [PCodeInspectorCommandItem]? = nil,
        trackedWork: [PCodeTrackedWorkItem] = []
    ) -> PCodeSessionResults {
        var results = PCodeSessionResults(trackedWork: trackedWork)

        results.latest = answers(in: tree).first
        results.pending = pending(in: tree, isRunning: isRunning)

        results.work = work(
            review: review, reviewCheckedAt: reviewCheckedAt, reviewable: reviewable, changes: changes)
        results.checks = checks(for: trackedWork, commands: commands)
        results.commandsLoaded = commands != nil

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
        let path = tree.activePath()
        let turnNumbers = tree.activeTurnNumberByID()
        let headID = activeHeadTurnID(in: tree, path: path)
        var found: [Answer] = []
        var origin: (id: String, prompt: String)?
        for id in path {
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
                isContinuation: node.continuation,
                turnNumber: turnNumbers[node.id],
                isHead: node.id == headID,
                isSyntheticLive: node.isSyntheticLive))
        }
        return found.reversed()
    }

    private static func activeHeadTurnID(in tree: PCodeConversationTree, path: [String]) -> String? {
        if let activeID = tree.activeID,
           let headNode = tree.nodesByID[activeID],
           !headNode.isSyntheticLive {
            return activeID
        }
        return path.last { id in
            guard let node = tree.nodesByID[id] else { return false }
            return node.kind != .compaction && !node.isSyntheticLive
        }
    }

    /// Whether the session has anything for Results to lead with.
    static func hasAnswer(in tree: PCodeConversationTree) -> Bool {
        mainTurns(in: tree).contains { $0.finalAnswer != nil }
    }

    /// Whether the newest turn itself produced an answer. At a turn's end this, not
    /// `hasAnswer`, decides whether there is something new to read: a cancelled turn in a
    /// session with older answers has nothing.
    static func latestTurnHasAnswer(in tree: PCodeConversationTree) -> Bool {
        mainTurns(in: tree).last?.finalAnswer != nil
    }

    // MARK: Checks

    /// The artifact kind an agent uses to name a completion check (`work_attach`).
    static let checkArtifactKind = "check"

    /// One `Check` per `check` artifact. Its observed state comes from the most recently
    /// started run of that command; a run of anything else never becomes a check.
    static func checks(
        for items: [PCodeTrackedWorkItem], commands: [PCodeInspectorCommandItem]?
    ) -> [Check] {
        let runs = (commands ?? [])
            .filter { $0.toolKind == .shell }
            .sorted { $0.createdSequence > $1.createdSequence }
            .map { (words: shellWords($0.command), item: $0) }
        var found: [Check] = []
        for item in items {
            for (index, artifact) in item.artifacts.enumerated()
            where artifact.kind.trimmingCharacters(in: .whitespaces).lowercased() == checkArtifactKind {
                let wanted = shellWords(artifact.value)
                guard !wanted.isEmpty else { continue }
                let run = runs.first { contains($0.words, wanted) }?.item
                found.append(Check(
                    id: "\(item.id)-\(index)",
                    workItemID: item.id,
                    label: artifact.label,
                    command: artifact.value,
                    observed: run.map(observed),
                    elapsedSeconds: run?.elapsedSeconds))
            }
        }
        return found
    }

    private static func observed(_ run: PCodeInspectorCommandItem) -> Check.Observed {
        switch run.status {
        case .running: return .running
        case .succeeded: return .passed
        case .failed, .exitedNonZero: return .failed(exitCode: run.exitCode)
        }
    }

    /// Whitespace-separated words, with shell separators as their own words, so `make lint`
    /// matches `cd app && make lint | tail` but never `make lint-all`.
    private static func shellWords(_ command: String) -> [String] {
        var spaced = ""
        for character in command {
            if ";&|()".contains(character) {
                spaced += " \(character) "
            } else {
                spaced.append(character)
            }
        }
        return spaced.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private static func contains(_ words: [String], _ wanted: [String]) -> Bool {
        guard wanted.count <= words.count else { return false }
        return (0...(words.count - wanted.count)).contains { Array(words[$0..<($0 + wanted.count)]) == wanted }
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
        review: PCodeWorkSnapshot?,
        reviewCheckedAt: Date?,
        reviewable: Bool,
        changes: [PCodeFileDiff]
    ) -> Work? {
        var work = Work()
        if let review {
            work.branch = review.branch
            work.base = review.base
            work.canReview = reviewable
            if review.source == .pullRequest, review.number > 0 {
                work.pullRequest = PullRequest(
                    number: review.number,
                    title: review.title,
                    url: review.prURL,
                    status: review.status,
                    branch: review.branch,
                    base: review.base,
                    checksLabel: review.checksLabel,
                    reviewLabel: review.githubReviewLabel,
                    checkedAt: reviewCheckedAt)
            }
        }
        if !changes.isEmpty {
            work.changes = LocalChanges(
                fileCount: changes.count,
                added: changes.reduce(0) { $0 + $1.added },
                removed: changes.reduce(0) { $0 + $1.removed },
                files: changes.map {
                    ChangedFile(
                        id: $0.id,
                        path: $0.path,
                        absolutePath: $0.absolutePath,
                        kind: $0.kind,
                        added: $0.added,
                        removed: $0.removed)
                })
        }
        guard work.pullRequest != nil || work.changes != nil || work.canReview else { return nil }
        return work
    }
}
