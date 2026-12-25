import AppKit
import Foundation

/// A pull request pcode saw one of the session's commands create, in any repository
/// (`src/pcode/session_prs.py`). For display only: these say nothing about whether the
/// session's own changes are merged.
struct CreatedPullRequest: Hashable, Identifiable, Sendable {
    let repo: String
    let number: Int
    let url: URL
    /// False when the command's output could also have named the branch's earlier one.
    var isConfirmed: Bool
    /// When the command began.
    var startedAt: Date

    var id: String { url.absoluteString.lowercased() }

    private struct Row: Decodable {
        let repo: String
        let number: Int
        let confirmed: Bool
        let startedAt: Double
    }

    /// Newest first. A line that can't be read is left out.
    static func load(sessionID: String, sessions: URL = SessionInfo.root) -> [Self] {
        guard PCode.valid(sessionID, length: 1...64) else { return [] }
        let file = sessions.appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent("pull-requests.jsonl")
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        var found: [String: Self] = [:]
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let row = try? decoder.decode(Row.self, from: Data(line)), row.number > 0,
                  row.repo.wholeMatch(of: /[A-Za-z0-9-]+\/[A-Za-z0-9_.-]+/) != nil,
                  !row.repo.hasSuffix("/."), !row.repo.hasSuffix("/.."),
                  let url = URL(string: "https://github.com/\(row.repo)/pull/\(row.number)") else { continue }
            var pr = Self(
                repo: row.repo, number: row.number, url: url, isConfirmed: row.confirmed,
                startedAt: Date(timeIntervalSince1970: row.startedAt))
            if let earlier = found[pr.id] {
                pr.isConfirmed = pr.isConfirmed || earlier.isConfirmed
                pr.startedAt = min(pr.startedAt, earlier.startedAt)
            }
            found[pr.id] = pr
        }
        return found.values.sorted { ($0.startedAt, $0.number) > ($1.startedAt, $1.number) }
    }
}

/// What GitHub last said of the pull requests sessions created. Nothing polls on its own:
/// a status on screen follows its session's.
@MainActor final class CreatedPRStore {
    static let shared = CreatedPRStore()

    struct Status: Decodable, Equatable, Sendable {
        let repo: String
        let number: Int
        let title: String
        let state: BranchPR.State
        let isDraft: Bool
        let createdAt: String
        let checks: String
        let reviews: String
    }

    /// The account asked with is the project's, so answers aren't shared between projects.
    private struct Key: Hashable { let project: String; let id: String }

    private struct Entry {
        var status: Status?
        var checkedAt: Date?
        var attemptedAt: Date
    }

    private let run: BranchPRs.Run
    private let trusted: @Sendable (String) -> Bool
    private var entries: [Key: Entry] = [:]
    /// The request under way for each, so whoever else wants the answer can wait for it.
    private var asking: [Key: Task<Void, Never>] = [:]

    init(run: @escaping BranchPRs.Run = { NativeCommands.runPcode($0, directory: $1, timeout: 30) },
         trusted: @escaping @Sendable (String) -> Bool = { FolderTrust.shared.isTrusted($0) }) {
        self.run = run
        self.trusted = trusted
    }

    /// Whether GitHub may be asked with this project's account.
    func canAsk(from project: String) -> Bool { trusted(project) }

    /// `created` with what is known of each. One that GitHub says is older than the command
    /// was only found by it, and is left out. An unconfirmed one waits for that answer, unless
    /// there won't be one.
    func shown(_ created: [CreatedPullRequest], project: String) -> [SessionResults.CreatedPR] {
        let isTrusted = trusted(project)
        return created.compactMap { pr in
            let entry = entries[Key(project: project, id: pr.id)]
            if !pr.isConfirmed, isTrusted, entry == nil { return nil }
            if let made = entry?.status.flatMap({ TimeFormat.parseISO8601($0.createdAt) }),
               made < pr.startedAt.addingTimeInterval(-60) { // The two clocks can differ.
                return nil
            }
            return .init(
                pr, status: entry?.status, checkedAt: entry?.checkedAt,
                isUnavailable: !isTrusted || (entry != nil && entry?.status == nil))
        }
    }

    /// Returns once what was due is answered, including by a request someone else began.
    func refreshIfDue(
        _ created: [CreatedPullRequest], project: String, now: Date = Date(), prompted: Bool = false
    ) async {
        guard !created.isEmpty, trusted(project) else { return }
        let due = created.filter { pr in
            let key = Key(project: project, id: pr.id)
            guard asking[key] == nil else { return false }
            guard let entry = entries[key] else { return true }
            let wait = BranchPRs.wait(for: entry.status?.state, prompted: prompted)
            return now.timeIntervalSince(entry.attemptedAt) >= wait
        }
        let underway = created.compactMap { asking[Key(project: project, id: $0.id)] }
        if !due.isEmpty {
            let keys = due.map { Key(project: project, id: $0.id) }
            // Its own task: a caller that goes away must not lose the answer for the others.
            let request = Task {
                for (repo, prs) in Dictionary(grouping: due, by: { $0.repo.lowercased() }) {
                    for start in stride(from: 0, to: prs.count, by: 50) {
                        await ask(repo, Array(prs[start...].prefix(50)), project: project)
                    }
                }
                for key in keys { asking[key] = nil }
            }
            for key in keys { asking[key] = request }
            await request.value
        }
        for request in underway { await request.value }
    }

    private func ask(_ repo: String, _ prs: [CreatedPullRequest], project: String) async {
        let run = self.run
        let arguments = ["--session-pr-status", project, repo] + prs.map { String($0.number) }
        let result = await Task.detached(priority: .utility) { run(arguments, project) }.value
        var answers: [Int: Status] = [:]
        if result.status == 0 {
            let decoder = JSONDecoder()
            for line in result.output.split(separator: "\n") {
                guard let status = try? decoder.decode(Status.self, from: Data(line.utf8)),
                      status.repo.lowercased() == repo else { continue }
                answers[status.number] = status
            }
        }
        let now = Date()
        for pr in prs {
            let key = Key(project: project, id: pr.id)
            var entry = entries[key] ?? Entry(attemptedAt: now)
            entry.attemptedAt = now
            // A failure keeps the last answer, and the card shows its age.
            if let status = answers[pr.number] {
                entry.status = status
                entry.checkedAt = now
            }
            entries[key] = entry
        }
    }

    /// Keep `show` current until cancelled. GitHub isn't asked while the app is in the background.
    func follow(
        _ created: [CreatedPullRequest], project: String, show: ([SessionResults.CreatedPR]) -> Void
    ) async {
        show(shown(created, project: project))
        guard !created.isEmpty else { return }
        while !Task.isCancelled {
            if NSApp.isActive { await refreshIfDue(created, project: project) }
            guard !Task.isCancelled else { return }
            show(shown(created, project: project))
            try? await Task.sleep(for: .seconds(10))
        }
    }
}

extension SessionResults {
    /// One of the pull requests the session created, wherever it is.
    struct CreatedPR: Equatable, Identifiable {
        let id: String
        let repo: String
        let number: Int
        let url: URL
        var title = ""
        var state: BranchPR.State?
        var isDraft = false
        var checksLabel = ""
        var reviewLabel = ""
        var checkedAt: Date?
        /// GitHub can't be asked, or gave no answer.
        var isUnavailable = false

        init(
            _ pr: CreatedPullRequest, status: CreatedPRStore.Status? = nil, checkedAt: Date? = nil,
            isUnavailable: Bool = false
        ) {
            id = pr.id
            repo = pr.repo
            number = pr.number
            url = pr.url
            self.checkedAt = checkedAt
            self.isUnavailable = isUnavailable
            guard let status else { return }
            title = status.title
            state = status.state
            isDraft = status.isDraft
            guard status.state == .open else { return }
            var labels = WorkSnapshot(sessionID: "", status: .manual, reason: "")
            labels.checks = status.checks
            labels.reviews = status.reviews
            // What wasn't reported isn't worth a word in a list.
            checksLabel = status.checks == "NONE" ? "" : labels.checksLabel
            reviewLabel = status.reviews == "NONE" ? "" : labels.githubReviewLabel
        }
    }
}

extension SessionResults.Work {
    /// Those the card doesn't already show as the branch's own.
    var otherCreatedPRs: [SessionResults.CreatedPR] {
        let own = pullRequest?.url?.absoluteString.lowercased()
        return createdPRs.filter { $0.id != own }
    }
}
