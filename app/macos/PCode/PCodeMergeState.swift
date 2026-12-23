import Foundation

/// Where a session's changed files stand relative to the branch they are meant for: the one
/// its pull request targets, else the one its worktree was made from, else the repository's
/// default (`origin/HEAD`, else `main` or `master`). Observed Git state, never the agent's claim.
enum PCodeMergeState: Equatable, Sendable {
    /// Some changed file still differs from `HEAD` (or is untracked).
    case uncommitted(base: String)
    /// Committed, but `HEAD` is not in that branch.
    case unmerged(base: String)
    /// `HEAD` is in that branch, or the branch has the same content for these files (a
    /// squash merge). `pushed` is whether `origin/<base>` has it, nil when there is no such branch.
    case merged(base: String, pushed: Bool?)

    /// The branch the changes are meant for.
    var base: String {
        switch self {
        case .uncommitted(let base), .unmerged(let base), .merged(let base, _): return base
        }
    }

    /// Orders states so the one furthest from merged wins across repositories.
    var distanceFromMerged: Int {
        switch self {
        case .uncommitted: return 3
        case .unmerged: return 2
        case .merged(_, let pushed): return pushed == false ? 1 : 0
        }
    }
}
