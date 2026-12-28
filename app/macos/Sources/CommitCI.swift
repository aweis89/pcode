import AppKit
import SwiftUI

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
}

/// Last answers by session, so switching between sessions neither blanks a card nor asks again.
/// Nothing polls on its own: a visible session asks when its answer is due.
@MainActor final class CommitCIs {
    static let shared = CommitCIs()

    /// The session's work as recorded: with another commit, or once landed, it needs a new answer.
    struct Check: Hashable {
        let project: String
        let sessionID: String
        let work: [String]

        /// Nil for a session that has committed nothing.
        init?(project: String, sessionID: String?, recorded: RecordedChanges?) {
            guard let sessionID, !project.isEmpty, let recorded, recorded.hasCommits else { return nil }
            self.project = project
            self.sessionID = sessionID
            work = recorded.worktrees.map { "\($0.commits?.last ?? "") \($0.unlanded.count) \($0.pushed ?? false)" }
        }
    }

    struct Entry: Equatable {
        let check: Check
        var ci: CommitCI?
        /// Nothing is pushed, or not to GitHub: there was nobody to ask.
        var hasNowhereToAsk = false
        let since: Date
        var attemptedAt: Date

        /// Checks take some seconds to appear after a push; after a while there are none.
        /// `prompted` when the user came back to the app.
        func wait(now: Date, isActive: Bool, prompted: Bool) -> TimeInterval {
            let isFresh = now.timeIntervalSince(since) < 180
            // Each asking starts pcode, so not for what has settled.
            if hasNowhereToAsk { return isActive ? (prompted ? 30 : 300) : .infinity }
            if prompted, ci?.finished == nil || ci?.state == .failed && ci?.isNews(now: now) == true { return 5 }
            // Behind another app it can still be in view: follow what is moving, and no more.
            guard isActive else { return ci?.state == .running || ci == nil && isFresh ? 60 : .infinity }
            return switch ci?.state {
            case .running: 20
            case .failed: ci?.isNews(now: now) == true ? 60 : 600
            case .passed, .cancelled: 600
            case nil: isFresh ? 15 : 120
            }
        }
    }

    private let run: BranchPRs.Run
    private let trusted: @Sendable (String) -> Bool
    private var entries: [String: Entry] = [:]
    /// By session, so a slow answer about an older commit can't replace a newer one's.
    private var asking = Set<String>()

    init(run: @escaping BranchPRs.Run = { NativeCommands.runPcode($0, directory: $1, timeout: 30) },
         trusted: @escaping @Sendable (String) -> Bool = { FolderTrust.shared.isTrusted($0) }) {
        self.run = run
        self.trusted = trusted
    }

    /// Only an answer about the work as it is now.
    func entry(for check: Check) -> Entry? {
        entries[check.sessionID].flatMap { $0.check == check ? $0 : nil }
    }

    func refreshIfDue(_ check: Check, isActive: Bool = NSApp.isActive, prompted: Bool = false, now: Date = Date()) async {
        guard trusted(check.project), !asking.contains(check.sessionID) else { return }
        let known = entry(for: check)
        if let known, now.timeIntervalSince(known.attemptedAt) < known.wait(now: now, isActive: isActive, prompted: prompted) {
            return
        }
        asking.insert(check.sessionID)
        defer { asking.remove(check.sessionID) }
        let run = self.run, started = Date()
        let result = await Task.detached(priority: .utility) {
            run(["--commit-ci", check.project, check.sessionID], check.project)
        }.value
        var entry = known ?? Entry(check: check, since: now, attemptedAt: now)
        // From when it answered: one that took long isn't due again at once.
        entry.attemptedAt = now + Date().timeIntervalSince(started)
        // A failure keeps the last answer.
        if result.status == 0 {
            entry.ci = result.output.split(separator: "\n").lazy
                .compactMap { try? JSONDecoder().decode(CommitCI.self, from: Data($0.utf8)) }.first
            entry.hasNowhereToAsk = entry.ci == nil && !result.output.contains(#"{"none":"#)
        }
        entries[check.sessionID] = entry
    }
}

/// The line under a finished answer. One line whatever it says, so an answer that is being read
/// stays where it is while CI runs and ends.
struct CommitCIRow: View {
    let ci: CommitCI
    @Environment(\.openURL) private var openURL

    static let height: CGFloat = 40

    var body: some View {
        HStack(spacing: 8) {
            glyph.frame(width: 13, height: 13)
            Text(ci.title).font(.system(size: 12.5, weight: .medium)).layoutPriority(1)
            detail
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .truncationMode(.tail)
                .help(ci.detail)
            Spacer(minLength: 8)
            Button("Open") { openURL(ci.link) }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .help(ci.state == .failed ? "Open the failed check on GitHub" : "Open the checks on GitHub")
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(ci.title), \(ci.detail)")
    }

    private var detail: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let ago = ci.running == 0 ? ResultCard.relativeTime(ci.finished, now: context.date) : nil
            Text([ci.detail, ago].compactMap { $0 }.joined(separator: " · "))
        }
    }

    @ViewBuilder private var glyph: some View {
        switch ci.state {
        case .running: RunningDot()
        case .failed: Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.pcodeError)
        case .passed: Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(.pcodeSuccess)
        case .cancelled: Image(systemName: "minus.circle").font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }
}

extension WorkGlance.Status {
    /// Work that is merged isn't done while CI runs on it, or has failed.
    init?(_ ci: CommitCI?, now: Date) {
        guard let ci, ci.isNews(now: now) else { return nil }
        let help = "\(ci.title)\n\(ci.detail)"
        switch ci.state {
        case .running: self.init(text: "CI running", symbol: "clock", tone: .neutral, help: help)
        case .failed: self.init(text: "CI failed", symbol: "xmark.circle.fill", tone: .bad, help: help)
        case .passed, .cancelled: return nil
        }
    }
}
