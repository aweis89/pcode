import AppKit
import Foundation

/// The GitHub pull request a session worktree's branch is in, for its result card. Display
/// only: whether work may be completed or merged is the Board's review check, not this.
struct PCodeBranchPR: Decodable, Equatable, Sendable {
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
    var snapshot: PCodeWorkSnapshot {
        var work = PCodeWorkSnapshot(sessionID: "", status: .manual, reason: "")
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

struct PCodeBranchPRError: LocalizedError {
    var errorDescription: String? { "Could not check GitHub for this branch's pull request." }
}

/// Last answers by worktree, so switching sessions neither blanks a card nor asks again.
/// Nothing polls on its own: a visible card asks when its answer is due.
@MainActor final class PCodeBranchPRs {
    static let shared = PCodeBranchPRs()
    typealias Run = @Sendable ([String], String) -> (status: Int32, output: String)

    struct Entry: Equatable {
        /// The branch and commit it was asked for: a new commit or branch needs a new answer.
        let checkout: String
        var pr: PCodeBranchPR?
        /// When GitHub last answered. Nil until it has.
        var checkedAt: Date?
        var attemptedAt: Date

        /// `prompted` when something suggests the answer changed: the user came back to the
        /// app, or the work was merged.
        func isDue(checkout: String, now: Date = Date(), prompted: Bool = false) -> Bool {
            guard self.checkout == checkout else { return true }
            return now.timeIntervalSince(attemptedAt) >= wait(for: pr?.state, prompted: prompted)
        }
    }

    /// An open PR can change any minute, and one can be opened for a commit already
    /// pushed. A finished one rarely changes without a new commit.
    nonisolated static func wait(for state: PCodeBranchPR.State?, prompted: Bool) -> TimeInterval {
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

    init(run: @escaping Run = { PCodeNativeCommands.runPcode($0, directory: $1, timeout: 30) },
         trusted: @escaping @Sendable (String) -> Bool = { PCodeFolderTrust.shared.isTrusted($0) }) {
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
        guard trusted(project) else { throw PCodeBranchPRError() }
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
            entry.pr = result.output.split(separator: "\n").lazy
                .compactMap { try? decoder.decode(PCodeBranchPR.self, from: Data($0.utf8)) }.first
            entry.checkedAt = entry.attemptedAt
        }
        // A failure keeps the last answer, and its age shows on the card.
        entries[directory] = entry
        if result.status != 0 { throw PCodeBranchPRError() }
    }

    func refreshIfDue(project: String, directory: String, checkout: String, prompted: Bool = false) async {
        guard trusted(project), entries[directory]?.isDue(checkout: checkout, prompted: prompted) != false else { return }
        try? await refresh(project: project, directory: directory, checkout: checkout)
    }
}
