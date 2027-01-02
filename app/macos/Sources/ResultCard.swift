import AppKit
import Combine
import SwiftUI

// A session's result (`dev/session-display.md`): the question and final answer, and the
// session's work. Peek draws the answer, the status by the session's name opens the work
// (`WorkStatus.swift`), and the transcript shows only what needs following up.

enum SessionResultPlacement {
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
struct ResultCardActions {
    var showInTranscript: ((SessionResults.Answer) -> Void)?
    var branch: ((SessionResults.Answer) -> Void)?
    var branchDisabled = false
    var fork: ((SessionResults.Answer) -> Void)?
    var openReview: (() -> Void)?
    var refreshReview: (() async throws -> Void)?
    var openChanges: ((_ filePath: String?) -> Void)?
    /// A changed file's diff, for its row's hover, and reading the patches that needs.
    var fileDiff: ((SessionResults.ChangedFile) -> FileDiff?)?
    var loadFileDiffs: (() async -> Void)?
    /// What the patches are read from: they are read again when it changes.
    var fileDiffSource: FileDiffSource?

    struct FileDiffSource: Equatable {
        let recorded: RecordedChanges?
        var isRunning = false
    }
    var openFileLink: (@MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void)?
    /// Names lines picked in a changed file's diff in the session's message.
    var referenceLines: ((LineReference, LineSnippet?) -> Void)?
}

/// The result of one session, from a `SessionResults` value. It keeps no session
/// state and reads no store, so the transcript footer, a live Peek and a closed-session
/// Peek all draw the same thing.
struct ResultCard: View {
    enum Scope {
        /// Peek: the question, the answer and the tracked work. Its header has the changes.
        case full
        /// The session's changes and tracked work, from its status (`WorkStatusButton`).
        case work
        /// Under the transcript's answer: `SessionResults.followUps`.
        case followUps
    }

    @Environment(\.openURL) private var openURL
    let results: SessionResults
    let scope: Scope
    let theme: TranscriptTheme
    let directory: String
    var actions = ResultCardActions()
    /// What the session is flagged for in the Inbox, for the status line.
    var attention: SessionAttention?
    /// Peek's own rows between the status line and the answer (earlier questions).
    var lead: AnyView?

    @ObservedObject private var typography = Typography.shared
    /// Nil until the reader says: open where the card was opened to see them.
    @State private var changedFilesChoice: Bool?
    @State private var copied = false
    @State private var refreshing = false
    @State private var refreshError: String?
    @StateObject private var filePeek = ChangedFilePeek()
    /// What the changed files need to show their whole paths.
    @State private var filesWidth: CGFloat = 0

    private var isDark: Bool { theme.isDark }
    private var changedFilesExpanded: Bool { changedFilesChoice ?? (scope == .work) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if scope == .full {
                let facts = results.statusFacts(attention: attention)
                if !facts.isEmpty { ResultStatusLine(facts: facts, isDark: isDark) }
                lead
                if let pending = results.pending {
                    pendingRow(pending)
                }
                if let latest = results.latest {
                    answerSection(latest, isLatest: results.pending == nil)
                }
            }
            let items = scope == .followUps ? results.followUps : results.trackedWork
            if scope == .work, let work = results.work {
                if work.pullRequest != nil || work.changes != nil || work.canReview { sessionWorkSection(work) }
                let others = work.otherCreatedPRs
                if !others.isEmpty { createdPRsSection(others, besideOwn: work.pullRequest != nil) }
            }
            if !items.isEmpty {
                workItemsSection(items)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.colorScheme, isDark ? .dark : .light)
    }

    // MARK: Building blocks

    /// `since` adds how long ago that was, kept current while the card is open.
    private func sectionTitle(_ text: String, detail: String? = nil, since: Date? = nil) -> some View {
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
            if let since {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(Self.relativeTime(since, now: context.date) ?? "")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private static let cardPadding: CGFloat = 12

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, Self.cardPadding)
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
                Image(symbol: systemImage)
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

    private func pendingRow(_ pending: SessionResults.Pending) -> some View {
        card {
            HStack(spacing: 8) {
                switch pending {
                case .working:
                    RunningDot().frame(width: 13, height: 13)
                    Text("Working…")
                        .font(.system(size: 12.5, weight: .medium))
                case .noAnswer(let status):
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Self.noAnswerText(status))
                            .font(.system(size: 12.5))
                            .lineLimit(2)
                        // Which request that was: the answer below replies to an earlier one.
                        ForEach(results.unanswered.suffix(3)) { question in
                            Text(verbatim: ConversationTurnNode.singleLineExcerpt(PromptImages.excerpt(question.prompt), limit: 300))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .help(question.prompt)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    static func noAnswerText(_ status: ConversationTurnNode.Status) -> String {
        switch status {
        case .failed: return "The latest turn failed before a final answer."
        case .cancelled: return "The latest turn was cancelled before a final answer."
        case .interrupted, .running: return "The latest turn was interrupted before a final answer."
        case .completed: return "The latest turn ended without a final answer."
        }
    }

    private func answerSection(_ answer: SessionResults.Answer, isLatest: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(
                answer.fuller != nil ? "Latest update" : isLatest ? "Answer" : "Latest finished answer",
                since: answer.endedAt)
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
            markdown(answer.markdown)
            if let fuller = answer.fuller {
                sectionTitle("Full answer", since: fuller.at)
                    .padding(.top, 8)
                markdown(fuller.markdown)
            }
            answerActions(answer)
            if !answer.earlierReplies.isEmpty {
                ResultReplies(
                    replies: answer.earlierReplies, theme: theme, directory: directory,
                    openFile: actions.openFileLink ?? { _, _, _ in })
                    .id(answer.id)
            }
        }
    }

    private func markdown(_ text: String) -> some View {
        ResultMarkdown(
            markdown: text,
            typography: typography.snapshot,
            background: theme.background,
            foreground: theme.foreground,
            isDark: theme.isDark,
            directory: directory,
            openFile: actions.openFileLink ?? { _, _, _ in },
            palette: theme.palette)
            .equatable()
    }

    private func answerActions(_ answer: SessionResults.Answer) -> some View {
        HStack(spacing: 6) {
            actionButton(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(answer.fullText, forType: .string)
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
                actionButton("Fork", systemImage: GitHubSymbol.fork) { fork(answer) }
                    .help("Launch a separate forked session starting from this turn")
            }
        }
    }

    // MARK: Tracked work

    private func workItemsSection(_ items: [TrackedWorkItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Work", detail: "as reported by the agent")
            ForEach(items) { item in
                card { workItem(item) }
            }
        }
    }

    private func workItem(_ item: TrackedWorkItem) -> some View {
        let checks = results.checks(for: item)
        let references = item.artifacts.filter { !SessionResults.isCheck($0) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(item.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(item.statusLine)
                    .font(.system(size: 11))
                    .foregroundStyle(item.needsInput ? Color.pcodeAttention : Color.secondary)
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

    private func checkRow(_ check: SessionResults.Check) -> some View {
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
    private func checkGlyph(_ observed: SessionResults.Check.Observed?) -> some View {
        switch observed {
        case .passed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(.pcodeSuccess)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.pcodeError)
        case .running:
            RunningDot().frame(width: 11, height: 11)
        case .ran:
            Image(systemName: "circle.lefthalf.filled").font(.system(size: 11)).foregroundStyle(.secondary)
        case nil:
            Image(systemName: "circle.dashed").font(.system(size: 11)).foregroundStyle(.tertiary)
        }
    }

    static func checkHelp(_ observed: SessionResults.Check.Observed?) -> String {
        switch observed {
        case nil: return "The agent named this check. Pcode did not see this command run in this session."
        case .ran:
            return "The agent named this check. Pcode saw it run, but its output was piped or its "
                + "status discarded, so the exit code is not this command's own."
        default: return "The agent named this check. The result is what Pcode saw the command do."
        }
    }

    static func checkStatusText(_ check: SessionResults.Check, commandsLoaded: Bool) -> String {
        guard let observed = check.observed else { return commandsLoaded ? "Not observed" : "Reported" }
        guard observed != .running, observed != .ran, let seconds = check.elapsedSeconds, seconds >= 1 else { return observed.label }
        return "\(observed.label) · \(Int(seconds.rounded()))s"
    }

    private func referenceRow(_ artifact: TrackedWorkItem.Artifact) -> some View {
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

    private func sessionWorkSection(_ work: SessionResults.Work) -> some View {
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

    private func pullRequestBlock(_ pr: SessionResults.PullRequest, canReview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(symbol: GitHubSymbol.pullRequest)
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
        _ changes: SessionResults.LocalChanges, branchSummary: String, canReview: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    changedFilesChoice = !changedFilesExpanded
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

                Spacer(minLength: 8)
                if actions.fileDiff != nil, let first = changes.files.first {
                    actionButton("Slides", systemImage: Self.slidesSymbol) { showSlides(changes.files, at: first) }
                        .help("Go through the diffs one file at a time")
                }
                if let openChanges = actions.openChanges {
                    actionButton("Files", systemImage: "sidebar.right") { openChanges(nil) }
                        .help("Show this session's changes in Inspector Files")
                }
                reviewButton(canReview)
            }
            // On their own line: beside the counts and the buttons they left neither any room.
            if changes.mergeState != nil || !branchSummary.isEmpty {
                HStack(spacing: 8) {
                    if let state = changes.mergeState {
                        chip(state.label, systemImage: state.symbol, tint: state.tint).help(state.detail)
                    }
                    if !branchSummary.isEmpty { branchLabel(branchSummary) }
                }
            }

            if changedFilesExpanded, !changes.files.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(changes.files) { file in
                        let canOpen = actions.openChanges != nil || actions.fileDiff != nil
                        let showsButtons = canOpen && filePeek.activeID == file.id
                        ZStack(alignment: .trailing) {
                            Button {
                                guard let openChanges = actions.openChanges else {
                                    return showSlides(changes.files, at: file)
                                }
                                filePeek.close()
                                openChanges(file.path)
                            } label: {
                                ResultFileRow(file: file, showsCounts: !showsButtons)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canOpen)
                            .accessibilityActions {
                                if actions.fileDiff != nil {
                                    Button("Show in slides") { showSlides(changes.files, at: file) }
                                }
                                if actions.openChanges != nil, file.kind != .deleted, let openFile = actions.openFileLink {
                                    Button("Open file in Inspector") { openFile(file.absolutePath ?? file.path, nil, nil) }
                                }
                            }
                            if showsButtons { fileButtons(file, in: changes.files).padding(.trailing, 2) }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                                .fill(Color.primary.opacity(filePeek.markedID == file.id ? 0.08 : 0)))
                        // Outside the button, which is disabled with nowhere to open the file.
                        .contentShape(Rectangle())
                        .onHover { inside in
                            guard let fileDiff = actions.fileDiff else { return }
                            filePeek.hoverChanged(
                                inside, file: file, theme: theme, diff: fileDiff,
                                reference: actions.referenceLines.map { [weak filePeek] reference in
                                    { lines, snippet in
                                        filePeek?.close()
                                        reference(lines, snippet)
                                    }
                                })
                        }
                    }
                }
                .padding(.horizontal, -ResultFileRow.horizontalPadding)
                .onDisappear { filePeek.close() }
                .onChange(of: changes.files) { _, files in filePeek.filesChanged(files) }
                .task(id: actions.fileDiffSource) { await actions.loadFileDiffs?() }
            }
        }
        // Folded too, for the slides to find the window.
        .background { ChangedFilePeekAnchor(peek: filePeek) }
        // Folded too, so the button that folds them stays where it was clicked.
        .onChange(of: changes.files, initial: true) { _, files in
            let widest = files.map(ResultFileRow.width(of:)).max() ?? 0
            filesWidth = widest + 2 * (Self.cardPadding - ResultFileRow.horizontalPadding)
        }
        .preference(key: ChangedFilesWidthKey.self, value: filesWidth)
    }

    private static let slidesSymbol = "rectangle.stack"

    /// The files' diffs one at a time over the window, in place of this card.
    private func showSlides(_ files: [SessionResults.ChangedFile], at file: SessionResults.ChangedFile) {
        guard let diff = actions.fileDiff, let index = files.firstIndex(where: { $0.id == file.id }),
              let window = filePeek.anchor?.window,
              let root = (window.parent ?? window).contentView?.superview else { return }
        filePeek.close()
        let viewer = ChangedFilesViewer(
            files: files, index: index, theme: theme,
            source: .init(
                diff: diff, load: actions.loadFileDiffs,
                openInInspector: actions.openChanges.map { open in { open($0.path) } },
                reference: actions.referenceLines))
        WorkspacePreview.show(viewer, in: root)
        FloatingCardController.dismissActive(in: root.window)
    }

    /// Where a file can be seen large or in the side panel, as on the transcript's edit rows.
    private func fileButtons(
        _ file: SessionResults.ChangedFile, in files: [SessionResults.ChangedFile]
    ) -> some View {
        HStack(spacing: 2) {
            if actions.fileDiff != nil {
                fileButton("Show in slides", systemImage: Self.slidesSymbol, file: file) {
                    showSlides(files, at: file)
                }
            }
            if let openChanges = actions.openChanges {
                fileButton("Open diff in Inspector", systemImage: "sidebar.right", file: file) {
                    openChanges(file.path)
                }
            }
            if file.kind != .deleted, let openFile = actions.openFileLink {
                fileButton("Open file in Inspector", systemImage: "doc.text", file: file) {
                    openFile(file.absolutePath ?? file.path, nil, nil)
                }
            }
        }
    }

    private func fileButton(
        _ label: String, systemImage: String, file: SessionResults.ChangedFile, action: @escaping () -> Void
    ) -> some View {
        Button {
            filePeek.close()
            action()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel("\(label), \(file.path)")
    }

    private func branchLabel(_ text: String) -> some View {
        Label(text, systemImage: "arrow.triangle.branch")
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(text)
    }

    /// The rest of what the session opened: `besideOwn` when the branch's is above already.
    private func createdPRsSection(_ prs: [SessionResults.CreatedPR], besideOwn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(besideOwn ? "Other pull requests" : "Pull requests")
            card {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(prs) { pr in
                        if pr.id != prs.first?.id { hairline }
                        createdPRRow(pr)
                    }
                }
            }
        }
    }

    private func createdPRRow(_ pr: SessionResults.CreatedPR) -> some View {
        Button { openURL(pr.url) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(symbol: GitHubSymbol.pullRequest)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(verbatim: "#\(pr.number)").font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    Text(pr.title).font(.system(size: 12.5)).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 8)
                    stateChip(pr.state, isDraft: pr.isDraft)
                }
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let checked = pr.checkedAt.flatMap { Self.relativeTime($0, now: context.date) }
                    let facts = [
                        pr.repo, pr.checksLabel, pr.reviewLabel,
                        pr.isUnavailable ? "Status unavailable" : checked.map { "Checked \($0)" } ?? "",
                    ]
                    Text(facts.filter { !$0.isEmpty }.joined(separator: "  ·  "))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(pr.url.absoluteString)
        .accessibilityHint("Opens it on GitHub")
    }

    private func statusChip(_ status: WorkSnapshot.Status) -> some View {
        chip(status.label, systemImage: status.symbol, tint: status.tint)
    }

    /// GitHub's word on a finished PR; while it is open, where the Board's review of it
    /// stands, if there is one.
    @ViewBuilder private func pullRequestChip(_ pr: SessionResults.PullRequest) -> some View {
        if let status = pr.status, pr.state != .merged, pr.state != .closed {
            statusChip(status)
        } else {
            stateChip(pr.state, isDraft: pr.isDraft)
        }
    }

    @ViewBuilder private func stateChip(_ state: BranchPR.State?, isDraft: Bool) -> some View {
        switch state {
        case .merged: chip("Merged", systemImage: GitHubSymbol.merge, tint: .green)
        case .closed: chip("Closed", systemImage: "xmark.circle", tint: .red)
        case .open where isDraft: chip("Draft", systemImage: "pencil.circle", tint: .secondary)
        case .open: chip("Open", systemImage: "circle.dotted", tint: .green)
        case nil: EmptyView()
        }
    }

    private func chip(_ label: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(symbol: systemImage).font(.system(size: 9.5, weight: .semibold))
            Text(label).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(tint.opacity(isDark ? 0.18 : 0.12)))
        .fixedSize()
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
struct ResultMarkdown: View, Equatable {
    let markdown: String
    let typography: TypographySnapshot
    let background: NSColor
    let foreground: NSColor
    let isDark: Bool
    let directory: String
    let openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void
    /// What the reader draws its colours from, so a switch in Settings redraws an open card.
    let palette: AppPalette
    private let prose = AppPalette.currentProse

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.palette == rhs.palette && lhs.prose == rhs.prose && lhs.markdown == rhs.markdown && lhs.typography == rhs.typography
            && lhs.background == rhs.background && lhs.foreground == rhs.foreground
            && lhs.isDark == rhs.isDark && lhs.directory == rhs.directory
    }

    var body: some View {
        MarkdownReaderView(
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
            pathBaseDirectories: [directory],
            previewsAnswerImages: true)
    }
}

// MARK: - A pane's result

/// The result of an open session, built from the pane's own stores.
struct PaneResultView: View {
    @ObservedObject var pane: SessionPane
    let workspace: Workspace
    /// The review item, tracked work, attention and the saved session's project.
    @ObservedObject private var resources: Workspace.Resources
    @ObservedObject var watch: WorkWatch
    @ObservedObject var treeStore: ConversationTreeStore
    @ObservedObject var changesStore: SessionChangesStore
    @ObservedObject var commandsStore: InspectorCommandsStore
    let scope: ResultCard.Scope
    let theme: TranscriptTheme
    var canOpenInspector = true
    /// The reader opened something elsewhere (a file, the review): a popover steps aside.
    var onLeave: (() -> Void)?
    /// Peek: leave the result and read the transcript.
    var onShowTranscript: (() -> Void)?
    /// Peek's own rows above the answer.
    let lead: AnyView?

    init(
        pane: SessionPane, workspace: Workspace,
        scope: ResultCard.Scope, theme: TranscriptTheme, canOpenInspector: Bool = true,
        onLeave: (() -> Void)? = nil, onShowTranscript: (() -> Void)? = nil, lead: AnyView? = nil
    ) {
        self.pane = pane
        self.workspace = workspace
        resources = workspace.resources
        self.watch = pane.workWatch
        self.onLeave = onLeave
        self.treeStore = pane.treeStore
        self.changesStore = pane.changesStore
        self.commandsStore = pane.commandsStore
        self.scope = scope
        self.theme = theme
        self.canOpenInspector = canOpenInspector
        self.onShowTranscript = onShowTranscript
        self.lead = lead
    }

    private var reviewItem: ReviewItem? {
        pane.sessionID.flatMap { resources.reviewItems[$0] }
    }

    var results: SessionResults {
        let sessionID = pane.sessionID
        let item = reviewItem
        let review = item?.snapshot
        return SessionResults.build(
            tree: treeStore.tree,
            isRunning: pane.isTurnInFlight,
            review: review,
            reviewCheckedAt: item?.checkedAt,
            reviewable: review?.showsChange ?? false,
            branchPR: watch.branchPR?.pr,
            branchPRCheckedAt: watch.branchPR?.checkedAt,
            head: watch.head,
            changes: changes,
            mergeState: watch.mergeState,
            createdPRs: watch.createdPRs,
            commands: commandsStore.commands,
            trackedWork: sessionID.map { resources.taskBoard.trackedWork(for: $0) } ?? [])
    }

    private var directory: String { pane.workDirectory }

    private var changes: [FileDiff] {
        watch.files(edits: changesStore.sessionFiles, in: directory, isRunning: changesStore.isTurnRunning)
    }

    private var actions: ResultCardActions {
        var actions = ResultCardActions()
        actions.openFileLink = { [weak pane] path, line, endLine in
            onLeave?()
            pane?.openFileInInspector(path: path, line: line, endLine: endLine)
        }
        if let sessionID = pane.sessionID {
            actions.openReview = { [weak workspace] in
                onLeave?()
                workspace?.showReview(sessionID: sessionID)
            }
        }
        let item = reviewItem
        let check = watch.branchPR?.pr == nil ? nil : WorkWatch.PRCheck(pane: pane, workspace: workspace)
        if item != nil || check != nil {
            actions.refreshReview = { [weak workspace] in
                await watch.promptCreated()
                if let check { try await watch.refreshPullRequest(check) }
                if let item { try await workspace?.refreshReview(item) }
            }
        }
        if canOpenInspector {
            actions.openChanges = { [weak pane] filePath in
                guard let pane else { return }
                onLeave?()
                pane.flushDeferredInspectorEvents()
                let shown = pane.changesStore.files(for: .session)
                let wanted = changes.first { $0.path == filePath }?.resolvedPath(in: directory)
                if let file = shown.first(where: { $0.path == filePath || $0.resolvedPath(in: directory) == wanted }) {
                    pane.inspectorState.openChanges(filePath: file.path, scope: .session)
                } else {
                    pane.inspectorState.openChanges(scope: shown.isEmpty ? .branch : .session)
                }
            }
        }
        if scope == .work, canOpenInspector {
            actions.referenceLines = { [weak pane] lines, snippet in
                onLeave?()
                pane?.revealComposer()
                pane?.composer.addLines(lines, snippet: snippet)
            }
        }
        if scope == .work {
            actions.fileDiff = { [weak pane] file in
                pane.flatMap { $0.changesStore.diff(of: file, in: $0.workDirectory) }
            }
            actions.loadFileDiffs = { [weak pane] in await pane?.changesStore.loadRecordedPatches() }
            actions.fileDiffSource = .init(recorded: changesStore.recorded, isRunning: pane.isTurnInFlight)
        }
        guard scope == .full else { return actions }
        actions.showInTranscript = { [weak pane] answer in
            onShowTranscript?()
            pane?.revealTurn(answer.transcriptTurnID)
        }
        actions.branchDisabled = pane.isTurnInFlight || treeStore.isBusy || treeStore.isNavigatingTree
        actions.branch = { [weak pane] answer in
            guard let pane, !pane.isTurnInFlight, !pane.treeStore.isBusy, !pane.treeStore.isNavigatingTree else { return }
            pane.treeStore.isNavigatingTree = true
            HostControlRPC.navigateTree(
                nodeID: answer.id, sessionID: pane.sessionID, hostID: pane.controlHostID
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
        // Follow-ups belong to a finished turn: nothing is built under a running one.
        let results = scope == .followUps && pane.isTurnInFlight ? nil : results
        return VStack(alignment: .leading, spacing: 10) {
            if scope == .followUps, !pane.isTurnInFlight, let ci = watch.ciLine {
                CommitCIRow(ci: ci).environment(\.colorScheme, theme.isDark ? .dark : .light)
            }
            if let results, scope != .followUps || !results.followUps.isEmpty {
                ResultCard(
                    results: results, scope: scope, theme: theme,
                    directory: directory, actions: actions,
                    attention: scope == .full
                        ? pane.sessionID.flatMap { resources.attention.event(for: $0) } : nil,
                    lead: lead)
            }
        }
        // The transcript footer has its own hosting view, outside the pane's environment.
        .onAppear { pane.flushDeferredInspectorEvents() }
        .onChange(of: pane.sessionID) { _, _ in pane.flushDeferredInspectorEvents() }
        .onReceive(pane.deferredInspectorEventsBuffered) {
            // Late history or reconnect replays arriving while the result is on screen.
            pane.flushDeferredInspectorEvents()
        }
    }
}

// MARK: - Peek

enum PeekResultPlacement {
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
struct PeekResultScroll<Content: View>: View {
    let theme: TranscriptTheme
    let onShowTranscript: () -> Void
    @ViewBuilder let content: () -> Content
    @ObservedObject private var typography = Typography.shared
    @State private var availableWidth: CGFloat = 0

    /// The transcript's own prose measure, so an answer wraps here as it does there.
    private var columnWidth: CGFloat {
        max(0, min(availableWidth - 32, TranscriptDocumentView.readingMeasures(for: typography.snapshot).prose))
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
            .padding(.top, 12)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(Color(nsColor: theme.background))
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
    }
}

/// Peek of an open session: its result, from the pane's stores.
struct PeekResultView: View {
    let pane: SessionPane
    let workspace: Workspace
    let theme: TranscriptTheme
    let onShowTranscript: () -> Void

    var body: some View {
        PeekResultScroll(theme: theme, onShowTranscript: onShowTranscript) {
            PaneResultView(
                pane: pane, workspace: workspace, scope: .full,
                theme: theme, canOpenInspector: false, onShowTranscript: onShowTranscript,
                lead: AnyView(PaneEarlierQuestions(pane: pane, treeStore: pane.treeStore, theme: theme)))
        }
    }
}

// MARK: - Transcript footer

/// Hosts a pane's result below the last row of its transcript
/// (`TranscriptDocumentView.installResultFooter`), reporting its height to the document.
@MainActor
enum TranscriptResultFooter {
    private struct Root: View {
        @ObservedObject var pane: SessionPane
        let workspace: Workspace
        let theme: TranscriptTheme
        let onHeight: (CGFloat) -> Void

        var body: some View {
            // The measured container is always there, so a result that goes away (the next
            // turn starts) reports a height of zero and gives its room back.
            VStack(spacing: 0) {
                PaneResultView(
                    pane: pane, workspace: workspace, scope: .followUps, theme: theme)
            }
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .pcodePalette(theme.palette)
        }
    }

    private final class HostingView: NSHostingView<Root> {
        var themeKey: TranscriptTheme?
        weak var pane: SessionPane?
        weak var workspace: Workspace?
    }

    /// Install (or bring up to date) the footer of `pane`'s transcript.
    static func install(
        in document: TranscriptDocumentView, pane: SessionPane,
        workspace: Workspace, theme: TranscriptTheme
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

extension MergeState {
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

/// The most a card's changed files need to show their whole paths, for a card that can widen.
struct ChangedFilesWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A changed file's kind, path and line counts. Without the room, its folders are cut before
/// its name.
struct ResultFileRow: View {
    static let horizontalPadding: CGFloat = 4
    private static let spacing: CGFloat = 6
    private static let badgeWidth: CGFloat = 14
    private static let countSpacing: CGFloat = 4
    private static let countsMinWidth: CGFloat = 42
    private static let pathFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    let file: SessionResults.ChangedFile
    var showsCounts = true

    var body: some View {
        HStack(spacing: Self.spacing) {
            Text(file.kind.badge)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(kindColor)
                .frame(width: Self.badgeWidth, alignment: .center)
            Text(file.path)
                .font(Font(Self.pathFont as CTFont))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: Self.spacing)
            HStack(spacing: Self.countSpacing) {
                if let added = Self.added(file) {
                    Text(verbatim: added).foregroundStyle(Color.green.opacity(0.9))
                }
                if let removed = Self.removed(file) {
                    Text(verbatim: removed).foregroundStyle(Color.red.opacity(0.9))
                }
            }
            .font(Font(Self.countFont as CTFont))
            // Its buttons take the counts' place, not room of their own.
            .frame(minWidth: Self.countsMinWidth, alignment: .trailing)
            .opacity(showsCounts ? 1 : 0)
        }
        .padding(.vertical, 3.5)
        .padding(.horizontal, Self.horizontalPadding)
    }

    /// What a row needs to show all of `file`'s path.
    static func width(of file: SessionResults.ChangedFile) -> CGFloat {
        func measure(_ text: String, _ font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        let counts = [added(file), removed(file)].compactMap { $0 }.map { measure($0, countFont) }
        let countsWidth = counts.reduce(0, +) + countSpacing * CGFloat(max(0, counts.count - 1))
        return 2 * horizontalPadding + badgeWidth + measure(file.path, pathFont)
            + 4 * spacing + max(countsWidth, countsMinWidth)
    }

    private static func added(_ file: SessionResults.ChangedFile) -> String? {
        file.added > 0 ? "+\(file.added)" : nil
    }

    private static func removed(_ file: SessionResults.ChangedFile) -> String? {
        file.removed > 0 ? "−\(file.removed)" : nil
    }

    private var kindColor: Color {
        switch file.kind {
        case .added: .green
        case .deleted: .red
        case .renamed: .blue
        case .modified: .orange
        }
    }
}
