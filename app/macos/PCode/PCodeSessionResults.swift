import Foundation

/// A session's result (`dev/session-display.md`): what needs the user, the final answer
/// and the session's work. A value built from stores the rest of the app already keeps:
/// the conversation tree, the review item, the attention flag, sub-agents, changes
/// and tracked work. No command shows unless the agent attached it to a work item as a check.
/// It holds no state of its own, and reads no AppKit, so it can be built and checked without a window.
struct PCodeSessionResults: Equatable {
    /// Something else the session said about the same request.
    struct Reply: Identifiable, Equatable {
        let id: String
        let markdown: String
        let at: Date?
        /// The message the user sent mid-turn that it replies to, if that is what it does.
        let question: String?
        /// Who sent it: empty for the user, else the journal's `source` (`conductor`, `side`).
        var questionSource = ""
        /// Sent with `message_user` while the work went on.
        var toUser = false
    }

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
        /// A much longer earlier reply to the same request, shown in full below this one.
        let fuller: Reply?
        /// The other replies to the same request, oldest first.
        let earlierReplies: [Reply]

        init(
            id: String,
            transcriptTurnID: String,
            title: String,
            markdown: String,
            endedAt: Date? = nil,
            isContinuation: Bool = false,
            turnNumber: Int? = nil,
            isHead: Bool = false,
            isSyntheticLive: Bool = false,
            fuller: Reply? = nil,
            earlierReplies: [Reply] = []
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
            self.fuller = fuller
            self.earlierReplies = earlierReplies
        }

        /// Everything shown in full, for Copy: the fuller reply and the update to it.
        var fullText: String { fuller.map { $0.markdown + "\n\n" + markdown } ?? markdown }

        /// Whether "Branch from here" makes sense for this turn (caller also checks not running).
        var canBranch: Bool { !isHead && !isSyntheticLive }
        /// Whether "Fork session from here" makes sense for this turn.
        var canFork: Bool { !isSyntheticLive }
    }

    struct PullRequest: Equatable {
        let number: Int
        let title: String
        let url: URL?
        /// Where the Board's review of it stands. Nil when only GitHub was asked.
        let status: PCodeWorkSnapshot.Status?
        let state: PCodeBranchPR.State?
        let isDraft: Bool
        let branch: String
        let base: String
        let checksLabel: String
        let reviewLabel: String
        let checkedAt: Date?

        init(
            number: Int,
            title: String,
            url: URL?,
            status: PCodeWorkSnapshot.Status?,
            state: PCodeBranchPR.State? = nil,
            isDraft: Bool = false,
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
            self.state = state
            self.isDraft = isDraft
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
        /// Whether these changes are in the branch they are meant for. Nil when unknown.
        var mergeState: PCodeMergeState?

        init(
            fileCount: Int, added: Int, removed: Int, files: [ChangedFile] = [],
            mergeState: PCodeMergeState? = nil
        ) {
            self.fileCount = fileCount
            self.added = added
            self.removed = removed
            self.files = files
            self.mergeState = mergeState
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
        /// Every pull request the session created, newest first. Never evidence of where
        /// `changes` stand: they can be in other repositories.
        var createdPRs: [CreatedPR] = []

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
            /// It ran, but the shell line's exit status is not this command's own (it was
            /// piped onward, or followed by `||` or `;`).
            case ran

            var label: String {
                switch self {
                case .running: return "Running"
                case .ran: return "Ran, result not captured"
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
    /// What the user asked after the request `latest` replies to, oldest first: requests that
    /// ended without an answer. Empty while a turn runs.
    var unanswered: [Question] = []

    /// Something came out of the session besides the answer: changes or tracked outcomes.
    var hasOutcome: Bool { work != nil || !trackedWork.isEmpty }

    /// Tracked work the reader shouldn't have to go looking for: it asks something, or a check
    /// its agent named failed.
    var followUps: [PCodeTrackedWorkItem] {
        trackedWork.filter { item in
            item.needsInput || checks(for: item).contains {
                if case .failed = $0.observed { return true }
                return false
            }
        }
    }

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
    ///   - branchPR: the pull request GitHub has for the session's branch as checked out now
    ///     (`PCodeBranchPRs`). Known even while the Board has nothing to review.
    ///   - branchPRCheckedAt: when GitHub said so.
    ///   - head: the commit checked out in the session's own worktree, where it has one.
    ///   - commands: `pane.commandsStore.commands`, read only to give an attached check its
    ///     observed result. Nil where no command history is loaded (a closed session).
    ///   - mergeState: where `changes` stand against the branch they are meant for
    ///     (`PCodeGitDiffProvider.mergeState`).
    ///   - createdPRs: the pull requests pcode saw the session create (`PCodeCreatedPRs`).
    static func build(
        tree: PCodeConversationTree,
        isRunning: Bool = false,
        review: PCodeWorkSnapshot? = nil,
        reviewCheckedAt: Date? = nil,
        reviewable: Bool = false,
        branchPR: PCodeBranchPR? = nil,
        branchPRCheckedAt: Date? = nil,
        head: String? = nil,
        changes: [PCodeFileDiff] = [],
        mergeState: PCodeMergeState? = nil,
        createdPRs: [CreatedPR] = [],
        commands: [PCodeInspectorCommandItem]? = nil,
        trackedWork: [PCodeTrackedWorkItem] = []
    ) -> PCodeSessionResults {
        var results = PCodeSessionResults(trackedWork: trackedWork)

        results.latest = answers(in: tree).first
        results.pending = pending(in: tree, isRunning: isRunning)
        if case .noAnswer = results.pending {
            results.unanswered = unanswered(in: tree)
        }

        results.work = work(
            review: review, reviewCheckedAt: reviewCheckedAt, reviewable: reviewable,
            branchPR: branchPR, branchPRCheckedAt: branchPRCheckedAt, head: head,
            changes: changes, mergeState: mergeState, createdPRs: createdPRs)
        results.checks = checks(for: trackedWork, commands: commands)
        results.commandsLoaded = commands != nil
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
        var origin: PCodeConversationTurnNode?
        /// The user's own request, and the last turn that worked on it.
        var asked: PCodeConversationTurnNode?
        var driver: PCodeConversationTurnNode?
        /// The turn before ended in an answer, which is the last of `replies`.
        var answered = false
        /// Everything said about `origin`'s request so far, oldest first.
        var replies: [Reply] = []
        for node in mainTurns(in: tree) {
            let continues = node.continuation || node.isAutomatic
            if !continues || origin == nil {
                origin = node
                asked = node
                replies = []
            } else if node.isAutomatic, origin?.isAutomatic == false, let driver, driver.status != .completed {
                // The request failed or was stopped, and a report coming in later is no answer
                // to it: that stands on its own.
                origin = node
                replies = []
            } else if node.drivesRequest, origin?.id != asked?.id {
                // Back to the request itself, tried again.
                origin = asked
                replies = []
            }
            if node.drivesRequest { driver = node }
            // It replaces the answer it was asked again for.
            if node.continuationKind == .regenerate, answered, !replies.isEmpty { replies.removeLast() }
            answered = node.finalAnswer != nil
            replies += node.replies.enumerated().map { index, reply in
                Reply(id: "\(node.id)#\(index)", markdown: reply.markdown, at: reply.at, question: reply.question,
                      questionSource: reply.questionSource, toUser: reply.toUser)
            }
            guard let markdown = node.finalAnswer else { continue }
            // The journal usually marks the final answer as a reply too. One to a mid-turn
            // message keeps its question that way.
            let marked = node.replies.last?.markdown == markdown
            let before = marked ? Array(replies.dropLast()) : replies
            let fuller = Self.fuller(than: markdown, in: before)
            let title = PCodeConversationTurnNode.singleLineExcerpt((continues ? origin : node)?.prompt ?? "", limit: 160)
            found.append(Answer(
                id: node.id,
                transcriptTurnID: origin?.id ?? node.id,
                title: title.isEmpty ? "Untitled prompt" : title,
                markdown: markdown,
                endedAt: node.endedAt,
                isContinuation: continues,
                turnNumber: turnNumbers[node.id],
                isHead: node.id == headID,
                isSyntheticLive: node.isSyntheticLive,
                fuller: fuller,
                earlierReplies: before.filter { $0.id != fuller?.id }))
            if !marked { replies.append(Reply(id: node.id, markdown: markdown, at: node.endedAt, question: nil)) }
        }
        return found.reversed()
    }

    /// The reply to show in full beside a short last word on the same request. A late report
    /// from a job or a reviewer often ends a turn in "nothing else to change", under the
    /// write-up it follows. Length only decides what is open: the newest reply always leads,
    /// and every other one is listed, so a wrong guess here hides nothing.
    static func fuller(than markdown: String, in replies: [Reply]) -> Reply? {
        replies
            .filter { $0.question == nil && !$0.toUser }
            .max { $0.markdown.utf8.count < $1.markdown.utf8.count }
            .flatMap { isFuller($0.markdown.utf8.count, than: markdown.utf8.count) ? $0 : nil }
    }

    /// Whether a reply of `size` bytes is the write-up a last word of `last` bytes signs off.
    /// The transcript (`PCodeNarration.fullerReply`) and the terminal's `/copy`
    /// (`pcode.copy_ui.fuller_block`) judge by the same sizes.
    static func isFuller(_ size: Int, than last: Int) -> Bool {
        size >= fullerFloor && size > 2 * last
    }

    /// Shorter than this, a reply is "waiting for the review", not a write-up.
    static let fullerFloor = 600

    /// Something the user asked, on the way to the latest answer.
    struct Question: Identifiable, Equatable {
        /// The turn it started (an answer's `transcriptTurnID`).
        let id: String
        let prompt: String
    }

    /// The active branch's own prompts before the one the latest answer replies to, oldest
    /// first. The answer's question is often no more than "do #1"; these say what #1 was.
    static func earlierQuestions(in tree: PCodeConversationTree) -> [Question] {
        guard let latest = answers(in: tree).first else { return [] }
        // After a report that stands on its own, the failed requests before it are named as such.
        let isReport = tree.nodesByID[latest.transcriptTurnID]?.isAutomatic == true
        let end = (isReport ? unanswered(in: tree).first?.id : nil) ?? latest.transcriptTurnID
        return questions(among: mainTurns(in: tree).prefix { $0.id != end })
    }

    /// What the user asked after the last request that got an answer.
    private static func unanswered(in tree: PCodeConversationTree) -> [Question] {
        let turns = mainTurns(in: tree)
        let answered = answers(in: tree).first { tree.nodesByID[$0.transcriptTurnID]?.isAutomatic == false }
        guard let answered, let asked = turns.firstIndex(where: { $0.id == answered.transcriptTurnID })
        else { return questions(among: turns[...]) }
        return questions(among: turns[(asked + 1)...])
    }

    private static func questions(among turns: ArraySlice<PCodeConversationTurnNode>) -> [Question] {
        turns
            .filter { !$0.continuation && !$0.isAutomatic }
            .map { Question(id: $0.id, prompt: $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.prompt.isEmpty }
    }

    /// The last answer given to `question`, by its own turn or one that continued it.
    static func answer(to question: Question, in tree: PCodeConversationTree) -> Answer? {
        answers(in: tree).first { $0.transcriptTurnID == question.id }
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
    /// started shell call in which that exact command was one step; a run of anything else
    /// (a narrower invocation, the words inside another command) never becomes its result.
    static func checks(
        for items: [PCodeTrackedWorkItem], commands: [PCodeInspectorCommandItem]?
    ) -> [Check] {
        let attached = items.contains { item in item.artifacts.contains { isCheck($0) } }
        guard attached else { return [] }
        let runs = (commands ?? [])
            .filter { $0.toolKind == .shell }
            .sorted { $0.createdSequence > $1.createdSequence }
            .map { (steps: shellSteps($0.command), item: $0) }
        var found: [Check] = []
        for item in items {
            for (index, artifact) in item.artifacts.enumerated() where isCheck(artifact) {
                // The attached command is one step: its own words, whatever it was chained with.
                guard let wanted = shellSteps(artifact.value).first?.words, !wanted.isEmpty else { continue }
                var observed: Check.Observed?
                var elapsed: Double?
                for run in runs {
                    guard let step = run.steps.first(where: { $0.words == wanted }) else { continue }
                    observed = Self.observed(run.item, step: step)
                    elapsed = run.item.elapsedSeconds
                    break
                }
                found.append(Check(
                    id: "\(item.id)-\(index)",
                    workItemID: item.id,
                    label: artifact.label,
                    command: artifact.value,
                    observed: observed,
                    elapsedSeconds: elapsed))
            }
        }
        return found
    }

    static func isCheck(_ artifact: PCodeTrackedWorkItem.Artifact) -> Bool {
        artifact.kind.trimmingCharacters(in: .whitespaces).lowercased() == checkArtifactKind
            && !artifact.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// One command of a shell line, with what the line's exit status says about it.
    struct ShellStep: Equatable {
        var words: [String]
        /// The line exiting 0 means this step ran and exited 0.
        var successKnown = true
        /// The line exiting non-zero means this step failed (it is the last step).
        var failureKnown = true
    }

    private static func observed(_ run: PCodeInspectorCommandItem, step: ShellStep) -> Check.Observed {
        switch run.status {
        case .running: return .running
        case .succeeded: return step.successKnown ? .passed : .ran
        case .failed, .exitedNonZero: return step.failureKnown ? .failed(exitCode: run.exitCode) : .ran
        }
    }

    /// Split a shell line into its commands. Quotes are removed and redirections dropped,
    /// so `make lint 2>&1` is the step `make lint`. A step piped onward, or one whose status
    /// `||` or `;` discards, is marked as not telling its own outcome.
    static func shellSteps(_ command: String) -> [ShellStep] {
        var tokens: [(text: String, isOperator: Bool)] = []
        var word = ""
        var hasWord = false
        var quote: Character?
        func flush() {
            if hasWord { tokens.append((word, false)) }
            word = ""
            hasWord = false
        }
        let characters = Array(command)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            index += 1
            if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
                hasWord = true
            case "\\":
                if index < characters.count {
                    word.append(characters[index])
                    hasWord = true
                    index += 1
                }
            case " ", "\t":
                flush()
            case "\n", ";":
                flush()
                tokens.append((";", true))
            case "(", ")":
                flush()
            case "&", "|":
                // `2>&1`, `>&2` and `&>file` are redirections, not operators.
                if character == "&", word.hasSuffix(">") || word.hasSuffix("<")
                    || (index < characters.count && characters[index] == ">") {
                    word.append(character)
                    hasWord = true
                    continue
                }
                flush()
                if index < characters.count, characters[index] == character {
                    index += 1
                    tokens.append((String([character, character]), true))
                } else {
                    tokens.append((String(character), true))
                }
            default:
                word.append(character)
                hasWord = true
            }
        }
        flush()

        var steps: [ShellStep] = []
        var operators: [String] = []  // operators[i] follows steps[i]
        var current: [String] = []
        var skipRedirectTarget = false
        func close(_ op: String?) {
            if !current.isEmpty {
                steps.append(ShellStep(words: current))
                if let op { operators.append(op) }
            } else if let op, !operators.isEmpty, operators.count == steps.count {
                operators[operators.count - 1] = op
            }
            current = []
            skipRedirectTarget = false
        }
        for token in tokens {
            if token.isOperator {
                close(token.text)
                continue
            }
            if skipRedirectTarget {
                skipRedirectTarget = false
                continue
            }
            if let range = token.text.range(of: #"^[0-9]*(&>|>>|<<|>|<)"#, options: .regularExpression) {
                // A bare `>` takes the next word as its target; `2>&1` and `>file` carry it.
                skipRedirectTarget = range.upperBound == token.text.endIndex
                continue
            }
            current.append(token.text)
        }
        close(nil)

        for index in steps.indices {
            let before = index > 0 ? operators[index - 1] : nil
            let after = Array(operators.dropFirst(index))
            // Exit 0 speaks for this step only if it surely ran and nothing after it could
            // have replaced its status.
            steps[index].successKnown = before != "||" && after.allSatisfy { $0 == "&&" }
            steps[index].failureKnown = after.isEmpty && before != "|"
        }
        return steps
    }

    private static func mainTurns(in tree: PCodeConversationTree) -> [PCodeConversationTurnNode] {
        tree.activePath().compactMap { tree.nodesByID[$0] }.filter { $0.kind == .turn && !$0.isSide }
    }

    private static func pending(in tree: PCodeConversationTree, isRunning: Bool) -> Pending? {
        if isRunning { return .working }
        let turns = mainTurns(in: tree)
        guard let last = turns.last else { return nil }
        if last.finalAnswer == nil { return .noAnswer(last.status) }
        // A report that came in after a request failed doesn't make that request finished.
        if let driver = turns.last(where: \.drivesRequest), driver.status != .completed {
            return .noAnswer(driver.status)
        }
        return nil
    }

    static func work(
        review: PCodeWorkSnapshot?,
        reviewCheckedAt: Date?,
        reviewable: Bool,
        branchPR: PCodeBranchPR?,
        branchPRCheckedAt: Date?,
        head: String?,
        changes: [PCodeFileDiff],
        mergeState: PCodeMergeState?,
        createdPRs: [CreatedPR] = []
    ) -> Work? {
        var work = Work()
        work.createdPRs = createdPRs
        if let review {
            work.branch = review.branch
            work.base = review.base
            work.canReview = reviewable
        }
        if let (pr, isReview) = pullRequest(review: review, branchPR: branchPR, head: head) {
            work.branch = pr.branch
            work.base = pr.base
            work.pullRequest = PullRequest(
                number: pr.number,
                title: pr.title,
                url: pr.prURL,
                status: isReview ? pr.status : nil,
                state: pr.prState.flatMap { PCodeBranchPR.State(rawValue: $0.uppercased()) },
                isDraft: pr.prDraft == true,
                branch: pr.branch,
                base: pr.base,
                checksLabel: pr.checksLabel,
                reviewLabel: pr.githubReviewLabel,
                checkedAt: isReview ? reviewCheckedAt : branchPRCheckedAt)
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
                },
                mergeState: mergeState)
        }
        guard work.pullRequest != nil || work.changes != nil || work.canReview || !createdPRs.isEmpty else {
            return nil
        }
        return work
    }

    /// The pull request to show, and whether that is the Board's review of it. The review
    /// says more, but it can still be about the session's last pull request, or from before
    /// this one merged: the branch's own settles that. Nor does a finished one speak for
    /// commits made since, so its commit must be `head` where that is known.
    static func pullRequest(
        review: PCodeWorkSnapshot?, branchPR: PCodeBranchPR?, head: String?
    ) -> (pr: PCodeWorkSnapshot, isReview: Bool)? {
        let reviewed = review.flatMap { $0.source == .pullRequest && $0.number > 0 ? $0 : nil }
        if let branchPR, branchPR.number != reviewed?.number || branchPR.state.rawValue != reviewed?.prState {
            return (branchPR.snapshot, false)
        }
        guard let reviewed else { return nil }
        let finished = ["MERGED", "CLOSED"].contains(reviewed.prState?.uppercased())
        if branchPR == nil, finished, let head, !reviewed.head.isEmpty, reviewed.head != head { return nil }
        return (reviewed, true)
    }
}
