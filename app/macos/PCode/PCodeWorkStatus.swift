import AppKit
import SwiftUI

// What a session has changed so far, kept on screen while it works and after
// (`dev/session-display.md`, "Changes stay in the margin"): a few short lines at the bottom
// of the transcript's left margin, or one item in the composer's strip where the margin is
// too narrow. Clicking either opens the details.

/// The changes and pull request at a glance.
struct PCodeWorkGlance: Equatable {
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

        var filesLabel: String { "\(files) file\(files == 1 ? "" : "s")" }
    }

    var lines: Lines?
    var status: Status?

    /// Nil when there is nothing to show: a session that only answered a question.
    init?(work: PCodeSessionResults.Work?, trackedWork: [PCodeTrackedWorkItem] = []) {
        lines = work?.changes.map { Lines(files: $0.fileCount, added: $0.added, removed: $0.removed) }
        if case .uncommitted = work?.changes?.mergeState, let merge = work?.changes?.mergeState {
            // Not in the pull request yet, however well that one is doing.
            var uncommitted = Self.status(of: merge)
            if let pr = work?.pullRequest.map(Self.status) { uncommitted.help += "\n\(pr.text) · \(pr.help)" }
            status = uncommitted
        } else if let pr = work?.pullRequest {
            status = Self.status(of: pr)
        } else if let merge = work?.changes?.mergeState {
            status = Self.status(of: merge)
        } else if lines == nil, work?.canReview == true {
            status = Status(text: "Review", symbol: "eye", tone: .neutral, help: "Changes to review")
        } else if lines == nil, let item = trackedWork.first {
            status = Status(
                text: item.statusLine, symbol: "checklist", tone: item.needsInput ? .attention : .neutral,
                help: item.title)
        }
        if lines == nil, status == nil { return nil }
    }

    private static func status(of pr: PCodeSessionResults.PullRequest) -> Status {
        let number = "#\(pr.number)"
        let help = [pr.title, pr.checksLabel, pr.reviewLabel].filter { !$0.isEmpty }.joined(separator: "\n")
        switch pr.state {
        case .merged:
            return Status(text: "\(number) Merged", symbol: "arrow.triangle.merge", tone: .good, help: help)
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
        return Status(text: "\(number) Open", symbol: "arrow.triangle.pull", tone: .neutral, help: help)
    }

    private static func status(of merge: PCodeMergeState) -> Status {
        switch merge {
        case .uncommitted:
            return Status(text: "Uncommitted", symbol: "pencil.circle", tone: .attention, help: merge.detail)
        case .unmerged:
            return Status(text: "Not merged", symbol: "arrow.triangle.branch", tone: .neutral, help: merge.detail)
        case .merged(_, let pushed):
            return pushed == false
                ? Status(text: "Not pushed", symbol: "arrow.up.circle", tone: .attention, help: merge.detail)
                : Status(text: "Merged", symbol: "arrow.triangle.merge", tone: .good, help: merge.detail)
        }
    }

    var accessibilityLabel: String {
        let changed = lines.map { "\($0.filesLabel) changed, \($0.added) added, \($0.removed) removed" }
        return [changed, status?.text].compactMap { $0 }.joined(separator: ", ")
    }

    var help: String {
        [status?.help ?? "", "Click for details"].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

extension PCodeWorkGlance.Status.Tone {
    var tint: Color {
        switch self {
        case .good: return .green
        case .neutral: return .secondary
        case .attention: return .orange
        case .bad: return .red
        }
    }
}

// MARK: - Watching

/// What Git and GitHub say about a pane's changes. One per pane, so the margin, the strip,
/// Peek and the details agree. Filled in by `PCodeWorkWatcher` while one is on screen.
@MainActor
final class PCodeWorkWatch: ObservableObject {
    @Published private(set) var mergeState: PCodeMergeState?
    @Published private(set) var branchPR: PCodeBranchPRs.Entry?
    /// The commit checked out in the session's own worktree.
    @Published private(set) var head: String?
    @Published private(set) var glance: PCodeWorkGlance?

    private var checkout: String?

    nonisolated init() {}

    func show(_ glance: PCodeWorkGlance?) {
        if glance != self.glance { self.glance = glance }
    }

    /// What the merge state depends on. Rechecked when the files or the turn change, and
    /// every minute in between, since a merge can happen outside the session.
    struct MergeCheck: Hashable {
        let directory: String
        let paths: [String]
        let base: String?
        let pullRequestMerged: Bool
        let isRunning: Bool
    }

    /// Nothing is said while a turn runs: the files are changing under the answer.
    func followMergeState(_ check: MergeCheck) async {
        guard !check.isRunning, !check.paths.isEmpty else {
            if mergeState != nil { mergeState = nil }
            return
        }
        let provider = PCodeGitDiffProvider()
        while !Task.isCancelled {
            let state = await provider.mergeState(
                in: check.directory, absolutePaths: check.paths, base: check.base,
                pullRequestMerged: check.pullRequestMerged)
            guard !Task.isCancelled else { return }
            if state != mergeState { mergeState = state }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    struct PRCheck: Hashable {
        let project: String
        let directory: String

        @MainActor
        init(pane: PCodeSessionPane, workspace: PCodeWorkspace) {
            project = workspace.projectPath(for: pane)
            directory = pane.workDirectory
        }
    }

    /// Follow the branch's pull request whatever the plan or the Board says, during a turn
    /// too, since someone can open or merge it at any time. Git is asked often, as the answer
    /// must never outlive the commit it was about; GitHub only when due, and not while the
    /// app is in the background.
    func followPullRequest(_ check: PRCheck) async {
        guard !check.project.isEmpty else { return }
        let provider = PCodeGitDiffProvider()
        while !Task.isCancelled {
            let checkout = await provider.worktreeCheckout(in: check.directory)
            guard !Task.isCancelled else { return }
            show(check, checkout)
            if let checkout, NSApp.isActive {
                await PCodeBranchPRs.shared.refreshIfDue(
                    project: check.project, directory: check.directory, checkout: checkout)
                guard !Task.isCancelled else { return }
                show(check, checkout)
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }

    func refreshPullRequest(_ check: PRCheck) async throws {
        guard let checkout = await PCodeGitDiffProvider().worktreeCheckout(in: check.directory) else { return }
        defer { show(check, checkout) }
        try await PCodeBranchPRs.shared.refresh(
            project: check.project, directory: check.directory, checkout: checkout)
    }

    private func show(_ check: PRCheck, _ checkout: String?) {
        let entry = checkout.flatMap { checkout in
            Self.shown(
                PCodeBranchPRs.shared.entry(for: check.directory, checkout: checkout),
                carrying: branchPR, from: self.checkout, to: checkout)
        }
        self.checkout = checkout
        if entry != branchPR { branchPR = entry }
        let commit = checkout?.split(separator: " ").last.map(String.init)
        if commit != head { head = commit }
    }

    /// GitHub's answer about this commit, else what still holds of the last one. A failed
    /// request leaves an entry with no answer in it.
    static func shown(
        _ entry: PCodeBranchPRs.Entry?, carrying last: PCodeBranchPRs.Entry?, from old: String?, to new: String
    ) -> PCodeBranchPRs.Entry? {
        if let entry, entry.checkedAt != nil { return entry }
        return carriedOver(last, from: old, to: new) ?? entry
    }

    /// An open pull request takes the branch's next commit, so it stays up until GitHub
    /// answers about that one, without the old commit's checks. A finished one doesn't:
    /// "merged" would be said of work that isn't.
    static func carriedOver(
        _ entry: PCodeBranchPRs.Entry?, from old: String?, to new: String
    ) -> PCodeBranchPRs.Entry? {
        func branch(_ checkout: String) -> Substring? { checkout.split(separator: " ").first }
        guard let entry, let pr = entry.pr, pr.state == .open, let old, branch(old) == branch(new) else { return nil }
        return PCodeBranchPRs.Entry(
            checkout: new,
            pr: PCodeBranchPR(
                number: pr.number, title: pr.title, url: pr.url, state: pr.state, isDraft: pr.isDraft,
                branch: pr.branch, base: pr.base, checks: "", reviews: ""),
            checkedAt: entry.checkedAt, attemptedAt: entry.attemptedAt)
    }
}

extension PCodeSessionPane {
    /// Where the session runs, which can be a worktree of the folder the pane was opened in.
    @MainActor var workDirectory: String { changesStore.sessionDirectory ?? directory }
}

/// Keeps a pane's `workWatch` current while the pane is on screen. Draws nothing.
struct PCodeWorkWatcher: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var workspace: PCodeWorkspace
    /// The margin or the strip is on screen to show it.
    let canShow: Bool
    @Binding var hasWork: Bool
    @Binding var detailsShown: Bool
    @ObservedObject private var changesStore: PCodeSessionChangesStore
    @ObservedObject private var watch: PCodeWorkWatch

    init(
        pane: PCodeSessionPane, workspace: PCodeWorkspace, canShow: Bool,
        hasWork: Binding<Bool>, detailsShown: Binding<Bool>
    ) {
        self.canShow = canShow
        _hasWork = hasWork
        _detailsShown = detailsShown
        self.pane = pane
        self.workspace = workspace
        changesStore = pane.changesStore
        watch = pane.workWatch
    }

    var body: some View {
        let review = pane.sessionID.flatMap { workspace.reviewItems[$0] }?.snapshot
        let mergeCheck = mergeCheck(review: review)
        let prCheck = PCodeWorkWatch.PRCheck(pane: pane, workspace: workspace)
        let glance = PCodeWorkGlance(
            work: PCodeSessionResults.work(
                review: review, reviewCheckedAt: nil, reviewable: review?.showsChange ?? false,
                branchPR: watch.branchPR?.pr, branchPRCheckedAt: nil, head: watch.head,
                changes: changesStore.sessionFiles, mergeState: watch.mergeState),
            trackedWork: pane.sessionID.map { workspace.resources.taskBoard.trackedWork(for: $0) } ?? [])
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .task(id: mergeCheck) { await watch.followMergeState(mergeCheck) }
            .task(id: prCheck) { await watch.followPullRequest(prCheck) }
            .onChange(of: glance, initial: true) { _, glance in
                watch.show(glance)
                hasWork = glance != nil
            }
            .onChange(of: canShow && glance != nil) { _, shown in
                // Its anchor is gone: the card must not reopen by itself with the next change.
                if !shown { detailsShown = false }
            }
    }

    private func mergeCheck(review: PCodeWorkSnapshot?) -> PCodeWorkWatch.MergeCheck {
        let directory = pane.workDirectory
        let paths = changesStore.sessionFiles.map { file -> String in
            if let absolute = file.absolutePath { return absolute }
            return file.path.hasPrefix("/") ? file.path : (directory as NSString).appendingPathComponent(file.path)
        }
        let pr = PCodeSessionResults.pullRequest(review: review, branchPR: watch.branchPR?.pr, head: watch.head)?.pr
        return PCodeWorkWatch.MergeCheck(
            directory: directory, paths: paths, base: pr.flatMap { $0.base.isEmpty ? nil : $0.base },
            pullRequestMerged: pr?.prState?.uppercased() == "MERGED", isRunning: pane.isTurnInFlight)
    }
}

/// Hands a pane's glance to a control whose width depends on it (`PCodeComposerStripFit`).
struct PCodeWorkGlanceReader<Content: View>: View {
    @ObservedObject var watch: PCodeWorkWatch
    @ViewBuilder let content: (PCodeWorkGlance?) -> Content

    var body: some View { content(watch.glance) }
}

// MARK: - Drawing

enum PCodeWorkStatusLayout {
    static let leadingMargin: CGFloat = 16
    static let bottomMargin: CGFloat = 10
    /// Clear space between the status and the rows' chevrons, which hang left of the column.
    static let columnGap: CGFloat = 8
    /// Room for `+1234 −1234` and `#1234 Merged`.
    static let minWidth: CGFloat = 96
    static let maxWidth: CGFloat = 160
    static let detailsWidth: CGFloat = 440
    static let detailsMaxHeight: CGFloat = 420

    /// The status's width in a margin that ends where the prose starts, or nil when it
    /// doesn't fit and the composer's strip shows it instead.
    static func marginWidth(proseMinX: CGFloat) -> CGFloat? {
        let room = floor(proseMinX - PCodeToolRowHeader.hang - columnGap - leadingMargin)
        return room >= minWidth ? min(maxWidth, room) : nil
    }

    static func marginWidth(paneWidth: CGFloat, typography: PCodeTypographySnapshot) -> CGFloat? {
        marginWidth(proseMinX: PCodeTranscriptDocumentView.columnMetrics(
            forAvailableWidth: paneWidth, typography: typography).originX)
    }
}

private struct PCodeWorkLineCounts: View {
    let lines: PCodeWorkGlance.Lines

    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: "+\(lines.added)").foregroundStyle(Color.green.opacity(0.9))
            Text(verbatim: "−\(lines.removed)").foregroundStyle(Color.red.opacity(0.9))
        }
    }
}

/// The status in the transcript's left margin.
struct PCodeWorkMarginStatus: View {
    let pane: PCodeSessionPane
    @Binding var isShown: Bool
    let details: () -> AnyView
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PCodeWorkGlanceReader(watch: pane.workWatch) { glance in
            PCodeTranscriptLatestReader(pane: pane, reads: \.isMarginCovered) { covered in
                let hidden = covered && !isShown
                ZStack(alignment: .bottomLeading) {
                    if let glance {
                        Button { isShown.toggle() } label: { label(glance) }
                            .buttonStyle(.plain)
                            .onHover { hovered = $0 }
                            .help(glance.help)
                            .accessibilityLabel(glance.accessibilityLabel)
                            .accessibilityHint("Shows the changes")
                            .floatingCard(isPresented: $isShown, alignment: .leading, card: details)
                    }
                }
                .opacity(hidden ? 0 : 1)
                .allowsHitTesting(!hidden)
                .accessibilityHidden(hidden)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hidden)
            }
        }
    }

    private func label(_ glance: PCodeWorkGlance) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let lines = glance.lines {
                Text(lines.filesLabel).foregroundStyle(.secondary)
                PCodeWorkLineCounts(lines: lines)
            }
            if let status = glance.status {
                HStack(spacing: 4) {
                    Image(systemName: status.symbol).font(.system(size: 9.5, weight: .semibold))
                    Text(status.text)
                }
                .foregroundStyle(status.tone.tint)
            }
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .opacity(hovered || isShown ? 1 : 0.8)
        .contentShape(Rectangle())
    }
}

/// The same status as one item of the composer's strip.
struct PCodeWorkStripStatus: View {
    let glance: PCodeWorkGlance
    @Binding var isShown: Bool
    let details: () -> AnyView
    @State private var hovered = false

    var body: some View {
        Button { isShown.toggle() } label: {
            HStack(spacing: 4) {
                if let lines = glance.lines { PCodeWorkLineCounts(lines: lines) }
                if let status = glance.status {
                    Image(systemName: status.symbol)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(status.tone.tint)
                    if glance.lines == nil { Text(status.text).foregroundStyle(status.tone.tint) }
                }
            }
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .opacity(hovered || isShown ? 1 : 0.8)
            .padding(.horizontal, 4)
            .frame(height: PCodeComposerStatus.stripHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(([glance.status?.text].compactMap { $0 } + [glance.help]).joined(separator: "\n"))
        .accessibilityLabel(glance.accessibilityLabel)
        .accessibilityHint("Shows the changes")
        .floatingCard(isPresented: $isShown, alignment: .trailing, card: details)
    }
}

/// What the status opens: the pull request, the changed files and the tracked work.
struct PCodeWorkDetails: View {
    let pane: PCodeSessionPane
    let workspace: PCodeWorkspace
    let theme: PCodeTranscriptTheme
    let canOpenInspector: Bool
    let onClose: () -> Void
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView(.vertical) {
            PCodePaneResultView(
                pane: pane, workspace: workspace, scope: .work, theme: theme,
                canOpenInspector: canOpenInspector, onLeave: onClose)
                .padding(12)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(
            width: PCodeWorkStatusLayout.detailsWidth,
            height: min(max(contentHeight, 60), PCodeWorkStatusLayout.detailsMaxHeight))
    }
}
