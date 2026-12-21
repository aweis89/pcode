import AppKit
import Combine
import SwiftUI

// A session's result (`dev/session-display.md`): the question and final answer, the plan,
// and the session's work. One card, drawn in two places: under the last answer of the
// transcript (without the answer, which is the row above it) and in Peek (with it).

enum PCodeSessionResultPlacement {
    /// Only the session's own interactive pane carries the inline result and the pane
    /// chrome that goes with it (attention banner, active agents strip): Peek and Conductor
    /// reuse the pane view, and a pane nothing was sent from has nothing to show.
    static func applies(
        interactive: Bool, isConductor: Bool, inPeek: Bool, isBlank: Bool
    ) -> Bool {
        interactive && !isConductor && !inPeek && !isBlank
    }
}

/// What a result card can do. Each is nil where the card has no way to do it (a closed
/// session has no pane to reveal a turn in), and its control is then left out.
struct PCodeResultCardActions {
    var showInTranscript: ((PCodeSessionResults.Answer) -> Void)?
    var branch: ((PCodeSessionResults.Answer) -> Void)?
    var branchDisabled = false
    var fork: ((PCodeSessionResults.Answer) -> Void)?
    var openReview: (() -> Void)?
    var refreshReview: (() async throws -> Void)?
    var openChanges: ((_ filePath: String?) -> Void)?
    var openFileLink: (@MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void)?
}

/// The result of one session, from a `PCodeSessionResults` value. It keeps no session
/// state and reads no store, so the transcript footer, a live Peek and a closed-session
/// Peek all draw the same thing.
struct PCodeResultCard: View {
    @Environment(\.openURL) private var openURL
    let results: PCodeSessionResults
    /// Lead with the question and the final answer. Off under the transcript, where the
    /// answer is the row just above.
    let showsAnswer: Bool
    let theme: PCodeTranscriptTheme
    let directory: String
    var actions = PCodeResultCardActions()

    @ObservedObject private var typography = PCodeTypography.shared
    @State private var changedFilesExpanded = false
    @State private var copied = false
    @State private var refreshing = false
    @State private var refreshError: String?

    private var isDark: Bool { theme.isDark }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if showsAnswer {
                if let pending = results.pending {
                    pendingRow(pending)
                }
                if let latest = results.latest {
                    answerSection(latest, isLatest: results.pending == nil)
                }
            }
            if !results.trackedWork.isEmpty {
                workItemsSection(results.trackedWork)
            }
            if let work = results.work {
                sessionWorkSection(work)
            }
            if results.hasPlan {
                planSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.colorScheme, isDark ? .dark : .light)
    }

    // MARK: Building blocks

    private func sectionTitle(_ text: String, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(text.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.05 : 0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isDark ? 0.08 : 0.07), lineWidth: 1)
            )
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.07))
            .frame(height: 1)
    }

    private func actionButton(
        _ title: String, systemImage: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.08 : 0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Answer

    private func pendingRow(_ pending: PCodeSessionResults.Pending) -> some View {
        card {
            HStack(spacing: 8) {
                switch pending {
                case .working:
                    PCodeRunningDot().frame(width: 13, height: 13)
                    Text("Working…")
                        .font(.system(size: 12.5, weight: .medium))
                case .noAnswer(let status):
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
                    Text(Self.noAnswerText(status))
                        .font(.system(size: 12.5))
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
        }
    }

    static func noAnswerText(_ status: PCodeConversationTurnNode.Status) -> String {
        switch status {
        case .failed: return "The latest turn failed before a final answer."
        case .cancelled: return "The latest turn was cancelled before a final answer."
        case .interrupted, .running: return "The latest turn was interrupted before a final answer."
        case .completed: return "The latest turn ended without a final answer."
        }
    }

    private func answerSection(_ answer: PCodeSessionResults.Answer, isLatest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(isLatest ? "Answer" : "Latest finished answer", detail: Self.relativeTime(answer.endedAt))
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: answer.isContinuation ? "arrow.triangle.2.circlepath" : "text.bubble")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Text(answer.title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(answer.isContinuation ? "Continued from: \(answer.title)" : answer.title)
            PCodeResultMarkdown(
                markdown: answer.markdown,
                typography: typography.snapshot,
                background: theme.background,
                foreground: theme.foreground,
                isDark: theme.isDark,
                directory: directory,
                openFile: actions.openFileLink ?? { _, _, _ in })
                .equatable()
            answerActions(answer)
        }
    }

    private func answerActions(_ answer: PCodeSessionResults.Answer) -> some View {
        HStack(spacing: 6) {
            actionButton(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(answer.markdown, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
            }
            .help("Copy the answer as Markdown")

            if let show = actions.showInTranscript {
                actionButton("Show in transcript", systemImage: "arrow.turn.down.right") { show(answer) }
                    .help("Show the whole turn that produced this answer")
            }
            if answer.canBranch, let branch = actions.branch {
                actionButton("Branch", systemImage: "arrow.triangle.branch") { branch(answer) }
                    .disabled(actions.branchDisabled)
                    .help("Rewind context to this turn and continue on a new branch")
            }
            if answer.canFork, let fork = actions.fork {
                actionButton("Fork", systemImage: "square.on.square") { fork(answer) }
                    .help("Launch a separate forked session starting from this turn")
            }
        }
    }

    // MARK: Tracked work

    private func workItemsSection(_ items: [PCodeTrackedWorkItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Work", detail: "as reported by the agent")
            ForEach(items) { item in
                card { workItem(item) }
            }
        }
    }

    private func workItem(_ item: PCodeTrackedWorkItem) -> some View {
        let checks = results.checks(for: item)
        let references = item.artifacts.filter { !PCodeSessionResults.isCheck($0) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(item.statusLine)
                    .font(.system(size: 11))
                    .foregroundStyle(item.needsInput ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
            if !item.summary.isEmpty {
                Text(item.summary)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.nextStep.isEmpty {
                Text("Next: \(item.nextStep)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.needsInput {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.question)
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(item.actions.indices, id: \.self) { index in
                        Text("• \(item.actions[index])").font(.system(size: 12))
                    }
                }
            }
            if !checks.isEmpty {
                hairline
                ForEach(checks) { checkRow($0) }
            }
            if !references.isEmpty {
                hairline
                ForEach(references.indices, id: \.self) { referenceRow(references[$0]) }
            }
        }
        .textSelection(.enabled)
    }

    private func checkRow(_ check: PCodeSessionResults.Check) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            checkGlyph(check.observed)
            VStack(alignment: .leading, spacing: 1) {
                if !check.label.isEmpty {
                    Text(check.label).font(.system(size: 12))
                }
                Text(check.command)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(check.label.isEmpty ? .primary : .secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(Self.checkStatusText(check, commandsLoaded: results.commandsLoaded))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(Self.checkHelp(check.observed))
    }

    @ViewBuilder
    private func checkGlyph(_ observed: PCodeSessionResults.Check.Observed?) -> some View {
        switch observed {
        case .passed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.red)
        case .running:
            PCodeRunningDot().frame(width: 11, height: 11)
        case .ran:
            Image(systemName: "circle.lefthalf.filled").font(.system(size: 11)).foregroundStyle(.secondary)
        case nil:
            Image(systemName: "circle.dashed").font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    static func checkHelp(_ observed: PCodeSessionResults.Check.Observed?) -> String {
        switch observed {
        case nil: return "The agent named this check. Pcode did not see this command run in this session."
        case .ran:
            return "The agent named this check. Pcode saw it run, but its output was piped or its "
                + "status discarded, so the exit code is not this command's own."
        default: return "The agent named this check. The result is what Pcode saw the command do."
        }
    }

    static func checkStatusText(_ check: PCodeSessionResults.Check, commandsLoaded: Bool) -> String {
        guard let observed = check.observed else { return commandsLoaded ? "Not observed" : "Reported" }
        guard observed != .running, observed != .ran, let seconds = check.elapsedSeconds, seconds >= 1 else { return observed.label }
        return "\(observed.label) · \(Int(seconds.rounded()))s"
    }

    private func referenceRow(_ artifact: PCodeTrackedWorkItem.Artifact) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(artifact.label.isEmpty ? artifact.kind : artifact.label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let link = artifact.link {
                Link(destination: link) {
                    Text(artifact.value).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                }
            } else {
                Text(artifact.value)
                    .font(.system(size: 11.5))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Session work (observed git and PR state)

    private func sessionWorkSection(_ work: PCodeSessionResults.Work) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Changes")
            card {
                VStack(alignment: .leading, spacing: 8) {
                    if let pr = work.pullRequest {
                        pullRequestBlock(pr, canReview: work.canReview)
                    }
                    if let changes = work.changes {
                        if work.pullRequest != nil { hairline }
                        localChangesBlock(
                            changes,
                            branchSummary: work.pullRequest == nil ? work.branchSummary : "",
                            canReview: work.pullRequest == nil && work.canReview)
                    } else if work.pullRequest == nil {
                        HStack(spacing: 10) {
                            if !work.branchSummary.isEmpty { branchLabel(work.branchSummary) }
                            Spacer(minLength: 8)
                            reviewButton(work.canReview)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func reviewButton(_ canReview: Bool) -> some View {
        if canReview, let openReview = actions.openReview {
            actionButton("Review", systemImage: "eye", action: openReview)
        }
    }

    private func pullRequestBlock(_ pr: PCodeSessionResults.PullRequest, canReview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(verbatim: "#\(pr.number)")
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                Text(pr.title)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                pullRequestChip(pr)
            }
            if !pr.branchSummary.isEmpty { branchLabel(pr.branchSummary) }
            let facts = [pr.checksLabel, pr.reviewLabel].filter { !$0.isEmpty }
            if !facts.isEmpty {
                Text(facts.joined(separator: "  ·  "))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let checkedAt = pr.checkedAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text("Checked \(Self.relativeTime(checkedAt, now: context.date) ?? "just now")")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .help(checkedAt.formatted())
                    }
                }
                Spacer(minLength: 8)
                if let refresh = actions.refreshReview {
                    actionButton(refreshing ? "Refreshing…" : "Refresh", systemImage: "arrow.clockwise") {
                        self.refresh(refresh)
                    }
                    .disabled(refreshing)
                    .help("Refresh pull request and check status from GitHub")
                }
                reviewButton(canReview)
                if let url = pr.url {
                    actionButton("Open PR", systemImage: "arrow.up.right") { openURL(url) }
                }
            }
            if let refreshError, !refreshError.isEmpty {
                Text(refreshError)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    private func refresh(_ refresh: @escaping () async throws -> Void) {
        guard !refreshing else { return }
        refreshing = true
        refreshError = nil
        Task { @MainActor in
            defer { refreshing = false }
            do {
                try await refresh()
            } catch {
                refreshError = error.localizedDescription
            }
        }
    }

    private func localChangesBlock(
        _ changes: PCodeSessionResults.LocalChanges, branchSummary: String, canReview: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    changedFilesExpanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(changedFilesExpanded ? 90 : 0))
                        Image(systemName: "doc.text")
                            .font(.system(size: 10.5))
                        Text("\(changes.fileCount) file\(changes.fileCount == 1 ? "" : "s") changed")
                        Text(verbatim: "+\(changes.added)").foregroundStyle(Color.green.opacity(0.9))
                        Text(verbatim: "−\(changes.removed)").foregroundStyle(Color.red.opacity(0.9))
                    }
                    .font(.system(size: 11.5).monospacedDigit())
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(changedFilesExpanded ? "Hide changed files" : "Show changed files")

                if let state = changes.mergeState {
                    chip(state.label, systemImage: state.symbol, tint: state.tint).help(state.detail)
                }
                if !branchSummary.isEmpty { branchLabel(branchSummary) }
                Spacer(minLength: 8)
                if let openChanges = actions.openChanges {
                    actionButton("Files", systemImage: "sidebar.right") { openChanges(nil) }
                        .help("Show this session's changes in Inspector Files")
                }
                reviewButton(canReview)
            }

            if changedFilesExpanded, !changes.files.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(changes.files) { file in
                        Button {
                            actions.openChanges?(file.path)
                        } label: {
                            HStack(spacing: 6) {
                                Text(file.kind.badge)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(fileKindColor(file.kind))
                                    .frame(width: 14, alignment: .center)
                                Text(file.path)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 6)
                                HStack(spacing: 4) {
                                    if file.added > 0 {
                                        Text(verbatim: "+\(file.added)").foregroundStyle(Color.green.opacity(0.9))
                                    }
                                    if file.removed > 0 {
                                        Text(verbatim: "−\(file.removed)").foregroundStyle(Color.red.opacity(0.9))
                                    }
                                }
                                .font(.system(size: 11).monospacedDigit())
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(actions.openChanges == nil)
                    }
                }
                .padding(.top, 2)
                .padding(.leading, 4)
            }
        }
    }

    private func branchLabel(_ text: String) -> some View {
        Label(text, systemImage: "arrow.triangle.branch")
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(text)
    }

    private func fileKindColor(_ kind: PCodeFileChangeKind) -> Color {
        switch kind {
        case .added: return .green
        case .deleted: return .red
        case .renamed: return .blue
        case .modified: return .orange
        }
    }

    private func statusChip(_ status: PCodeWorkSnapshot.Status) -> some View {
        chip(status.label, systemImage: status.symbol, tint: status.tint)
    }

    /// GitHub's word on a finished PR; while it is open, where the Board's review of it
    /// stands, if there is one.
    @ViewBuilder private func pullRequestChip(_ pr: PCodeSessionResults.PullRequest) -> some View {
        switch (pr.state, pr.status) {
        case (.merged, _): chip("Merged", systemImage: "arrow.triangle.merge", tint: .purple)
        case (.closed, _): chip("Closed", systemImage: "xmark.circle", tint: .red)
        case (_, let status?): statusChip(status)
        case (.open, nil) where pr.isDraft: chip("Draft", systemImage: "pencil.circle", tint: .secondary)
        case (.open, nil): chip("Open", systemImage: "circle.dotted", tint: .green)
        case (nil, nil): EmptyView()
        }
    }

    private func chip(_ label: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage).font(.system(size: 9.5, weight: .semibold))
            Text(label).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(tint.opacity(isDark ? 0.18 : 0.12)))
        .fixedSize()
    }

    // MARK: Plan

    private var planSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Plan", detail: "as reported by the model, not verified")
            card {
                VStack(alignment: .leading, spacing: 8) {
                    if !results.remainingSteps.isEmpty {
                        planGroup("Remaining", items: results.remainingSteps)
                    }
                    if !results.completedSteps.isEmpty {
                        planGroup("Done", items: results.completedSteps)
                    }
                    if results.cancelledStepCount > 0 {
                        Text("\(results.cancelledStepCount) step\(results.cancelledStepCount == 1 ? "" : "s") cancelled")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private func planGroup(_ title: String, items: [PCodePlanItem]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(items.count)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            PCodePlanStepRows(items: items, lineLimit: 2)
                .environment(\.pcodePlanTurnRunning, results.pending == .working)
        }
    }

    // MARK: Time

    @MainActor
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    @MainActor
    static func relativeTime(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        if now.timeIntervalSince(date) < 60 { return "just now" }
        return relativeFormatter.localizedString(for: date, relativeTo: now)
    }
}

/// An answer drawn by the app's Markdown reader (the transcript's parser, prose layout,
/// code blocks and tables). Equatable so a card re-evaluated for an unrelated change does
/// not lay its Markdown out again.
private struct PCodeResultMarkdown: View, Equatable {
    let markdown: String
    let typography: PCodeTypographySnapshot
    let background: NSColor
    let foreground: NSColor
    let isDark: Bool
    let directory: String
    let openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.markdown == rhs.markdown && lhs.typography == rhs.typography
            && lhs.background == rhs.background && lhs.foreground == rhs.foreground
            && lhs.isDark == rhs.isDark && lhs.directory == rhs.directory
    }

    var body: some View {
        PCodeMarkdownReaderView(
            markdown: markdown,
            typography: typography,
            surfaceBackground: Color(nsColor: background),
            foregroundColor: foreground,
            isDark: isDark,
            embedInScrollView: false,
            maxContentWidth: nil,
            contentPadding: EdgeInsets(),
            emptyMessage: "",
            onCopyCode: { code in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            },
            onOpenFileLink: { path, line, endLine in openFile(path, line, endLine) },
            pathBaseDirectories: [directory])
    }
}

// MARK: - A pane's result

/// The result of an open session, built from the pane's own stores. `showsAnswer` is off
/// for the transcript footer and on for Peek.
struct PCodePaneResultView: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var treeStore: PCodeConversationTreeStore
    @ObservedObject var changesStore: PCodeSessionChangesStore
    @ObservedObject var commandsStore: PCodeInspectorCommandsStore
    let showsAnswer: Bool
    let theme: PCodeTranscriptTheme
    var canOpenInspector = true
    /// Peek: leave the result and read the transcript.
    var onShowTranscript: (() -> Void)?
    @State private var mergeState: PCodeMergeState?
    @State private var branchPR: PCodeBranchPRs.Entry?
    /// The commit checked out in the session's own worktree.
    @State private var head: String?

    init(
        pane: PCodeSessionPane, session: PCodeComposerSession, workspace: PCodeWorkspace,
        showsAnswer: Bool, theme: PCodeTranscriptTheme, canOpenInspector: Bool = true,
        onShowTranscript: (() -> Void)? = nil
    ) {
        self.pane = pane
        self.session = session
        self.workspace = workspace
        self.treeStore = pane.treeStore
        self.changesStore = pane.changesStore
        self.commandsStore = pane.commandsStore
        self.showsAnswer = showsAnswer
        self.theme = theme
        self.canOpenInspector = canOpenInspector
        self.onShowTranscript = onShowTranscript
    }

    private var reviewItem: PCodeReviewItem? {
        pane.sessionID.flatMap { workspace.reviewItems[$0] }
    }

    var results: PCodeSessionResults {
        let sessionID = pane.sessionID
        let item = reviewItem
        let review = item?.snapshot
        return PCodeSessionResults.build(
            tree: treeStore.tree,
            plan: session.state.plan,
            isRunning: pane.isTurnInFlight,
            review: review,
            reviewCheckedAt: item?.checkedAt,
            reviewable: review?.showsChange ?? false,
            branchPR: branchPR?.pr,
            branchPRCheckedAt: branchPR?.checkedAt,
            head: head,
            changes: changesStore.sessionFiles,
            mergeState: mergeState,
            commands: commandsStore.commands,
            trackedWork: sessionID.map { workspace.trackedWork(for: $0) } ?? [])
    }

    /// What the merge state depends on. Rechecked when the files or the turn change, and
    /// every minute in between, since a merge can happen outside the session.
    private struct MergeCheck: Hashable {
        let directory: String
        let paths: [String]
        let base: String?
        let pullRequestMerged: Bool
        let isRunning: Bool
    }

    private var mergeCheck: MergeCheck {
        let paths = changesStore.sessionFiles.map { file -> String in
            if let absolute = file.absolutePath { return absolute }
            return file.path.hasPrefix("/") ? file.path : (pane.directory as NSString).appendingPathComponent(file.path)
        }
        let pr = PCodeSessionResults.pullRequest(
            review: reviewItem?.snapshot, branchPR: branchPR?.pr, head: head)?.pr
        return MergeCheck(
            directory: pane.directory, paths: paths, base: pr.flatMap { $0.base.isEmpty ? nil : $0.base },
            pullRequestMerged: pr?.prState?.uppercased() == "MERGED", isRunning: pane.isTurnInFlight)
    }

    private func watchMergeState(_ check: MergeCheck) async {
        guard !check.isRunning, !check.paths.isEmpty else { return }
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

    private struct PRCheck: Hashable {
        let project: String
        let directory: String
        let isRunning: Bool
    }

    private var prCheck: PRCheck {
        PRCheck(project: workspace.projectPath(for: pane), directory: pane.directory, isRunning: pane.isTurnInFlight)
    }

    /// Follow the branch's pull request whatever the plan or the Board says, since someone
    /// can merge it at any time. Git is asked often, as the answer must never outlive the
    /// commit it was about; GitHub only when due, and not while the app is in the background.
    private func watchBranchPR(_ check: PRCheck) async {
        guard !check.isRunning, !check.project.isEmpty else { return }
        let provider = PCodeGitDiffProvider()
        while !Task.isCancelled {
            let checkout = await provider.worktreeCheckout(in: check.directory)
            guard !Task.isCancelled else { return }
            showBranchPR(check, checkout)
            if let checkout, NSApp.isActive {
                await PCodeBranchPRs.shared.refreshIfDue(
                    project: check.project, directory: check.directory, checkout: checkout)
                guard !Task.isCancelled else { return }
                showBranchPR(check, checkout)
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }

    private func showBranchPR(_ check: PRCheck, _ checkout: String?) {
        let entry = checkout.flatMap { PCodeBranchPRs.shared.entry(for: check.directory, checkout: $0) }
        if entry != branchPR { branchPR = entry }
        let commit = checkout?.split(separator: " ").last.map(String.init)
        if commit != head { head = commit }
    }

    private func refreshBranchPR(_ check: PRCheck) async throws {
        guard let checkout = await PCodeGitDiffProvider().worktreeCheckout(in: check.directory) else { return }
        defer { showBranchPR(check, checkout) }
        try await PCodeBranchPRs.shared.refresh(
            project: check.project, directory: check.directory, checkout: checkout)
    }

    private var actions: PCodeResultCardActions {
        var actions = PCodeResultCardActions()
        actions.openFileLink = { [weak pane] path, line, endLine in
            pane?.openFileInInspector(path: path, line: line, endLine: endLine)
        }
        if let sessionID = pane.sessionID {
            actions.openReview = { [weak workspace] in workspace?.showReview(sessionID: sessionID) }
        }
        let item = reviewItem
        let check = branchPR?.pr == nil ? nil : prCheck
        if item != nil || check != nil {
            actions.refreshReview = { [weak workspace] in
                if let check { try await refreshBranchPR(check) }
                if let item { try await workspace?.refreshReview(item) }
            }
        }
        if canOpenInspector {
            actions.openChanges = { [weak pane] filePath in
                guard let pane else { return }
                pane.flushDeferredInspectorEvents()
                if let filePath {
                    pane.inspectorState.openChanges(filePath: filePath, scope: .session)
                } else {
                    pane.inspectorState.openChanges(scope: .session)
                }
            }
        }
        guard showsAnswer else { return actions }
        actions.showInTranscript = { [weak pane] answer in
            onShowTranscript?()
            pane?.revealTurn(answer.transcriptTurnID)
        }
        actions.branchDisabled = pane.isTurnInFlight || treeStore.isBusy || treeStore.isNavigatingTree
        actions.branch = { [weak pane] answer in
            guard let pane, !pane.isTurnInFlight, !pane.treeStore.isBusy, !pane.treeStore.isNavigatingTree else { return }
            pane.treeStore.isNavigatingTree = true
            PCodeHostControlRPC.navigateTree(
                nodeID: answer.id, edit: false, sessionID: pane.sessionID, hostID: pane.controlHostID
            ) { [weak pane] result in
                guard let pane else { return }
                pane.treeStore.isNavigatingTree = false
                switch result {
                case .success:
                    onShowTranscript?()
                    DispatchQueue.main.async { pane.refocusAfterTreeNavigation() }
                case .failure(let error):
                    pane.composer.showToast(error.localizedDescription)
                }
            }
        }
        if pane.sessionID != nil {
            actions.fork = { [weak pane, weak workspace] answer in
                guard let pane, let workspace, let target = workspace.forkTarget(
                    for: pane, turnID: answer.id, turnNumber: answer.turnNumber,
                    turnPromptExcerpt: answer.title.isEmpty ? nil : answer.title
                ) else { return }
                workspace.presentForkSheet(target)
            }
        }
        return actions
    }

    var body: some View {
        // Under the transcript the result belongs to a finished turn: while one runs, the
        // plan card and the status strip say what is happening, and nothing is built here.
        let results = showsAnswer || !pane.isTurnInFlight ? results : nil
        return Group {
            if let results, showsAnswer || results.hasOutcome {
                PCodeResultCard(
                    results: results, showsAnswer: showsAnswer, theme: theme,
                    directory: pane.directory, actions: actions)
            }
        }
        // The transcript footer has its own hosting view, outside the pane's environment.
        .pcodeWebLinks(.session(pane))
        .task(id: mergeCheck) { await watchMergeState(mergeCheck) }
        .task(id: prCheck) { await watchBranchPR(prCheck) }
        .onAppear { pane.flushDeferredInspectorEvents() }
        .onChange(of: pane.sessionID) { _, _ in pane.flushDeferredInspectorEvents() }
        .onReceive(pane.deferredInspectorEventsBuffered) {
            // Late history or reconnect replays arriving while the result is on screen.
            pane.flushDeferredInspectorEvents()
        }
    }
}

// MARK: - Peek

enum PCodePeekResultPlacement {
    /// Peek leads with the result of a finished session instead of its whole transcript.
    /// A running session shows what it is doing, and the reader can always ask for the
    /// transcript.
    static func applies(
        inPeek: Bool, interactive: Bool, isConductor: Bool, isBlank: Bool,
        isRunning: Bool, hasAnswer: Bool, readingTranscript: Bool
    ) -> Bool {
        inPeek && interactive && !isConductor && !isBlank && !isRunning && hasAnswer && !readingTranscript
    }
}

/// The scrolling result shown by Peek, with the way back to the transcript.
struct PCodePeekResultScroll<Content: View>: View {
    let theme: PCodeTranscriptTheme
    let onShowTranscript: () -> Void
    @ViewBuilder let content: () -> Content
    @ObservedObject private var typography = PCodeTypography.shared
    @State private var availableWidth: CGFloat = 0

    /// The transcript's own prose measure, so an answer wraps here as it does there.
    private var columnWidth: CGFloat {
        max(0, min(availableWidth - 32, PCodeTranscriptDocumentView.readingMeasures(for: typography.snapshot).prose))
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                content()
                Button(action: onShowTranscript) {
                    Label("Show transcript", systemImage: "list.bullet")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Show everything the session did")
            }
            .frame(width: columnWidth, alignment: .leading)
            .padding(.top, 16)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(Color(nsColor: theme.background))
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
    }
}

/// Peek of an open session: its result, from the pane's stores.
struct PCodePeekResultView: View {
    let pane: PCodeSessionPane
    let session: PCodeComposerSession
    let workspace: PCodeWorkspace
    let theme: PCodeTranscriptTheme
    let onShowTranscript: () -> Void

    var body: some View {
        PCodePeekResultScroll(theme: theme, onShowTranscript: onShowTranscript) {
            PCodePaneResultView(
                pane: pane, session: session, workspace: workspace, showsAnswer: true,
                theme: theme, canOpenInspector: false, onShowTranscript: onShowTranscript)
        }
    }
}

/// Peek of a closed session: its result read from disk (the conversation tree, the journal's
/// plan, tracked work and the review item), with no host and no transcript rows built.
struct PCodeClosedPeekResultView<Fallback: View>: View {
    let sessionID: String
    let plan: [PCodePlanItem]
    let directory: String
    @ObservedObject var workspace: PCodeWorkspace
    let theme: PCodeTranscriptTheme
    let onShowTranscript: () -> Void
    /// Shown when the session has no finished answer to lead with: its transcript.
    let fallback: () -> Fallback
    @State private var tree: PCodeConversationTree?

    init(
        sessionID: String, plan: [PCodePlanItem], directory: String, workspace: PCodeWorkspace,
        theme: PCodeTranscriptTheme, onShowTranscript: @escaping () -> Void,
        @ViewBuilder fallback: @escaping () -> Fallback
    ) {
        self.sessionID = sessionID
        self.plan = plan
        self.directory = directory
        self.workspace = workspace
        self.theme = theme
        self.onShowTranscript = onShowTranscript
        self.fallback = fallback
    }

    var body: some View {
        Group {
            if let tree {
                if PCodeSessionResults.hasAnswer(in: tree) {
                    result(tree)
                } else {
                    fallback()
                }
            } else {
                Color(nsColor: theme.background)
            }
        }
        .task(id: sessionID) {
            let id = sessionID
            let loaded = await Task.detached(priority: .userInitiated) {
                PCodeConversationTree.loadFromDisk(sessionID: id)
            }.value
            guard !Task.isCancelled else { return }
            tree = loaded ?? PCodeConversationTree()
        }
    }

    private func result(_ tree: PCodeConversationTree) -> some View {
        let item = workspace.reviewItems[sessionID]
        let results = PCodeSessionResults.build(
            tree: tree,
            plan: plan,
            review: item?.snapshot,
            reviewCheckedAt: item?.checkedAt,
            trackedWork: workspace.trackedWork(for: sessionID))
        var actions = PCodeResultCardActions()
        if let item {
            actions.refreshReview = { [weak workspace] in try await workspace?.refreshReview(item) }
        }
        return PCodePeekResultScroll(theme: theme, onShowTranscript: onShowTranscript) {
            PCodeResultCard(
                results: results, showsAnswer: true, theme: theme, directory: directory, actions: actions)
        }
    }
}

/// Fixed height so inspecting a long prompt never reflows the answer below it.
struct PCodeAnswerHeading: View {
    static let height: CGFloat = 56
    let prompt: String
    let elapsed: String?
    let theme: PCodeTranscriptTheme
    @State private var showingPrompt = false

    var body: some View {
        let accent = Color(nsColor: theme.accent)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Image(systemName: "sparkle")
                Text("Answer").fontWeight(.semibold)
                Rectangle().fill(accent.opacity(0.32)).frame(height: 1)
                if let elapsed {
                    Text(elapsed).monospacedDigit().foregroundStyle(Color(nsColor: theme.secondaryForeground))
                }
            }
            .foregroundStyle(accent)
            Button { showingPrompt.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.bubble")
                    Text(verbatim: PCodeConversationTurnNode.singleLineExcerpt(prompt, limit: 300)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .foregroundStyle(Color(nsColor: theme.secondaryForeground))
            }
            .buttonStyle(.plain)
            .help("Show full prompt")
            .popover(isPresented: $showingPrompt) {
                ScrollView {
                    Text(verbatim: prompt).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: 420).frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Transcript footer

/// Hosts a pane's result below the last row of its transcript
/// (`PCodeTranscriptDocumentView.installResultFooter`), reporting its height to the document.
@MainActor
enum PCodeTranscriptResultFooter {
    private struct Root: View {
        @ObservedObject var pane: PCodeSessionPane
        let workspace: PCodeWorkspace
        let theme: PCodeTranscriptTheme
        let onHeight: (CGFloat) -> Void

        var body: some View {
            // The measured container is always there, so a result that goes away (the next
            // turn starts) reports a height of zero and gives its room back.
            VStack(spacing: 0) {
                PCodePaneResultView(
                    pane: pane, session: pane.composer, workspace: workspace,
                    showsAnswer: false, theme: theme)
            }
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private final class HostingView: NSHostingView<Root> {
        var themeKey: PCodeTranscriptTheme?
        weak var pane: PCodeSessionPane?
        weak var workspace: PCodeWorkspace?
    }

    /// Install (or bring up to date) the footer of `pane`'s transcript.
    static func install(
        in document: PCodeTranscriptDocumentView, pane: PCodeSessionPane,
        workspace: PCodeWorkspace, theme: PCodeTranscriptTheme
    ) {
        if let existing = document.resultFooterView as? HostingView,
           existing.pane === pane, existing.workspace === workspace, existing.themeKey == theme {
            return
        }
        let root = Root(pane: pane, workspace: workspace, theme: theme) { [weak document] height in
            // Out of SwiftUI's layout pass: the document resizes and scrolls in response.
            DispatchQueue.main.async { document?.setResultFooterHeight(height) }
        }
        if let existing = document.resultFooterView as? HostingView, existing.pane === pane {
            existing.rootView = root
            existing.themeKey = theme
            existing.workspace = workspace
            return
        }
        let host = HostingView(rootView: root)
        host.sizingOptions = []
        host.themeKey = theme
        host.pane = pane
        host.workspace = workspace
        document.installResultFooter(host)
    }
}

// MARK: - Merge state

extension PCodeMergeState {
    var label: String {
        switch self {
        case .uncommitted: return "Uncommitted"
        case .unmerged(let base): return "Not merged into \(base)"
        case .merged(let base, let pushed): return pushed == false ? "Merged into \(base), not pushed" : "Merged into \(base)"
        }
    }

    var detail: String {
        switch self {
        case .uncommitted(let base): return "Some changed files aren't committed, so they aren't in \(base) yet"
        case .unmerged(let base): return "Committed on a branch that \(base) doesn't contain yet"
        case .merged(let base, let pushed):
            switch pushed {
            case true?: return "origin/\(base) contains these changes"
            case false?: return "Local \(base) contains these changes; origin/\(base) doesn't yet"
            case nil: return "\(base) contains these changes"
            }
        }
    }

    var symbol: String {
        switch self {
        case .uncommitted: return "pencil.circle"
        case .unmerged: return "arrow.triangle.branch"
        case .merged: return "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .uncommitted: return .orange
        case .unmerged: return .secondary
        case .merged: return .green
        }
    }
}
