import AppKit
import SwiftUI

/// Last answers by session, so switching between sessions neither blanks a card nor asks again.
/// Nothing polls on its own: a visible session asks when its answer is due.
@MainActor final class CommitCIs {
    static let shared = CommitCIs()

    /// The session's work as recorded: with another commit, or once landed, it needs a new answer.
    /// `madeInShared` is the size of what it saved of its commits in shared checkouts, which
    /// each commit and push there adds to.
    struct Check: Hashable {
        let project: String
        let sessionID: String
        let work: [String]

        /// Nil for a session that has committed nothing.
        init?(project: String, sessionID: String?, recorded: RecordedChanges?, madeInShared: Int = 0) {
            guard let sessionID, !project.isEmpty, recorded?.hasCommits == true || madeInShared > 0 else { return nil }
            self.project = project
            self.sessionID = sessionID
            work = (recorded?.worktrees ?? []).map {
                "\($0.commits?.last ?? "") \($0.unlanded.count) \($0.pushed ?? false)"
            } + ["\(madeInShared)"]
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
    init?(_ ci: CommitCI?, now: Date) {
        guard let ci, let status = ci.status(now: now) else { return nil }
        self.init(
            text: status.text, symbol: status.symbol, tone: ci.state == .failed ? .bad : .neutral,
            help: "\(ci.title)\n\(ci.detail)")
    }
}
