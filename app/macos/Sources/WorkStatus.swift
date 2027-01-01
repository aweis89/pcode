import AppKit
import SwiftUI

// What a session has changed and where that stands, kept on screen while it works and after
// (`dev/session-display.md`, "Changes sit with the session's name"): beside the project in the
// title bar, beside the name above a split's column, and in Peek's header. Clicking it opens
// the details.

/// GitHub's own pull request icons (Octicons), in the asset catalog: SF Symbols has none like them.
enum GitHubSymbol {
    static let pullRequest = "GitHub/git-pull-request"
    static let merge = "GitHub/git-merge"
    /// A session forked into another. The branch arrow is for git branches and the tree's own.
    static let fork = "GitHub/repo-forked"
}

extension Image {
    /// A `GitHubSymbol`, else an SF Symbol. Both take their size from the font; GitHub's have one weight.
    init(symbol: String) {
        if symbol.hasPrefix("GitHub/") { self.init(symbol) } else { self.init(systemName: symbol) }
    }
}

extension Label where Title == Text, Icon == Image {
    init(_ title: String, symbol: String) {
        self.init { Text(title) } icon: { Image(symbol: symbol) }
    }
}

extension NSImage {
    static func symbol(_ symbol: String, accessibilityDescription: String?) -> NSImage? {
        guard symbol.hasPrefix("GitHub/") else {
            return NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityDescription)
        }
        // A copy: the description is the button's, and named images are shared.
        let image = NSImage(named: symbol)?.copy() as? NSImage
        image?.accessibilityDescription = accessibilityDescription
        return image
    }
}

/// The changes and pull request at a glance.
struct WorkGlance: Equatable {
    struct Status: Equatable {
        enum Tone: Equatable { case good, neutral, attention, bad }
        let text: String
        let symbol: String
        let tone: Tone
        var help = ""
    }

    struct Lines: Equatable {
        let files: Int
        let added: Int
        let removed: Int

        /// A rename or a binary file counts no lines.
        var isEmpty: Bool { added == 0 && removed == 0 }
        var filesLabel: String { "\(files) file\(files == 1 ? "" : "s")" }
    }

    var lines: Lines?
    var status: Status?
    /// Pull requests `status` isn't about: created by the session, or its branch's own while
    /// uncommitted changes come first.
    var otherPullRequests = 0
    /// `status` is a pull request's, and says its number.
    private var namesPullRequest = false

    /// Nil when there is nothing to show: a session that only answered a question.
    init?(
        work: SessionResults.Work?, trackedWork: [TrackedWorkItem] = [], ci: CommitCI? = nil, now: Date = Date()
    ) {
        lines = work?.changes.map { Lines(files: $0.fileCount, added: $0.added, removed: $0.removed) }
        if case .uncommitted = work?.changes?.mergeState, let merge = work?.changes?.mergeState {
            // Not in the pull request yet, however well that one is doing.
            var uncommitted = Self.status(of: merge)
            if let pr = work?.pullRequest.map({ Self.status(of: $0, now: now) }) { uncommitted.help += "\n\(pr.text) · \(pr.help)" }
            status = uncommitted
        } else if let pr = work?.pullRequest {
            status = Self.status(of: pr, now: now)
            namesPullRequest = true
        } else if let merge = work?.changes?.mergeState {
            status = Self.status(of: merge)
            if case .merged(_, let pushed) = merge, pushed != false, let ci = Status(ci, now: now) {
                status = Status(text: ci.text, symbol: ci.symbol, tone: ci.tone, help: "\(merge.detail)\n\(ci.help)")
            }
        } else if lines == nil, work?.canReview == true {
            status = Status(text: "Review", symbol: "eye", tone: .neutral, help: "Changes to review")
        } else if lines == nil, let item = trackedWork.first {
            status = Status(
                text: item.statusLine, symbol: "checklist", tone: item.needsInput ? .attention : .neutral,
                help: item.title)
        }
        otherPullRequests = work?.otherCreatedPRs.count ?? 0
        if work?.pullRequest != nil, !namesPullRequest { otherPullRequests += 1 }
        if lines == nil, status == nil, otherPullRequests == 0 { return nil }
    }

    /// Beside the pull request mark: nothing for one, unless another is already named.
    var otherPullRequestsText: String? {
        guard otherPullRequests > 0 else { return nil }
        if namesPullRequest { return "+\(otherPullRequests)" }
        return otherPullRequests > 1 ? "\(otherPullRequests)" : nil
    }

    private var otherPullRequestsLabel: String? {
        guard otherPullRequests > 0 else { return nil }
        let other = namesPullRequest ? "other " : ""
        return "\(otherPullRequests) \(other)pull request\(otherPullRequests == 1 ? "" : "s")"
    }

    /// How old an answer about an open pull request is, once that matters: it can move on
    /// without the app.
    private static func age(_ checkedAt: Date?, now: Date) -> String? {
        guard let checkedAt, now.timeIntervalSince(checkedAt) >= 3600 else { return nil }
        let hours = Int(now.timeIntervalSince(checkedAt) / 3600)
        return hours < 48 ? "\(hours)h ago" : "\(hours / 24)d ago"
    }

    static func status(of pr: BranchPR, checkedAt: Date?, now: Date = Date()) -> Status {
        let work = pr.snapshot
        return status(of: SessionResults.PullRequest(
            number: pr.number, title: pr.title, url: work.prURL, status: nil, state: pr.state, isDraft: pr.isDraft,
            checksLabel: work.checksLabel, reviewLabel: work.githubReviewLabel, checkedAt: checkedAt), now: now)
    }

    /// Without the pull request's number, where a link beside it says `number` already.
    func omittingNumber(_ number: Int?) -> Self {
        guard let number, let status, status.text.hasPrefix("#\(number) ") else { return self }
        var glance = self
        glance.status = Status(
            text: String(status.text.dropFirst("#\(number) ".count)), symbol: status.symbol, tone: status.tone,
            help: status.help)
        return glance
    }

    private static func status(of pr: SessionResults.PullRequest, now: Date) -> Status {
        var status = currentStatus(of: pr)
        if pr.state != .merged, pr.state != .closed, let age = age(pr.checkedAt, now: now) {
            status = Status(
                text: "\(status.text) · \(age)", symbol: status.symbol, tone: .neutral, help: status.help)
        }
        return status
    }

    private static func currentStatus(of pr: SessionResults.PullRequest) -> Status {
        let number = "#\(pr.number)"
        let help = [pr.title, pr.checksLabel, pr.reviewLabel].filter { !$0.isEmpty }.joined(separator: "\n")
        switch pr.state {
        case .merged:
            return Status(text: "\(number) Merged", symbol: GitHubSymbol.merge, tone: .good, help: help)
        case .closed:
            return Status(text: "\(number) Closed", symbol: "xmark.circle", tone: .neutral, help: help)
        case .open, nil:
            break
        }
        // GitHub's checks and Actions states share this label, so read the worst of them.
        let checks = pr.checksLabel.lowercased()
        if checks.contains("fail") || checks.contains("error") {
            return Status(text: "\(number) Failing", symbol: "xmark.circle.fill", tone: .bad, help: help)
        }
        if checks.contains("pending") || checks.contains("expected") {
            return Status(text: "\(number) Checks", symbol: "clock", tone: .neutral, help: help)
        }
        if pr.isDraft { return Status(text: "\(number) Draft", symbol: "pencil.circle", tone: .neutral, help: help) }
        if checks.contains("passed") || checks.contains("success") {
            return Status(text: "\(number) Checks", symbol: "checkmark.circle.fill", tone: .good, help: help)
        }
        return Status(text: "\(number) Open", symbol: GitHubSymbol.pullRequest, tone: .neutral, help: help)
    }

    private static func status(of merge: MergeState) -> Status {
        switch merge {
        case .uncommitted:
            return Status(text: "Uncommitted", symbol: "pencil.circle", tone: .attention, help: merge.detail)
        case .unmerged:
            return Status(text: "Not merged", symbol: "arrow.triangle.branch", tone: .neutral, help: merge.detail)
        case .merged(_, let pushed):
            return pushed == false
                ? Status(text: "Not pushed", symbol: "arrow.up.circle", tone: .attention, help: merge.detail)
                : Status(text: "Merged", symbol: GitHubSymbol.merge, tone: .good, help: merge.detail)
        }
    }

    /// Compact line count: exact under 1,000, then `1.2k` / `12k` / `1.2m`.
    static func compactCount(_ count: Int) -> String {
        guard count >= 0 else { return "0" }
        if count < 1_000 { return "\(count)" }
        if count < 9_950 {
            let tenths = (count + 50) / 100
            let whole = tenths / 10
            let frac = tenths % 10
            return frac == 0 ? "\(whole)k" : "\(whole).\(frac)k"
        }
        if count < 999_500 {
            return "\((count + 500) / 1_000)k"
        }
        if count < 9_950_000 {
            let tenths = (count + 50_000) / 100_000
            let whole = tenths / 10
            let frac = tenths % 10
            return frac == 0 ? "\(whole)m" : "\(whole).\(frac)m"
        }
        return "\((count + 500_000) / 1_000_000)m"
    }

    var accessibilityLabel: String {
        let changed = lines.map { "\($0.filesLabel) changed, \($0.added) added, \($0.removed) removed" }
        return [changed, status?.text, otherPullRequestsLabel].compactMap { $0 }.joined(separator: ", ")
    }

    var help: String {
        [lines.map { "\($0.filesLabel) changed" } ?? "", status?.help ?? "", otherPullRequestsLabel ?? "", "Click for details"].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

extension WorkGlance.Status.Tone {
    var tint: Color {
        switch self {
        case .good: return .pcodeSuccess
        case .neutral: return .secondary
        case .attention: return .pcodeAttention
        case .bad: return .pcodeError
        }
    }
}

// MARK: - Watching

/// Where each repository's branches are. Sessions in worktrees of one repository share a
/// look, so following many of them costs one Git process every few seconds.
actor RepoBranches {
    static let shared = RepoBranches()
    typealias Tips = [String: String]

    private let provider = GitDiffProvider()
    private let maxAge: TimeInterval
    private var repositories: [String: String] = [:]
    private var looks: [String: (startedAt: Date, tips: Task<Tips?, Never>)] = [:]

    init(maxAge: TimeInterval = 2) { self.maxAge = maxAge }

    /// Up to `maxAge` old. A caller comparing two looks then sees a move late, never misses it.
    func tips(in directory: String) async -> Tips? {
        var repository = repositories[directory]
        if repository == nil {
            repository = await provider.commonDirectory(of: directory)
            repositories[directory] = repository
        }
        guard let repository else { return nil }
        if let look = looks[repository], Date().timeIntervalSince(look.startedAt) < maxAge {
            return await look.tips.value
        }
        let provider = provider
        let tips = Task { await provider.branchTips(in: repository) }
        looks[repository] = (Date(), tips)
        return await tips.value
    }
}

/// What Git and GitHub say about a pane's changes. One per pane, so the title bar, Peek
/// and the details agree. Filled in by `WorkWatcher` while one is on screen.
@MainActor
final class WorkWatch: ObservableObject {
    @Published private(set) var mergeState: MergeState?
    @Published private(set) var branchPR: BranchPRs.Entry?
    /// The commit checked out in the session's own worktree.
    @Published private(set) var head: String?
    @Published private(set) var glance: WorkGlance?
    /// What pcode recorded of the session's worktrees.
    @Published private(set) var recorded: RecordedChanges?
    /// The pull requests pcode saw the session create, and those with GitHub's word on them.
    @Published private(set) var created = CreatedPRs()
    @Published private(set) var createdPRs: [SessionResults.CreatedPR] = []

    /// The commits it made in checkouts it shares, which `recorded` says nothing of.
    @Published private(set) var sharedCommits = SharedCommits()

    /// What CI says of the session's pushed work.
    @Published private(set) var commitCI: CommitCI?
    /// What the line under the answer says of it, if there is one.
    @Published private(set) var ciLine: CommitCI?
    private var ciSession: String?

    /// The one watcher doing the checks: the title bar and Peek can show the same pane.
    @Published private(set) var leader: UUID?

    private var checkout: String?
    private var followed: PRCheck?
    private var followedCreated: CreatedCheck?
    /// The last edit when `mergeState` was asked for.
    private var checkedEdit: Date?
    /// Whether the running turn has work a finished pull request can't have.
    @Published private(set) var hasNewEdits = false

    nonisolated init() {}

    func lead(_ watcher: UUID) {
        if leader == nil { leader = watcher }
    }

    func stopLeading(_ watcher: UUID) {
        if leader == watcher { leader = nil }
    }

    func show(_ glance: WorkGlance?) {
        if glance != self.glance { self.glance = glance }
    }

    /// What the merge state depends on. Rechecked when any of it changes, when a branch it
    /// was read from moves, and every minute in between.
    struct MergeCheck: Hashable {
        let directory: String
        let paths: [String]
        let base: String?
        let pullRequestMerged: Bool
        let isRunning: Bool
        /// The worktrees `paths` can't speak for.
        var recorded: RecordedChanges?
        /// Files that may have been edited again since the worktree went.
        var movedPaths: [String] = []
        /// Tells another edit of the same files from the last one.
        var lastEdit: Date?
        var lineCount = 0
        /// Whether the session is known to have made a commit. Without one, files edited and
        /// put back would look merged.
        var hasCommits = false
        /// An edit is being written, or waits for approval: its file may not have it yet.
        var isEditing = false
        /// The commit `pullRequestMerged` is about.
        var pullRequestHead: String?
    }

    struct RecordCheck: Hashable {
        let sessionID: String?
        let isRunning: Bool
    }

    /// pcode saves its record before a turn is over, so the read that starts here when
    /// `isRunning` changes has the turn's last word. Later ones see a worktree removed.
    func followRecord(_ check: RecordCheck) async {
        while !Task.isCancelled {
            let (latest, pulls, commits) = await Task.detached(priority: .utility) {
                (check.sessionID.flatMap { RecordedChanges.load(sessionID: $0) },
                 check.sessionID.map { CreatedPullRequest.load(sessionID: $0) } ?? [],
                 SharedCommits.load(sessionID: check.sessionID))
            }.value
            guard !Task.isCancelled else { return }
            if latest != recorded { recorded = latest }
            let latestPulls = CreatedPRs(sessionID: check.sessionID, prs: pulls)
            if latestPulls != created { created = latestPulls }
            if commits != sharedCommits { sharedCommits = commits }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// The session's changes: `edits` are what its edit tools reported. `isRunning` is the
    /// changes store's, which lasts until the turn's final record is in: without that, a file
    /// edited last would drop out of the count and come back.
    func files(edits: [FileDiff], in directory: String, isRunning: Bool) -> [FileDiff] {
        recorded?.files(with: edits, in: directory, isRunning: isRunning) ?? edits
    }

    /// While a turn runs only finished work is worth saying: the rest is still changing.
    static func shown(_ state: MergeState?, isRunning: Bool) -> MergeState? {
        guard isRunning else { return state }
        if case .merged(_, let pushed) = state, pushed != false { return state }
        return nil
    }

    func followMergeState(_ check: MergeCheck) async {
        let canCheck = (!check.paths.isEmpty || check.recorded != nil)
            && (!check.isRunning || (check.hasCommits && !check.isEditing))
        let isOutdated = check.isRunning && check.lastEdit != checkedEdit
        // The first look at a pane has no earlier edit to compare with.
        let isEdited = check.isRunning && (hasNewEdits || check.isEditing || (isOutdated && checkedEdit != nil))
        if isEdited != hasNewEdits { hasNewEdits = isEdited }
        let kept = canCheck && !isOutdated ? Self.shown(mergeState, isRunning: check.isRunning) : nil
        if kept != mergeState { mergeState = kept }
        checkedEdit = check.lastEdit
        guard canCheck else { return }
        if check.isRunning {
            // Edits come in bursts, and each one starts this again.
            try? await Task.sleep(for: .milliseconds(500))
        }
        let provider = GitDiffProvider()
        let repository = check.recorded?.main ?? check.directory
        while !Task.isCancelled {
            // Read first, so a branch that moves during the checks counts as moved after them.
            let tips = await RepoBranches.shared.tips(in: repository)
            var pullRequestMerged = check.pullRequestMerged
            if pullRequestMerged {
                // GitHub's answer says nothing about a commit made since.
                let checkout = await provider.worktreeCheckout(in: check.directory)
                pullRequestMerged = Self.commit(checkout) == check.pullRequestHead
            }
            var states = [await provider.mergeState(
                in: check.directory, absolutePaths: check.paths, base: check.base,
                pullRequestMerged: pullRequestMerged)]
            if let recorded = check.recorded {
                let asked = await provider.mergeState(of: recorded)
                // Files merged elsewhere say nothing of those Git can't speak for.
                if asked == nil { states.removeAll { $0?.distanceFromMerged ?? 0 < 2 } }
                states.append(asked)
                let moved = await provider.mergeState(in: recorded.main, absolutePaths: check.movedPaths)
                if case .uncommitted = moved { states.append(moved) }
            }
            let state = states.compactMap { $0 }.max { $0.distanceFromMerged < $1.distanceFromMerged }
            guard !Task.isCancelled else { return }
            let shown = Self.shown(state, isRunning: check.isRunning)
            if shown != mergeState { mergeState = shown }
            var isUncommitted = false
            if case .uncommitted = state { isUncommitted = check.isRunning }
            if isUncommitted != hasNewEdits { hasNewEdits = isUncommitted }
            await waitForMove(from: tips, of: state, in: repository)
        }
    }

    /// Returns when a branch `state` was read from has moved, or after a minute for what
    /// branches don't show, such as files edited elsewhere.
    private func waitForMove(
        from tips: RepoBranches.Tips?, of state: MergeState?, in repository: String
    ) async {
        guard let tips, let state else {
            try? await Task.sleep(for: .seconds(60))
            return
        }
        for tick in 1...20 {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            guard NSApp.isActive || tick.isMultiple(of: 3) else { continue }
            guard let latest = await RepoBranches.shared.tips(in: repository) else { continue }
            let branch = checkout?.split(separator: " ").first.map(String.init)
            if Self.moved(from: tips, to: latest, base: state.base, branch: branch) { return }
        }
    }

    /// Whether the session's own branch or either copy of the one its work goes to moved.
    /// Others in the repository move all the time.
    static func moved(
        from old: RepoBranches.Tips, to new: RepoBranches.Tips, base: String, branch: String?
    ) -> Bool {
        ["refs/heads/\(base)", "refs/remotes/origin/\(base)", branch].compactMap { $0 }.contains { old[$0] != new[$0] }
    }

    /// See `CommitCIs.Check`.
    struct SharedCommits: Hashable {
        var sessionID: String?
        var size = 0

        /// What `session_commits.py` saved.
        static func load(sessionID: String?, sessions: URL = SessionInfo.root) -> Self {
            guard let sessionID, PCode.valid(sessionID, length: 1...64) else { return Self(sessionID: sessionID) }
            let file = sessions.appendingPathComponent(sessionID, isDirectory: true).appendingPathComponent("commits.jsonl")
            let size = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
            return Self(sessionID: sessionID, size: size ?? 0)
        }
    }

    struct CreatedPRs: Hashable {
        var sessionID: String?
        var prs: [CreatedPullRequest] = []
    }

    /// Whose they are matters: the pane's next session can be in a project with another account.
    struct CreatedCheck: Hashable {
        let project: String
        let created: [CreatedPullRequest]

        init(project: String, sessionID: String?, created: CreatedPRs) {
            self.project = project
            self.created = created.sessionID == sessionID ? created.prs : []
        }
    }

    func followCreated(_ check: CreatedCheck) async {
        followedCreated = check
        await CreatedPRStore.shared.follow(check.created, project: check.project) { [weak self] shown in
            if let self, self.createdPRs != shown { self.createdPRs = shown }
        }
    }

    func promptCreated() async {
        guard let check = followedCreated else { return }
        await CreatedPRStore.shared.refreshIfDue(check.created, project: check.project, prompted: true)
        let shown = CreatedPRStore.shared.shown(check.created, project: check.project)
        if followedCreated == check, createdPRs != shown { createdPRs = shown }
    }

    struct CICheck: Hashable {
        let check: CommitCIs.Check?
        let isRunning: Bool
    }

    /// Follow CI during a turn too, so what it says is known when the answer lands and the line
    /// under it is there from the start.
    func followCommitCI(_ follow: CICheck, store: CommitCIs = .shared) async {
        if follow.isRunning { ciLine = nil }
        if follow.check?.sessionID != ciSession {
            ciSession = follow.check?.sessionID
            (commitCI, ciLine) = (nil, nil)
        }
        guard let check = follow.check else { return }
        // An answer about the commit before isn't about this one.
        showCI(store.entry(for: check)?.ci, isRunning: follow.isRunning)
        while !Task.isCancelled {
            await store.refreshIfDue(check)
            guard !Task.isCancelled else { return }
            showCI(store.entry(for: check)?.ci, isRunning: follow.isRunning)
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func showCI(_ ci: CommitCI?, isRunning: Bool = false, now: Date = Date()) {
        if ci != commitCI { commitCI = ci }
        let line = CommitCI.line(after: ciLine, ci, isRunning: isRunning, now: now)
        if line != ciLine { ciLine = line }
    }

    struct PRCheck: Hashable {
        let project: String
        let directory: String

        @MainActor
        init(pane: SessionPane, workspace: Workspace) {
            project = workspace.projectPath(for: pane)
            directory = pane.workDirectory
        }
    }

    /// Follow the branch's pull request whatever the plan or the Board says, during a turn
    /// too, since someone can open or merge it at any time. Git is asked often, as the answer
    /// must never outlive the commit it was about; GitHub only when due, and not while the
    /// app is in the background.
    func followPullRequest(_ check: PRCheck) async {
        followed = check
        guard !check.project.isEmpty else { return }
        let provider = GitDiffProvider()
        while !Task.isCancelled {
            let checkout = await provider.worktreeCheckout(in: check.directory)
            guard !Task.isCancelled else { return }
            show(check, checkout)
            if let checkout, NSApp.isActive {
                await BranchPRs.shared.refreshIfDue(
                    project: check.project, directory: check.directory, checkout: checkout)
                await showCurrent(check)
                guard !Task.isCancelled else { return }
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }

    /// Ask GitHub now rather than when next due, unless it was only just asked.
    func promptPullRequest(_ check: PRCheck) async {
        guard !check.project.isEmpty,
              let checkout = await GitDiffProvider().worktreeCheckout(in: check.directory) else { return }
        await BranchPRs.shared.refreshIfDue(
            project: check.project, directory: check.directory, checkout: checkout, prompted: true)
        await showCurrent(check)
    }

    /// GitHub takes a while to answer, and the commit or the pane's directory can change
    /// meanwhile: show only what is known of the present ones.
    private func showCurrent(_ check: PRCheck) async {
        let checkout = await GitDiffProvider().worktreeCheckout(in: check.directory)
        guard !Task.isCancelled, followed == nil || followed == check else { return }
        show(check, checkout)
    }

    private static func commit(_ checkout: String?) -> String? {
        checkout?.split(separator: " ").last.map(String.init)
    }

    func refreshPullRequest(_ check: PRCheck) async throws {
        guard let checkout = await GitDiffProvider().worktreeCheckout(in: check.directory) else { return }
        do {
            try await BranchPRs.shared.refresh(
                project: check.project, directory: check.directory, checkout: checkout)
        } catch {
            await showCurrent(check)
            throw error
        }
        await showCurrent(check)
    }

    private func show(_ check: PRCheck, _ checkout: String?) {
        let entry = checkout.flatMap { checkout in
            Self.shown(
                BranchPRs.shared.entry(for: check.directory, checkout: checkout),
                carrying: branchPR, from: self.checkout, to: checkout)
        }
        self.checkout = checkout
        if entry != branchPR { branchPR = entry }
        let commit = Self.commit(checkout)
        if commit != head { head = commit }
    }

    /// GitHub's answer about this commit, else what still holds of the last one. A failed
    /// request leaves an entry with no answer in it.
    static func shown(
        _ entry: BranchPRs.Entry?, carrying last: BranchPRs.Entry?, from old: String?, to new: String
    ) -> BranchPRs.Entry? {
        if let entry, entry.checkedAt != nil { return entry }
        return carriedOver(last, from: old, to: new) ?? entry
    }

    /// An open pull request takes the branch's next commit, so it stays up until GitHub
    /// answers about that one, without the old commit's checks. A finished one doesn't:
    /// "merged" would be said of work that isn't.
    static func carriedOver(
        _ entry: BranchPRs.Entry?, from old: String?, to new: String
    ) -> BranchPRs.Entry? {
        func branch(_ checkout: String) -> Substring? { checkout.split(separator: " ").first }
        guard let entry, let pr = entry.pr, pr.state == .open, let old, branch(old) == branch(new) else { return nil }
        return BranchPRs.Entry(
            checkout: new,
            pr: BranchPR(
                number: pr.number, title: pr.title, url: pr.url, state: pr.state, isDraft: pr.isDraft,
                branch: pr.branch, base: pr.base, checks: "", reviews: ""),
            checkedAt: entry.checkedAt, attemptedAt: entry.attemptedAt)
    }
}

extension SessionResults.Work {
    /// For edits made after the merge: "merged" would be said of them too.
    var withoutMergedPullRequest: Self {
        guard pullRequest?.state == .merged else { return self }
        var work = self
        work.pullRequest = nil
        return work
    }
}

extension SessionPane {
    /// Where the session runs, which can be a worktree of the folder the pane was opened in.
    @MainActor var workDirectory: String { changesStore.sessionDirectory ?? directory }
}

/// Keeps a pane's `workWatch` current while the pane is on screen. Draws nothing.
struct WorkWatcher: View {
    @ObservedObject var pane: SessionPane
    let workspace: Workspace
    /// The review item, tracked work and the saved session's project.
    @ObservedObject private var resources: Workspace.Resources
    @ObservedObject private var changesStore: SessionChangesStore
    @ObservedObject private var watch: WorkWatch
    /// An open pull request's answer ages while nothing else here changes.
    @State private var now = Date()
    @State private var id = UUID()
    @State private var isOnScreen = false

    init(pane: SessionPane, workspace: Workspace) {
        self.pane = pane
        self.workspace = workspace
        resources = workspace.resources
        changesStore = pane.changesStore
        watch = pane.workWatch
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .background { if watch.leader == id { checks } }
            .onAppear { isOnScreen = true; watch.lead(id) }
            .onDisappear { isOnScreen = false; watch.stopLeading(id) }
            .onChange(of: watch.leader) { _, leader in
                if leader == nil, isOnScreen { watch.lead(id) }
            }
    }

    @ViewBuilder private var checks: some View {
        let item = pane.sessionID.flatMap { resources.reviewItems[$0] }
        let review = item?.snapshot
        let changes = watch.files(
            edits: changesStore.sessionFiles, in: pane.workDirectory, isRunning: changesStore.isTurnRunning)
        let mergeCheck = mergeCheck(review: review, changes: changes)
        let recordCheck = WorkWatch.RecordCheck(sessionID: pane.sessionID, isRunning: pane.isTurnInFlight)
        let prCheck = WorkWatch.PRCheck(pane: pane, workspace: workspace)
        let work = SessionResults.work(
            review: review, reviewCheckedAt: item?.checkedAt, reviewable: review?.showsChange ?? false,
            branchPR: watch.branchPR?.pr, branchPRCheckedAt: watch.branchPR?.checkedAt, head: watch.head,
            changes: changes, mergeState: watch.mergeState, createdPRs: watch.createdPRs)
        let createdCheck = WorkWatch.CreatedCheck(
            project: prCheck.project, sessionID: pane.sessionID, created: watch.created)
        let ciCheck = WorkWatch.CICheck(
            check: CommitCIs.Check(
                project: prCheck.project, sessionID: pane.sessionID, recorded: watch.recorded,
                madeInShared: watch.sharedCommits.sessionID == pane.sessionID ? watch.sharedCommits.size : 0),
            isRunning: pane.isTurnInFlight)
        let hasLanded = watch.mergeState?.distanceFromMerged == 0 && watch.branchPR?.pr?.state == .open
        let glance = WorkGlance(
            work: watch.hasNewEdits ? work?.withoutMergedPullRequest : work,
            trackedWork: pane.sessionID.map { resources.taskBoard.trackedWork(for: $0) } ?? [],
            ci: watch.hasNewEdits ? nil : watch.commitCI, now: now)
        Color.clear
            .task(id: recordCheck) { await watch.followRecord(recordCheck) }
            .task {
                while !Task.isCancelled {
                    now = Date()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .task(id: mergeCheck) { await watch.followMergeState(mergeCheck) }
            .task(id: prCheck) { await watch.followPullRequest(prCheck) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await watch.promptPullRequest(prCheck) }
                Task { await watch.promptCreated() }
                Task { if let check = ciCheck.check { await CommitCIs.shared.refreshIfDue(check, prompted: true) } }
            }
            .task(id: ciCheck) { await watch.followCommitCI(ciCheck) }
            .task(id: createdCheck) { await watch.followCreated(createdCheck) }
            // An open pull request's status covers the merge until GitHub answers.
            // GitHub can take some seconds to notice a push.
            .task(id: hasLanded) {
                guard hasLanded else { return }
                for _ in 0..<5 {
                    await watch.promptPullRequest(prCheck)
                    try? await Task.sleep(for: .seconds(6))
                    guard !Task.isCancelled else { return }
                }
            }
            .onChange(of: glance, initial: true) { _, glance in watch.show(glance) }
            .onChange(of: watch.recorded, initial: true) { _, recorded in
                changesStore.setRecordedChanges(recorded, isRunning: pane.isTurnInFlight)
            }
            .onChange(of: pane.isTurnInFlight) { _, isRunning in
                changesStore.setRecordedChanges(watch.recorded, isRunning: isRunning)
            }
    }

    private func mergeCheck(review: WorkSnapshot?, changes: [FileDiff]) -> WorkWatch.MergeCheck {
        let directory = pane.workDirectory
        let paths = RecordedChanges.checkedPaths(changes, recorded: watch.recorded, in: directory)
        let pr = SessionResults.pullRequest(review: review, branchPR: watch.branchPR?.pr, head: watch.head)?.pr
        return WorkWatch.MergeCheck(
            directory: directory, paths: paths, base: pr.flatMap { $0.base.isEmpty ? nil : $0.base },
            pullRequestMerged: pr?.prState?.uppercased() == "MERGED", isRunning: pane.isTurnInFlight,
            recorded: watch.recorded?.toAsk,
            movedPaths: watch.recorded?.movedPaths(changesStore.sessionFiles, in: directory) ?? [],
            lastEdit: changesStore.sessionFiles.map(\.lastModifiedAt).max(),
            lineCount: changes.reduce(0) { $0 + $1.added + $1.removed },
            hasCommits: watch.recorded?.hasCommits == true,
            isEditing: changesStore.sessionFiles.contains(where: \.isStreaming),
            pullRequestHead: watch.head)
    }
}

// MARK: - Drawing

/// The look the changes and the attachments share: two buttons side by side, for what came out
/// of the session. Strong enough to read as something to click.
struct SessionOutputPill: ViewModifier {
    static let spacing: CGFloat = 5
    static let height: CGFloat = 20
    let isActive: Bool
    /// None beside an `OutputCounter`, which fills the pill's end itself.
    var padding = EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)

    func body(content: Content) -> some View {
        content
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .padding(padding)
            .frame(height: Self.height)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(isActive ? 0.15 : 0.09)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.primary.opacity(isActive ? 0.18 : 0.12)))
            .contentShape(Capsule())
    }
}

/// The status as one item: counts and where they stand, or without the words where it is tight.
struct WorkStatusButton<Details: View>: View {
    let glance: WorkGlance?
    /// Off where the words would take their room from the session's name.
    var showsWords = true
    /// The file total just went up.
    var isLit = false
    var onShow: (() -> Void)?
    @ViewBuilder let details: (_ close: @escaping () -> Void) -> Details
    @State private var isShown = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            if let glance {
                Button {
                    isShown.toggle()
                    if isShown { onShow?() }
                } label: {
                    ViewThatFits(in: .horizontal) {
                        if showsWords {
                            if glance.lines != nil { label(glance, showsText: true, namesFiles: true) }
                            label(glance, showsText: true)
                        }
                        label(glance, showsText: false)
                    }
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help(glance.help)
                .accessibilityLabel(glance.accessibilityLabel)
                .accessibilityHint("Shows the changes")
                .floatingCard(
                    isPresented: $isShown, edge: .below, alignment: .leading, growsLeftPast: WorkDetailsLayout.minWidth
                ) {
                    details { isShown = false }
                }
            }
        }
        // The card must not reopen by itself with the next change.
        .onChange(of: glance == nil) { _, gone in
            if gone { isShown = false; hovered = false }
        }
    }

    /// The status keeps its words longer than the total does: the symbol says "files" too.
    private func label(_ glance: WorkGlance, showsText: Bool, namesFiles: Bool = false) -> some View {
        HStack(spacing: 4) {
            if let lines = glance.lines {
                // The Files tab's symbol, not a plus and minus: those read as counting lines.
                OutputCounter(symbol: "doc.text", total: lines.files, noun: namesFiles ? "file" : nil, isLit: isLit)
                if !lines.isEmpty {
                    HStack(spacing: 4) {
                        Text(verbatim: "+\(WorkGlance.compactCount(lines.added))")
                            .foregroundStyle(addedColor)
                        Text(verbatim: "\u{2212}\(WorkGlance.compactCount(lines.removed))")
                            .foregroundStyle(removedColor)
                    }
                    // At once: fading, the old counts show through the new ones.
                    .contentTransition(.identity)
                }
            }
            if let status = glance.status {
                HStack(spacing: 3) {
                    Image(symbol: status.symbol).font(.system(size: 9.5, weight: .semibold))
                    if showsText { Text(status.text) }
                }
                .foregroundStyle(status.tone.tint)
                .padding(.leading, glance.lines == nil ? 0 : 2)
            }
            if glance.otherPullRequests > 0 {
                HStack(spacing: 2) {
                    Image(symbol: GitHubSymbol.pullRequest).font(.system(size: 9.5, weight: .semibold))
                    if let count = glance.otherPullRequestsText { Text(verbatim: count) }
                }
                .foregroundStyle(.secondary)
                .padding(.leading, glance.lines == nil && glance.status == nil ? 0 : 2)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .modifier(SessionOutputPill(
            isActive: hovered || isShown,
            padding: .init(top: 0, leading: glance.lines == nil ? 8 : 0, bottom: 0, trailing: 8)))
        .animation(Motion.outputCount(reduceMotion: reduceMotion), value: glance.lines?.files)
    }

    private var addedColor: Color {
        colorScheme == .dark ? .mint : Color(red: 0, green: 0.42, blue: 0.27)
    }

    private var removedColor: Color {
        colorScheme == .dark ? Color(red: 1, green: 0.47, blue: 0.47) : Color(red: 0.74, green: 0.12, blue: 0.17)
    }
}

/// Asks for at least `minIdeal` when it has anything to show, though it draws and accepts less.
/// The title bar labels its controls by the room the ideal widths leave; without this they
/// would change each time a turn starts and ends, as the status loses and regains its words.
///
/// It also offers its content less than there is by `leaving`, so the status drops its words
/// while the names before it still have room, rather than after they are gone.
struct SteadyIdealWidth: Layout {
    let minIdeal: CGFloat
    var leaving: CGFloat = 0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let offer = ProposedViewSize(width: proposal.width.map { max($0 - leaving, 0) }, height: proposal.height)
        var size = subviews.first?.sizeThatFits(offer) ?? .zero
        if proposal.width == nil, size.width > 0 { size.width = max(size.width, minIdeal) }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(bounds.size))
    }
}

/// An open session's status, which it also keeps current while on screen.
struct WorkTitleStatus: View {
    let pane: SessionPane
    let workspace: Workspace
    /// In Peek there is no Inspector to open files in.
    var inPeek = false
    var showsWords = true
    /// The pull request a link beside this names.
    var linkedPullRequest: Int?
    var onShow: (() -> Void)?
    @ObservedObject private var watch: WorkWatch
    @State private var isLit = false
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    init(
        pane: SessionPane, workspace: Workspace, inPeek: Bool = false, showsWords: Bool = true,
        linkedPullRequest: Int? = nil, onShow: (() -> Void)? = nil
    ) {
        self.showsWords = showsWords
        self.linkedPullRequest = linkedPullRequest
        self.pane = pane
        self.workspace = workspace
        self.inPeek = inPeek
        self.onShow = onShow
        watch = pane.workWatch
    }

    var body: some View {
        WorkStatusButton(
            glance: watch.glance?.omittingNumber(linkedPullRequest), showsWords: showsWords, isLit: isLit,
            onShow: onShow
        ) { close in
            WorkDetails {
                PaneResultView(
                    pane: pane, workspace: workspace, scope: .work, theme: .make(for: surfaceColors),
                    canOpenInspector: !inPeek,
                    onLeave: {
                        close()
                        guard !inPeek else { return }
                        // The status can belong to a split's other column.
                        workspace.select(pane)
                        workspace.dismissDockedConductorIfNeeded()
                    })
            }
        }
        .background { WorkWatcher(pane: pane, workspace: workspace) }
        .background { OutputRiseWatcher(pane: pane, total: watch.glance?.lines?.files ?? 0, isLit: $isLit) }
        // Two sessions in one folder have the same checks to run, for different watches.
        .id(pane.id)
    }
}

/// A closed session's status: its pull request, its tracked work, and the changes pcode
/// recorded in its worktree. The edits in its transcript aren't loaded.
struct ClosedWorkStatus: View {
    let sessionID: String
    let directory: String
    /// Whose GitHub account is asked about the pull requests it created.
    let project: String
    let workspace: Workspace
    /// The review item and tracked work.
    @ObservedObject private var resources: Workspace.Resources
    var showsWords = true
    var onShow: (() -> Void)?
    /// The commit the session's worktree is on now, so a pull request that merged before later
    /// commits isn't shown as theirs. Nil in a main checkout, or once the worktree is gone.
    @State private var head: String?
    @State private var recorded: RecordedChanges?
    @State private var patches = ClosedSessionPatches()
    @State private var mergeState: MergeState?
    @State private var createdPRs: [SessionResults.CreatedPR] = []
    @Environment(\.pcodeSurfaceColors) private var surfaceColors

    init(
        sessionID: String, directory: String, project: String, workspace: Workspace, showsWords: Bool = true,
        onShow: (() -> Void)? = nil
    ) {
        self.sessionID = sessionID
        self.directory = directory
        self.project = project
        self.workspace = workspace
        resources = workspace.resources
        self.showsWords = showsWords
        self.onShow = onShow
    }

    var body: some View {
        let item = resources.reviewItems[sessionID]
        let results = SessionResults.build(
            tree: ConversationTree(), review: item?.snapshot, reviewCheckedAt: item?.checkedAt, head: head,
            changes: recorded?.diffs ?? [], mergeState: mergeState, createdPRs: createdPRs,
            trackedWork: resources.taskBoard.trackedWork(for: sessionID))
        WorkStatusButton(
            glance: WorkGlance(work: results.work, trackedWork: results.trackedWork),
            showsWords: showsWords, onShow: onShow
        ) { _ in
            WorkDetails {
                ResultCard(
                    results: results, scope: .work, theme: .make(for: surfaceColors), directory: directory,
                    actions: actions(item))
            }
        }
        .task(id: [sessionID, directory]) {
            let id = sessionID
            let provider = GitDiffProvider()
            let latest = await Task.detached { RecordedChanges.load(sessionID: id) }.value
            let state = if let latest { await provider.mergeState(of: latest) } else { MergeState?.none }
            let checkout = await provider.worktreeCheckout(in: directory)
            guard !Task.isCancelled else { return }
            recorded = latest
            mergeState = state
            head = checkout?.split(separator: " ").last.map(String.init)
        }
        .task(id: [sessionID, project]) {
            let id = sessionID
            let created = await Task.detached { CreatedPullRequest.load(sessionID: id) }.value
            guard !Task.isCancelled else { return }
            await CreatedPRStore.shared.follow(created, project: project) { shown in
                if createdPRs != shown { createdPRs = shown }
            }
        }
    }

    private func actions(_ item: ReviewItem?) -> ResultCardActions {
        var actions = ResultCardActions()
        actions.fileDiff = { [patches] file in patches.diff(of: file) }
        actions.loadFileDiffs = { [patches, recorded] in await patches.load(recorded) }
        actions.fileDiffSource = .init(recorded: recorded)
        if let item {
            actions.refreshReview = { [weak workspace] in try await workspace?.refreshReview(item) }
        }
        return actions
    }
}

extension TranscriptTheme {
    @MainActor static func make(for colors: SurfaceColors) -> Self {
        make(background: NSColor(colors.background), foreground: NSColor(colors.foreground))
    }
}

enum WorkDetailsLayout {
    static let minWidth: CGFloat = 440
    static let maxWidth: CGFloat = 800
    /// As tall as this even where the window has less room than it under the status.
    static let leastMaxHeight: CGFloat = 420
    static let padding: CGFloat = 12

    /// As tall as its content while the window has `room` for it, as the diff beside it is.
    static func height(content: CGFloat, room: CGFloat) -> CGFloat {
        min(max(content, 60), max(room, leastMaxHeight))
    }

    /// `filesWidth` is what the changed files need. Scroll bars that always show take room too.
    static func width(
        filesWidth: CGFloat, scrollerStyle: NSScroller.Style = NSScroller.preferredScrollerStyle
    ) -> CGFloat {
        let scroller = scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        return min(max(filesWidth + 2 * padding + scroller, minWidth), maxWidth)
    }
}

/// The card the status opens: as wide as its file names, up to a limit, and as tall as its
/// content, up to the window's edge. Past that the names are cut and the content scrolls.
struct WorkDetails<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var contentHeight: CGFloat = 0
    @State private var filesWidth: CGFloat = 0
    @Environment(\.floatingCardRoom) private var room

    var body: some View {
        ScrollView(.vertical) {
            content()
                .padding(WorkDetailsLayout.padding)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .onPreferenceChange(ChangedFilesWidthKey.self) { filesWidth = $0 }
        .frame(
            width: WorkDetailsLayout.width(filesWidth: filesWidth),
            height: WorkDetailsLayout.height(content: contentHeight, room: room))
    }
}
