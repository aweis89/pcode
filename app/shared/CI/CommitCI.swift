import Foundation

/// What GitHub's checks say of the commit a session's work was pushed in (`commit_ci.py`). An
/// agent that ends with "CI is still running" is soon wrong; this is filled in by pcode, under
/// the answer and beside the session's name, and never by the model.
struct CommitCI: Decodable, Equatable, Sendable {
    enum State: String, Decodable, Sendable { case running, failed, passed, cancelled }

    let sha: String
    let state: State
    let passed: Int
    let running: Int
    let cancelled: Int
    let failed: Int
    let total: Int
    /// The first few checks that failed.
    let failing: [String]
    let failingURL: URL
    let url: URL
    /// When the last check ended, empty while one runs.
    let finishedAt: String

    /// Results this old are history: a fix may have gone out in another session since.
    private static let failureIsNews: TimeInterval = 24 * 3600
    private static let resultIsNews: TimeInterval = 30 * 60

    var finished: Date? { try? Date(finishedAt, strategy: .iso8601) }

    /// Whether the reader should be told. An old pass is what everyone assumes.
    func isNews(now: Date = Date()) -> Bool {
        let age = finished.map { now.timeIntervalSince($0) } ?? 0
        return switch state {
        case .running: true
        case .failed: age < Self.failureIsNews
        case .passed, .cancelled: age < Self.resultIsNews
        }
    }

    var title: String {
        let commit = String(sha.prefix(7))
        return switch state {
        case .running: "CI is running on \(commit)"
        case .failed: "CI failed on \(commit)"
        case .passed: "CI passed on \(commit)"
        case .cancelled: "CI was cancelled on \(commit)"
        }
    }

    var detail: String {
        switch state {
        case .running: return "\(total - running) of \(total) done"
        case .failed:
            let more = failed > failing.count ? " and \(failed - failing.count) more" : ""
            let left = running > 0 ? " · \(running) still running" : ""
            return failing.joined(separator: ", ") + more + left
        case .passed:
            let left = cancelled > 0 ? " · \(cancelled) cancelled" : ""
            return "\(passed) check\(passed == 1 ? "" : "s")\(left)"
        case .cancelled: return "Usually for a newer push"
        }
    }

    /// Where Open goes: to what failed, else to all of them.
    var link: URL { state == .failed ? failingURL : url }

    /// For the status by the session's name, once the work is merged: it isn't done while CI runs
    /// on it, or has failed.
    func status(now: Date = Date()) -> (text: String, symbol: String)? {
        guard isNews(now: now) else { return nil }
        return switch state {
        case .running: ("CI running", "clock")
        case .failed: ("CI failed", "xmark.circle.fill")
        case .passed, .cancelled: nil
        }
    }

    /// The line under the answer, given the one there now and what CI says. Once there it stays
    /// until the next turn, saying the last thing known: one that left when its news got old, or
    /// while a newer push has no checks yet, would move the answer being read. It names its
    /// commit, so it stays true.
    static func line(after line: Self?, _ ci: Self?, isRunning: Bool, now: Date = Date()) -> Self? {
        guard !isRunning, line != nil || ci?.isNews(now: now) == true else { return nil }
        return ci ?? line
    }
}
