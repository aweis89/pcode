import AppKit
import Foundation

/// The GitHub pull request a checkout's branch is in, for the title bar and result card. Display
/// only: whether work may be completed or merged is the Board's review check, not this.
struct BranchPR: Decodable, Equatable, Sendable {
    enum State: String, Decodable, Sendable { case open = "OPEN", merged = "MERGED", closed = "CLOSED" }
    let number: Int
    let title: String
    let url: String
    let state: State
    let isDraft: Bool
    let branch: String
    let base: String
    let checks: String
    let reviews: String

    /// In the shape the card already draws, with its link validation and labels.
    var snapshot: WorkSnapshot {
        var work = WorkSnapshot(sessionID: "", status: .manual, reason: "")
        work.source = .pullRequest
        work.number = number
        work.title = title
        work.url = url
        work.branch = branch
        work.base = base
        work.checks = checks
        work.reviews = reviews
        work.prState = state.rawValue
        work.prDraft = isDraft
        return work
    }
}

struct BranchPRError: LocalizedError {
    var errorDescription: String? { "Could not check GitHub for this branch's pull request." }
}

/// Last answers by worktree, so switching sessions neither blanks a card nor asks again.
/// Nothing polls on its own: a visible card asks when its answer is due.
@MainActor final class BranchPRs {
    static let shared = BranchPRs()
    typealias Run = @Sendable ([String], String) -> (status: Int32, output: String)

    struct Entry: Equatable {
        /// The branch and commit it was asked for: a new commit or branch needs a new answer.
        let checkout: String
        var pr: BranchPR?
        /// When GitHub last answered. Nil until it has.
        var checkedAt: Date?
        var attemptedAt: Date
        /// GitHub was asked about this very branch and commit and has none.
        var hasNone = false

        /// Whether this is about `branch`, not one that was checked out before it.
        func isAbout(_ branch: String?) -> Bool {
            branch.map { checkout.hasPrefix("refs/heads/\($0) ") } ?? false
        }

        /// `prompted` when something suggests the answer changed: the user came back to the
        /// app, or the work was merged.
        func isDue(checkout: String, now: Date = Date(), prompted: Bool = false) -> Bool {
            guard self.checkout == checkout else { return true }
            return now.timeIntervalSince(attemptedAt) >= wait(for: pr?.state, prompted: prompted)
        }
    }

    /// An open PR can change any minute, and one can be opened for a commit already
    /// pushed. A finished one rarely changes without a new commit.
    nonisolated static func wait(for state: BranchPR.State?, prompted: Bool) -> TimeInterval {
        switch state {
        case .merged, .closed: 300
        case .open: prompted ? 5 : 30
        case nil: prompted ? 5 : 60
        }
    }

    private let run: Run
    private let trusted: @Sendable (String) -> Bool
    private var entries: [String: Entry] = [:]
    private var asking = Set<String>()

    init(run: @escaping Run = { NativeCommands.runPcode($0, directory: $1, timeout: 30) },
         trusted: @escaping @Sendable (String) -> Bool = { FolderTrust.shared.isTrusted($0) }) {
        self.run = run
        self.trusted = trusted
    }

    /// Only an answer about what is checked out now: after the branch moves on, "merged"
    /// would be said of work that isn't.
    func entry(for directory: String, checkout: String) -> Entry? {
        entries[directory].flatMap { $0.checkout == checkout ? $0 : nil }
    }

    /// Ask GitHub, unless this worktree is being asked about already.
    func refresh(project: String, directory: String, checkout: String) async throws {
        guard trusted(project) else { throw BranchPRError() }
        guard asking.insert(directory).inserted else { return }
        defer { asking.remove(directory) }
        let run = self.run
        let result = await Task.detached(priority: .utility) {
            run(["--branch-pr", project, directory], project)
        }.value
        var entry = entry(for: directory, checkout: checkout)
            ?? Entry(checkout: checkout, attemptedAt: Date())
        entry.attemptedAt = Date()
        if result.status == 0 {
            let decoder = JSONDecoder()
            let lines = result.output.split(separator: "\n").map { Data($0.utf8) }
            let pr = lines.lazy.compactMap { try? decoder.decode(BranchPR.self, from: $0) }.first
            let none = lines.lazy.compactMap { try? decoder.decode([String: String].self, from: $0)["none"] }.first
            // The branch can change between asking and pcode reading it.
            if let pr, let branch = checkout.split(separator: " ").first, branch.hasPrefix("refs/heads/"),
               pr.branch != branch.dropFirst("refs/heads/".count) { return }
            if let none, none != checkout { return }
            entry.pr = pr
            entry.hasNone = none == checkout
            entry.checkedAt = entry.attemptedAt
        }
        // A failure keeps the last answer, and its age shows on the card.
        entries[directory] = entry
        if result.status != 0 { throw BranchPRError() }
    }

    func refreshIfDue(project: String, directory: String, checkout: String, prompted: Bool = false) async {
        guard trusted(project), entries[directory]?.isDue(checkout: checkout, prompted: prompted) != false else { return }
        try? await refresh(project: project, directory: directory, checkout: checkout)
    }
}
