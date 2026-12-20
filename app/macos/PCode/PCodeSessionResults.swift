import Foundation

/// What a session's Results view shows (`dev/session-display.md`), as a value built from the
/// stores the rest of the app already keeps: the conversation tree, the plan, the review
/// item, the attention flag, past PRs, sub-agents, commands, changes and browser tabs.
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

    /// An earlier or additional pull request opened by this session (from `PCodePRHistory`),
    /// deduplicated against the live PR in `Work`.
    struct PastPullRequest: Identifiable, Equatable {
        let id: String
        let repo: String
        let number: Int
        let url: URL
        let recorded: Date
        let check: PCodePastPR.Check?

        var title: String {
            check?.status?.title ?? ""
        }

        var branchSummary: String {
            guard let status = check?.status, !status.branch.isEmpty else { return "" }
            return status.base.isEmpty ? status.branch : "\(status.branch) → \(status.base)"
        }

        var statusLabel: String {
            check?.label ?? "Checking…"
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

    /// A newly created document or visual artifact written during the session.
    struct DocumentArtifact: Identifiable, Equatable {
        static let extensions: Set<String> = [
            "md", "markdown", "txt", "html", "htm", "pdf", "svg",
            "png", "jpg", "jpeg", "webp", "csv", "tsv", "rtf", "docx",
        ]

        let id: String
        let path: String
        let absolutePath: String?
        let name: String
        let fileExtension: String
        let addedLines: Int
    }

    /// One non-blank browser tab owned by this session.
    struct BrowserPage: Identifiable, Equatable {
        let id: UUID
        let title: String
        let url: String
        let isActive: Bool
    }

    /// One non-cancelled download captured by this session's browser tabs.
    struct BrowserDownload: Identifiable, Equatable {
        let id: String
        let name: String
        let state: PCodeBrowserDownloadList.State
        let destination: URL?
        let byteCount: Int64?
        let date: Date
    }

    /// Browser pages and downloads associated with this session.
    struct BrowserArtifacts: Equatable {
        var pages: [BrowserPage] = []
        var downloads: [BrowserDownload] = []

        var isEmpty: Bool { pages.isEmpty && downloads.isEmpty }
    }

    /// An observed verification command (test, lint, typecheck, build) from `commandsStore`.
    /// Distinct from model-claimed plan steps.
    struct VerificationResult: Identifiable, Equatable {
        enum Kind: String, CaseIterable, Sendable {
            case test
            case lint
            case typecheck
            case build

            var label: String {
                switch self {
                case .test: return "Tests"
                case .lint: return "Lint"
                case .typecheck: return "Typecheck"
                case .build: return "Build"
                }
            }
        }

        enum Status: Equatable, Sendable {
            case running
            case passed
            case failed(exitCode: Int?)

            var label: String {
                switch self {
                case .running: return "Running"
                case .passed: return "Passed"
                case .failed(let code):
                    if let code { return "Failed (exit \(code))" }
                    return "Failed"
                }
            }
        }

        let id: String
        let kind: Kind
        let parentCallID: String
        let createdSequence: Int
        let command: String
        let status: Status
        let elapsedSeconds: Double?
        let outputSnippet: String
        let turnID: String?
        let turnTitle: String?
    }

    struct VerificationSummary {
        let kind: VerificationResult.Kind
        let status: VerificationResult.Status
        let alsoRunning: Bool

        var label: String {
            "\(kind.label) \(status.label.lowercased())" + (alsoRunning ? ", more running" : "")
        }
    }

    /// Runs are newest first. Only an identical retry supersedes a check: a passing
    /// focused test must not turn a failed full suite green.
    static func verificationSummaries(from runs: [VerificationResult]) -> [VerificationSummary] {
        struct Check: Hashable {
            let parentCallID: String
            let command: String
        }
        // History is ordered by last activity, not when each run started.
        var latest: [Check: VerificationResult] = [:]
        for run in runs {
            let key = Check(parentCallID: run.parentCallID, command: run.command)
            if let previous = latest[key], previous.createdSequence >= run.createdSequence { continue }
            latest[key] = run
        }
        return VerificationResult.Kind.allCases.compactMap { kind in
            let checks = latest.values.filter { $0.kind == kind }
            guard !checks.isEmpty else { return nil }
            let running = checks.contains { $0.status == .running }
            let failed = checks.contains { check in
                if case .failed = check.status { return true }
                return false
            }
            return VerificationSummary(
                kind: kind,
                status: failed ? .failed(exitCode: nil) : (running ? .running : .passed),
                alsoRunning: failed && running)
        }
    }

    /// A finished sub-agent's outcome, turn attribution, review verdict, and Markdown report.
    struct WorkerOutcome: Identifiable, Equatable {
        enum Status: String, Equatable, Sendable {
            case completed
            case failed
            case cancelled

            var label: String {
                switch self {
                case .completed: return "Completed"
                case .failed: return "Failed"
                case .cancelled: return "Cancelled"
                }
            }
        }

        let id: String
        let workerID: String?
        let title: String
        let role: String
        let status: Status
        let turnID: String?
        let turnTitle: String?
        let elapsedSeconds: Double?
        let reviewVerdict: String?
        let reportMarkdown: String
        let error: String?
        let model: String?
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
    var trackedWork: [PCodeTrackedWorkItem] = []
    /// The newest finished answer; while a turn runs, the one before it.
    var latest: Answer?
    /// Older finished answers, newest first.
    var previous: [Answer] = []
    var pending: Pending?
    /// Earlier or additional PRs opened by this session (excluding the live PR shown in `work`).
    var pastPullRequests: [PastPullRequest] = []
    /// Observed verification command runs (tests, lint, typecheck, build), newest first.
    var verifications: [VerificationResult] = []
    /// Finished sub-agent contributions and review findings, newest first.
    var workerOutcomes: [WorkerOutcome] = []
    /// Newly created document files in this session's edits.
    var documents: [DocumentArtifact] = []
    /// Non-blank browser pages and downloads captured by this session's browser.
    var browser: BrowserArtifacts?
    /// Plan steps the model marked completed. Its claim, not verified state.
    var completedSteps: [PCodePlanItem] = []
    /// Plan steps not yet done: pending, in progress or blocked.
    var remainingSteps: [PCodePlanItem] = []
    var cancelledStepCount = 0

    var hasAnswers: Bool { latest != nil }

    var hasSecondaryArtifacts: Bool {
        !pastPullRequests.isEmpty || !verifications.isEmpty || !workerOutcomes.isEmpty
            || !documents.isEmpty || browser != nil
    }

    var hasCompletedEvidence: Bool {
        hasSecondaryArtifacts || !completedSteps.isEmpty || !remainingSteps.isEmpty
    }

    var hasWorkCards: Bool { work != nil || !trackedWork.isEmpty || hasCompletedEvidence }

    var isEmpty: Bool {
        needsYou.isEmpty && latest == nil && pending == nil && !hasWorkCards
    }

    // MARK: Building

    /// - Parameters:
    ///   - isRunning: the pane's own activity (running or waiting on the user), which is
    ///     the truth for "a turn is in flight"; the tree only learns it from live events.
    ///   - review: `workspace.reviewItems[sessionID]?.snapshot`.
    ///   - reviewCheckedAt: `workspace.reviewItems[sessionID]?.checkedAt`.
    ///   - reviewable: the review sheet can open on that item right now.
    ///   - pastPRs: per-session PR receipts from `PCodePRHistory`.
    ///   - pastPRChecks: live GitHub status checks keyed by `PCodePastPR.CheckID`.
    ///   - commands: `pane.commandsStore.commands`, filtered for verification runs.
    ///   - browserPages: non-blank pages from `pane.browserStore`.
    ///   - browserDownloads: downloads initiated from `pane.browserStore`.
    static func build(
        tree: PCodeConversationTree,
        plan: [PCodePlanItem] = [],
        isRunning: Bool = false,
        review: PCodeWorkSnapshot? = nil,
        reviewCheckedAt: Date? = nil,
        reviewable: Bool = false,
        attention: PCodeSessionAttention? = nil,
        approval: (title: String, message: String)? = nil,
        agents: [PCodeInspectorAgentItem] = [],
        changes: [PCodeFileDiff] = [],
        commands: [PCodeInspectorCommandItem] = [],
        pastPRs: [PCodePastPR] = [],
        pastPRChecks: [PCodePastPR.CheckID: PCodePastPR.Check] = [:],
        browserPages: [BrowserPage] = [],
        browserDownloads: [BrowserDownload] = [],
        trackedWork: [PCodeTrackedWorkItem] = []
    ) -> PCodeSessionResults {
        var results = PCodeSessionResults(trackedWork: trackedWork)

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

        results.work = work(
            review: review, reviewCheckedAt: reviewCheckedAt, reviewable: reviewable, changes: changes)
        results.pastPullRequests = pastPullRequests(from: pastPRs, checks: pastPRChecks, liveReview: review)
        results.verifications = verifications(from: commands)
        results.workerOutcomes = workerOutcomes(from: agents)
        results.documents = documentArtifacts(from: changes)
        results.browser = browserArtifacts(pages: browserPages, downloads: browserDownloads)

        for step in plan {
            switch PCodePlanProgress.Status(step.status) {
            case .completed: results.completedSteps.append(step)
            case .cancelled: results.cancelledStepCount += 1
            case .pending, .inProgress, .blocked: results.remainingSteps.append(step)
            }
        }
        return results
    }

    /// Snapshot non-blank tabs and downloads belonging to `store` without leaking global downloads.
    @MainActor
    static func browserSnapshot(from store: PCodeInspectorBrowserStore) -> BrowserArtifacts {
        let pages: [BrowserPage] = store.tabs.compactMap { tab in
            guard !tab.isClosed, !tab.isPristineBlank else { return nil }
            let url = tab.displayedURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isBlankBrowserURL(url) else { return nil }
            let title = tab.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return BrowserPage(
                id: tab.id,
                title: title.isEmpty ? url : title,
                url: url,
                isActive: tab.id == store.activeTabID)
        }
        let transferIDs = store.tabs.reduce(into: store.closedTabTransferIDs) { set, tab in
            set.formUnion(tab.downloads.recordedTransferIDs)
        }
        let downloads: [BrowserDownload]
        if transferIDs.isEmpty {
            downloads = []
        } else {
            downloads = store.settings.downloadList.items
                .filter { transferIDs.contains($0.id) && $0.state != .cancelled }
                .map {
                    BrowserDownload(
                        id: $0.id,
                        name: $0.name,
                        state: $0.state,
                        destination: $0.destination,
                        byteCount: $0.byteCount,
                        date: $0.date)
                }
        }
        return BrowserArtifacts(pages: pages, downloads: downloads)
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

    // MARK: Artifact Projections

    /// Past PRs for this session, deduplicated against the live PR in `Work`.
    static func pastPullRequests(
        from rows: [PCodePastPR],
        checks: [PCodePastPR.CheckID: PCodePastPR.Check],
        liveReview: PCodeWorkSnapshot?
    ) -> [PastPullRequest] {
        let liveID = liveReview.flatMap { PCodePastPR.liveID($0) }
        var seen = Set<String>()
        var result: [PastPullRequest] = []
        let sorted = rows.sorted { $0.recorded == $1.recorded ? $0.id < $1.id : $0.recorded > $1.recorded }
        for row in sorted {
            if let liveID, row.id == liveID { continue }
            guard seen.insert(row.id).inserted else { continue }
            result.append(PastPullRequest(
                id: row.id,
                repo: row.repo,
                number: row.number,
                url: row.url,
                recorded: row.recorded,
                check: checks[row.checkID]))
        }
        return result
    }

    /// Newly added document files from session edits.
    static func documentArtifacts(from changes: [PCodeFileDiff]) -> [DocumentArtifact] {
        changes.compactMap { file in
            guard file.kind == .added else { return nil }
            let ext = (file.path as NSString).pathExtension.lowercased()
            guard DocumentArtifact.extensions.contains(ext) else { return nil }
            return DocumentArtifact(
                id: file.id,
                path: file.path,
                absolutePath: file.absolutePath,
                name: file.basename,
                fileExtension: ext,
                addedLines: file.added)
        }
    }

    static func browserArtifacts(
        pages: [BrowserPage], downloads: [BrowserDownload]
    ) -> BrowserArtifacts? {
        let filteredPages = pages.filter { !isBlankBrowserURL($0.url) }
        let filteredDownloads = downloads.filter { $0.state != .cancelled }
        guard !filteredPages.isEmpty || !filteredDownloads.isEmpty else { return nil }
        return BrowserArtifacts(pages: filteredPages, downloads: filteredDownloads)
    }

    private static func isBlankBrowserURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty || trimmed == "about:blank" || trimmed == "about:srcdoc"
    }

    /// Classify observed verification commands (tests, lint, typecheck, build) newest first.
    static func verifications(from commands: [PCodeInspectorCommandItem]) -> [VerificationResult] {
        commands
            .filter(\.isShell)
            .sorted { $0.sequence > $1.sequence }
            .compactMap { item -> VerificationResult? in
                let rawCommand = (item.command.isEmpty ? item.detail : item.command)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let kind = classifyVerificationCommand(rawCommand) else { return nil }
                let status: VerificationResult.Status
                switch item.status {
                case .running:
                    status = .running
                case .succeeded:
                    if let code = item.exitCode, code != 0 {
                        status = .failed(exitCode: code)
                    } else {
                        status = .passed
                    }
                case .failed, .exitedNonZero:
                    status = .failed(exitCode: item.exitCode)
                }
                return VerificationResult(
                    id: item.id,
                    kind: kind,
                    parentCallID: item.parentCallID,
                    createdSequence: item.createdSequence,
                    command: rawCommand,
                    status: status,
                    elapsedSeconds: item.elapsedSeconds,
                    outputSnippet: verificationOutputSnippet(item.output),
                    turnID: item.turnID,
                    turnTitle: normalizedOptional(item.turnTitle))
            }
    }

    /// Classify a shell command string as a verification run, or `nil` for ordinary shell work.
    static func classifyVerificationCommand(_ command: String) -> VerificationResult.Kind? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var best: VerificationResult.Kind?
        for segment in splitShellSegments(trimmed) {
            guard let kind = classifyVerificationSegment(segment) else { continue }
            best = strongerVerificationKind(best, kind)
        }
        return best
    }

    private static func strongerVerificationKind(
        _ lhs: VerificationResult.Kind?, _ rhs: VerificationResult.Kind
    ) -> VerificationResult.Kind {
        guard let lhs else { return rhs }
        func rank(_ kind: VerificationResult.Kind) -> Int {
            switch kind {
            case .test: return 4
            case .typecheck: return 3
            case .lint: return 2
            case .build: return 1
            }
        }
        return rank(rhs) > rank(lhs) ? rhs : lhs
    }

    /// Split a shell command on `&&`, `||`, `;`, and newlines while respecting basic quotes.
    private static func splitShellSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\", quote != "'" {
                current.append(ch)
                escaped = true
                i += 1
                continue
            }
            if let q = quote {
                if ch == q { quote = nil }
                current.append(ch)
                i += 1
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                current.append(ch)
                i += 1
                continue
            }
            if ch == ";" || ch == "\n" {
                segments.append(current)
                current = ""
                i += 1
                continue
            }
            if (ch == "&" || ch == "|"), i + 1 < chars.count, chars[i + 1] == ch {
                segments.append(current)
                current = ""
                i += 2
                continue
            }
            current.append(ch)
            i += 1
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    private static func tokenizeShellSegment(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for ch in segment {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\", quote != "'" {
                escaped = true
                continue
            }
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func positionalArgs(
        _ args: [String],
        valueFlags: Set<String>,
        optionalNumericValueFlags: Set<String> = [],
        skipLeadingPlus: Bool = false
    ) -> [String] {
        var result: [String] = []
        var i = 0
        while i < args.count {
            let arg = args[i]
            if skipLeadingPlus, result.isEmpty, arg.hasPrefix("+") {
                i += 1
                continue
            }
            if valueFlags.contains(arg) {
                i += 2
                continue
            }
            if optionalNumericValueFlags.contains(arg) {
                if i + 1 < args.count, let first = args[i + 1].first, first.isASCII && first.isNumber {
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if arg.hasPrefix("-") || arg.contains("=") {
                i += 1
                continue
            }
            result.append(arg.lowercased())
            i += 1
        }
        return result
    }

    private static func classifyVerificationSegment(_ rawSegment: String) -> VerificationResult.Kind? {
        // Stop before pipes or redirects so `git log | grep pytest` never looks like pytest.
        let beforePipe = rawSegment.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? rawSegment
        var tokens = tokenizeShellSegment(beforePipe)
        guard !tokens.isEmpty else { return nil }

        // Strip leading env assignments (`FOO=bar`) and transparent runners (`env`, `time`, `uv run`, `npx`, etc.).
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let lower = token.lowercased()
            if token.contains("="), !token.hasPrefix("-"),
               let eq = token.firstIndex(of: "="), eq != token.startIndex {
                index += 1
                continue
            }
            if lower == "env" || lower == "time" || lower == "nice" || lower == "nohup" || lower == "command" {
                index += 1
                while index < tokens.count, tokens[index].hasPrefix("-") {
                    let opt = tokens[index]
                    index += 1
                    if opt == "-u" || opt == "-C" || opt == "-n", index < tokens.count { index += 1 }
                }
                continue
            }
            if lower == "direnv", index + 1 < tokens.count, tokens[index + 1] == "exec" {
                index += 3 // direnv exec <dir>
                continue
            }
            if lower == "uv", index + 1 < tokens.count, tokens[index + 1] == "run" {
                index += 2
                while index < tokens.count, tokens[index].hasPrefix("-") {
                    let opt = tokens[index]
                    index += 1
                    if ["--python", "-p", "--with", "--directory", "--project", "--group", "--extra"].contains(opt),
                       index < tokens.count {
                        index += 1
                    }
                }
                continue
            }
            if ["poetry", "pipenv", "pdm", "hatch", "rye", "mise", "asdf"].contains(lower),
               index + 1 < tokens.count, ["run", "exec"].contains(tokens[index + 1]) {
                index += 2
                continue
            }
            if ["npx", "pnpx", "bunx", "xcrun"].contains(lower) {
                index += 1
                while index < tokens.count, tokens[index].hasPrefix("-") { index += 1 }
                continue
            }
            if lower == "bundle", index + 1 < tokens.count, tokens[index + 1] == "exec" {
                index += 2
                continue
            }
            if ["python", "python3"].contains(baseExecutable(lower)),
               index + 2 < tokens.count, tokens[index + 1] == "-m" {
                index += 2
                break
            }
            break
        }
        guard index < tokens.count else { return nil }
        tokens = Array(tokens[index...])
        let executable = baseExecutable(tokens[0].lowercased())
        let args = Array(tokens.dropFirst())
        let lowerArgs = args.map { $0.lowercased() }
        let nonFlagArgs = lowerArgs.filter { !$0.hasPrefix("-") && !$0.contains("=") }

        // Direct test runners
        if ["pytest", "py.test", "unittest", "vitest", "jest", "mocha", "ava", "rspec",
            "phpunit", "ctest"].contains(executable) {
            return .test
        }
        if executable == "playwright", nonFlagArgs.first == "test" { return .test }
        if executable == "cypress", nonFlagArgs.first == "run" { return .test }

        // Direct linters
        if ["eslint", "flake8", "pylint", "rubocop", "golangci-lint", "swiftlint",
            "shellcheck", "hadolint", "markdownlint", "stylelint", "yamllint", "oxlint"].contains(executable) {
            return .lint
        }
        if executable == "ruff" {
            if nonFlagArgs.first == "format" {
                return lowerArgs.contains("--check") || lowerArgs.contains("--diff") ? .lint : nil
            }
            return .lint
        }
        if executable == "biome", let sub = nonFlagArgs.first, ["check", "lint", "ci"].contains(sub) {
            return .lint
        }
        if ["black", "isort", "prettier"].contains(executable) {
            return lowerArgs.contains("--check") ? .lint : nil
        }

        // Direct typecheckers
        if ["mypy", "pyright", "basedpyright", "pyre", "tsc"].contains(executable) {
            return .typecheck
        }
        if executable == "ty", nonFlagArgs.first == "check" { return .typecheck }
        if executable == "flow", nonFlagArgs.isEmpty || nonFlagArgs.first == "check" { return .typecheck }

        // xcodebuild
        if executable == "xcodebuild" {
            if nonFlagArgs.contains(where: { $0 == "test" || $0 == "test-without-building" }) { return .test }
            if nonFlagArgs.contains(where: { $0 == "build" || $0 == "build-for-testing" || $0 == "analyze" }) {
                return .build
            }
            return .build
        }

        // swift
        if executable == "swift" {
            switch nonFlagArgs.first {
            case "test": return .test
            case "build": return .build
            default: return nil
            }
        }

        // cargo
        if executable == "cargo" {
            let cargoArgs = positionalArgs(
                lowerArgs,
                valueFlags: ["--manifest-path", "--target-dir", "--target", "-p", "--package", "--features", "--config", "-c", "--color"],
                skipLeadingPlus: true)
            switch cargoArgs.first {
            case "test", "nextest": return .test
            case "clippy": return .lint
            case "fmt": return lowerArgs.contains("--check") ? .lint : nil
            case "build", "check": return .build
            default: return nil
            }
        }

        // go
        if executable == "go" {
            switch nonFlagArgs.first {
            case "test": return .test
            case "vet": return .lint
            case "build": return .build
            default: return nil
            }
        }

        // zig
        if executable == "zig" {
            if nonFlagArgs.first == "test" { return .test }
            if nonFlagArgs.first == "build" {
                return nonFlagArgs.dropFirst().contains("test") ? .test : .build
            }
            return nil
        }

        // make
        if executable == "make" {
            let targets = positionalArgs(
                args,
                valueFlags: ["-C", "-f", "-I", "-o", "-W", "--directory", "--file", "--makefile"],
                optionalNumericValueFlags: ["-j", "-l"])
            var best: VerificationResult.Kind?
            for target in targets {
                if target == "test" || target.hasPrefix("test-") || target.hasSuffix("-test") || target == "check" {
                    best = strongerVerificationKind(best, .test)
                } else if target == "typecheck" || target == "type-check" {
                    best = strongerVerificationKind(best, .typecheck)
                } else if target == "lint" || target.hasPrefix("lint-") || target == "docs" || target == "fmt-check" {
                    best = strongerVerificationKind(best, .lint)
                } else if target == "build" || target.hasSuffix("-build") || target == "app" || target == "dist" {
                    best = strongerVerificationKind(best, .build)
                }
            }
            return best
        }

        // npm / pnpm / yarn / bun
        if ["npm", "pnpm", "yarn", "bun"].contains(executable) {
            let pkgArgs = positionalArgs(
                args,
                valueFlags: ["--prefix", "-C", "--dir", "--filter", "-F", "--cwd", "--workspace", "-w"])
            let sub = pkgArgs.first == "run" ? pkgArgs.dropFirst().first : pkgArgs.first
            guard let sub else { return nil }
            if sub == "test" || sub.hasPrefix("test:") || sub.hasPrefix("test-") || sub == "vitest" || sub == "jest" {
                return .test
            }
            if sub == "typecheck" || sub == "type-check" || sub.hasPrefix("typecheck:") || sub == "tsc" {
                return .typecheck
            }
            if sub == "lint" || sub.hasPrefix("lint:") || sub.hasPrefix("lint-") || sub == "check" {
                return .lint
            }
            if sub == "build" || sub.hasPrefix("build:") {
                return .build
            }
            return nil
        }

        // gradle / mvn / dotnet / cmake
        if executable == "gradle" || executable == "gradlew" {
            if nonFlagArgs.contains(where: { $0 == "test" || $0 == "check" || $0.hasSuffix(":test") }) { return .test }
            if nonFlagArgs.contains(where: { $0 == "build" || $0 == "assemble" }) { return .build }
            return nil
        }
        if executable == "mvn" || executable == "mvnw" {
            if nonFlagArgs.contains("test") || nonFlagArgs.contains("verify") { return .test }
            if nonFlagArgs.contains("compile") || nonFlagArgs.contains("package") { return .build }
            return nil
        }
        if executable == "dotnet" {
            switch nonFlagArgs.first {
            case "test": return .test
            case "build": return .build
            default: return nil
            }
        }
        if executable == "cmake", lowerArgs.contains("--build") { return .build }

        return nil
    }

    private static func baseExecutable(_ token: String) -> String {
        (token as NSString).lastPathComponent
    }

    private static func verificationOutputSnippet(_ raw: String) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }
        let tail = lines.suffix(6).joined(separator: "\n")
        if tail.count <= 600 { return tail }
        return "…" + String(tail.suffix(599))
    }

    /// Finished sub-agents, newest first.
    static func workerOutcomes(from agents: [PCodeInspectorAgentItem]) -> [WorkerOutcome] {
        agents
            .filter { !$0.isActive }
            .sorted { $0.createdSequence > $1.createdSequence }
            .compactMap { agent -> WorkerOutcome? in
                let status: WorkerOutcome.Status
                switch agent.status {
                case .completed: status = .completed
                case .failed: status = .failed
                case .cancelled: status = .cancelled
                case .running, .waiting: return nil
                }
                let stripped = PCodeInspectorAgentsStore.stripLeadingAgentPrefix(
                    agent.role, agentType: agent.agentType)
                let titleBase = stripped.isEmpty ? workerLabel(agent) : stripped
                let title = titleBase.isEmpty
                    ? "Sub-agent"
                    : titleBase.prefix(1).uppercased() + titleBase.dropFirst()
                return WorkerOutcome(
                    id: agent.id,
                    workerID: normalizedOptional(agent.workerID),
                    title: title,
                    role: agent.role,
                    status: status,
                    turnID: agent.turnID,
                    turnTitle: normalizedOptional(agent.turnTitle),
                    elapsedSeconds: agent.elapsedSeconds,
                    reviewVerdict: normalizedOptional(agent.review),
                    reportMarkdown: agent.reportMarkdown.trimmingCharacters(in: .whitespacesAndNewlines),
                    error: normalizedOptional(agent.error),
                    model: normalizedOptional(agent.model))
            }
    }

    private static func normalizedOptional(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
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
