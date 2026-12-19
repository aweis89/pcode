import AppKit
import Combine
import SwiftUI

// The Activity / Results switcher and the Results view of a native session pane
// (`dev/session-display.md`). Results is laid over the transcript, which stays mounted
// underneath, so switching never disturbs the transcript's pin or scroll position.

/// What the Results view remembers per pane while it is not on screen: it is only mounted
/// while shown, so a hidden one costs a streaming session nothing.
final class PCodeSessionResultsUIState: ObservableObject {
    @Published var expandedAnswerIDs: Set<String> = []
    /// Where the reader left Results scrolled.
    var scrollY: CGFloat = 0
}

enum PCodeSessionViewSwitcherPlacement {
    /// Only the session's own interactive pane switches views: Peek and Conductor reuse the
    /// pane view to show a transcript, and a pane nothing was sent from has nothing to show.
    static func applies(
        interactive: Bool, isConductor: Bool, inPeek: Bool, isBlank: Bool
    ) -> Bool {
        interactive && !isConductor && !inPeek && !isBlank
    }
}

/// `Activity | Results`, drawn like the inspector's tabs.
struct PCodeSessionViewSwitcher: View {
    @ObservedObject var viewMode: PCodeSessionViewModeState
    let sessionID: String?
    let isRunning: Bool
    let background: Color

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 32

    var body: some View {
        let isDark = colorScheme == .dark
        ZStack {
            HStack(spacing: 2) {
                ForEach(PCodeSessionViewMode.allCases, id: \.self) { mode in
                    segment(mode, isDark: isDark)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.05 : 0.04))
            )

            if viewMode.offersResults, viewMode.mode == .activity {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        select(.results)
                    } label: {
                        HStack(spacing: 4) {
                            Text("View results")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(Capsule().fill(Color.accentColor.opacity(isDark ? 0.18 : 0.12)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("The turn finished while you were reading earlier activity")
                    .padding(.trailing, 12)
                    .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .background(background)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(isDark ? 0.07 : 0.08))
                .frame(height: 1)
        }
        .animation(PCodeMotion.micro(reduceMotion: reduceMotion), value: viewMode.offersResults)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session view")
    }

    private func select(_ mode: PCodeSessionViewMode) {
        guard viewMode.mode != mode else { return }
        withAnimation(PCodeMotion.micro(reduceMotion: reduceMotion)) {
            viewMode.select(mode, sessionID: sessionID)
        }
    }

    private func segment(_ mode: PCodeSessionViewMode, isDark: Bool) -> some View {
        let selected = viewMode.mode == mode
        return Button {
            select(mode)
        } label: {
            HStack(spacing: 5) {
                Text(mode.title)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize()
                if mode == .activity, isRunning {
                    PCodeInspectorPulseDot(pulsing: true)
                } else if mode == .results, viewMode.offersResults, !selected {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                }
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary.opacity(0.85))
            .padding(.horizontal, 12)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(selected ? (isDark ? 0.11 : 0.08) : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(mode == .activity ? "What the session is doing" : "What came out of the session")
        .accessibilityLabel(mode.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// The outcome of a session: what needs the user, the work, the answers, the plan.
struct PCodeSessionResultsView: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    /// Nil where there is no workspace (tests): work and attention are then left out.
    let workspace: PCodeWorkspace?
    let theme: PCodeTranscriptTheme
    /// The widest the text column may be: the composer card's width.
    let contentWidth: CGFloat
    let canOpenInspector: Bool

    var body: some View {
        if let workspace {
            PCodeSessionResultsBody(
                pane: pane, session: session, workspace: workspace, viewMode: pane.viewMode,
                treeStore: pane.treeStore, agentsStore: pane.agentsStore, changesStore: pane.changesStore,
                ui: pane.resultsUI, theme: theme, contentWidth: contentWidth,
                canOpenInspector: canOpenInspector)
        }
    }
}

private struct PCodeSessionResultsBody: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var viewMode: PCodeSessionViewModeState
    @ObservedObject var treeStore: PCodeConversationTreeStore
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    @ObservedObject var changesStore: PCodeSessionChangesStore
    @ObservedObject var ui: PCodeSessionResultsUIState
    @ObservedObject private var typography = PCodeTypography.shared
    let theme: PCodeTranscriptTheme
    let contentWidth: CGFloat
    let canOpenInspector: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var position = ScrollPosition(edge: .top)
    @State private var answerBottom: CGFloat = 0
    @State private var userScrolled = false
    @State private var restoredScroll = false
    @State private var copiedAnswerID: String?

    private var isDark: Bool { colorScheme == .dark }

    /// The transcript's own prose measure, so an answer wraps here as it does there.
    private var columnWidth: CGFloat {
        max(0, min(contentWidth, PCodeTranscriptDocumentView.readingMeasures(for: typography.snapshot).prose))
    }

    private var results: PCodeSessionResults {
        let sessionID = pane.sessionID
        let review = sessionID.flatMap { workspace.reviewItems[$0]?.snapshot }
        return PCodeSessionResults.build(
            tree: treeStore.tree,
            plan: session.state.plan,
            isRunning: pane.isTurnInFlight,
            review: review,
            reviewable: review?.showsChange ?? false,
            attention: sessionID.flatMap { workspace.attention(for: $0) },
            approval: session.pendingApproval.map { ($0.title, $0.message) },
            agents: agentsStore.agents,
            changes: changesStore.sessionFiles)
    }

    var body: some View {
        let results = results
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                if results.isEmpty {
                    emptyState
                }
                if !results.needsYou.isEmpty {
                    needsYouSection(results.needsYou)
                }
                if let work = results.work {
                    workSection(work)
                }
                if let pending = results.pending {
                    pendingRow(pending)
                }
                if let latest = results.latest {
                    answerSection(latest, isLatest: results.pending == nil)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.frame(in: .named(Self.contentSpace)).maxY
                        } action: { answerBottom = $0 }
                }
                if !results.previous.isEmpty {
                    previousSection(results.previous)
                }
                if !results.completedSteps.isEmpty || !results.remainingSteps.isEmpty {
                    planSection(results)
                }
            }
            .frame(width: columnWidth, alignment: .leading)
            .padding(.top, 16)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
            .coordinateSpace(.named(Self.contentSpace))
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: ScrollEdge.self) { geometry in
            ScrollEdge(offset: geometry.contentOffset.y, bottom: geometry.contentOffset.y + geometry.containerSize.height)
        } action: { old, new in
            // Until the saved offset is back in place, the first layout's zero is not the reader's.
            guard restoredScroll else { return }
            ui.scrollY = max(0, new.offset)
            if abs(new.offset - old.offset) > 1 { userScrolled = true }
            // Scrolling to the end of the newest answer reads the session at once, as
            // reaching the transcript's end does. Short of that, the usual dwell applies.
            if userScrolled, answerBottom > 0, new.bottom >= answerBottom {
                workspace.userReachedTranscriptEnd(pane)
            }
        }
        .onAppear {
            let saved = ui.scrollY
            guard saved > 0 else {
                restoredScroll = true
                return
            }
            // After the first layout pass: the content has no height to scroll in before it.
            DispatchQueue.main.async {
                position.scrollTo(y: saved)
                DispatchQueue.main.async { restoredScroll = true }
            }
        }
        .background(Color(nsColor: theme.background))
    }

    private struct ScrollEdge: Equatable {
        let offset: CGFloat
        let bottom: CGFloat
    }

    private static let contentSpace = "PCodeSessionResultsContent"

    // MARK: Sections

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

    private func card<Content: View>(tint: Color? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((tint ?? Color.primary).opacity(tint == nil ? (isDark ? 0.05 : 0.035) : (isDark ? 0.13 : 0.09)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder((tint ?? Color.primary).opacity(tint == nil ? (isDark ? 0.08 : 0.07) : 0.3), lineWidth: 1)
            )
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No results yet")
                .font(.system(size: 13, weight: .semibold))
            Text("The session's answer, its work and anything that needs you will show here.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            actionButton("Open Activity", systemImage: "list.bullet") { showActivity() }
                .padding(.top, 2)
        }
        .padding(.top, 24)
    }

    // MARK: Needs you

    private func needsYouSection(_ items: [PCodeSessionResults.NeedsYou]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Needs you")
            ForEach(items) { item in
                switch item {
                case .attention:
                    // The pane's own banner, with its reply chips and dismissal.
                    PCodeSessionAttentionHost(workspace: workspace, pane: pane)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                case .approval(let title, let message):
                    needsYouRow(
                        symbol: "hand.raised.fill", tint: .orange, title: title, text: message
                    ) {
                        if let approval = session.pendingApproval {
                            Button(approval.denyLabel) { session.resolveApproval(.decline, id: approval.id) }
                                .controlSize(.small)
                            Button(approval.allowLabel) { session.resolveApproval(.accept, id: approval.id) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                case .workerQuestion(let agentID, let worker, let question):
                    needsYouRow(
                        symbol: "questionmark.bubble.fill", tint: .orange,
                        title: "Question from \(worker)", text: question
                    ) {
                        if canOpenInspector {
                            Button("Answer") {
                                pane.flushDeferredInspectorEvents()
                                pane.inspectorState.openAgent(callID: agentID, focusAnswer: true)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                case .work(let status, let reason):
                    needsYouRow(
                        symbol: status.symbol, tint: status.tint,
                        title: status == .blocked ? "Work is blocked" : "Ready for your review", text: reason
                    ) {
                        Button("Review") { openReview() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    private func needsYouRow<Actions: View>(
        symbol: String, tint: Color, title: String, text: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        card(tint: tint) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                    if !text.isEmpty {
                        Text(text)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) { actions() }
            }
        }
    }

    // MARK: Current work

    private func workSection(_ work: PCodeSessionResults.Work) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Current work")
            card {
                VStack(alignment: .leading, spacing: 7) {
                    if let pr = work.pullRequest {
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
                            statusChip(pr.status)
                        }
                        let facts = [pr.checksLabel, pr.reviewLabel].filter { !$0.isEmpty }
                        if !facts.isEmpty {
                            Text(facts.joined(separator: "  ·  "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 10) {
                        if !work.branch.isEmpty {
                            Label(work.branch, systemImage: "arrow.triangle.branch")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if let changes = work.changes {
                            Button {
                                pane.flushDeferredInspectorEvents()
                                pane.inspectorState.openChanges(scope: .session)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 10.5))
                                    Text("\(changes.fileCount) file\(changes.fileCount == 1 ? "" : "s") changed")
                                    Text(verbatim: "+\(changes.added)").foregroundStyle(Color.green.opacity(0.9))
                                    Text(verbatim: "−\(changes.removed)").foregroundStyle(Color.red.opacity(0.9))
                                }
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canOpenInspector)
                            .help("Show this session's changes in Files")
                        }
                        Spacer(minLength: 8)
                        if work.canReview {
                            actionButton("Review", systemImage: "eye") { openReview() }
                        }
                        if let url = work.pullRequest?.url {
                            actionButton("Open PR", systemImage: "arrow.up.right") { NSWorkspace.shared.open(url) }
                        }
                    }
                }
            }
        }
    }

    private func statusChip(_ status: PCodeWorkSnapshot.Status) -> some View {
        HStack(spacing: 4) {
            Image(systemName: status.symbol).font(.system(size: 9.5, weight: .semibold))
            Text(status.label).font(.system(size: 10.5, weight: .semibold))
        }
        .foregroundStyle(status.tint)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(status.tint.opacity(isDark ? 0.18 : 0.12)))
    }

    // MARK: Answers

    private func pendingRow(_ pending: PCodeSessionResults.Pending) -> some View {
        card {
            HStack(spacing: 8) {
                switch pending {
                case .working:
                    PCodeRunningDot().frame(width: 13, height: 13)
                    Text("Working…")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("The answer will show here when the turn finishes.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                case .noAnswer(let status):
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
                    Text(Self.noAnswerText(status))
                        .font(.system(size: 12.5))
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                actionButton("Open Activity", systemImage: "list.bullet") { showActivity() }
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
            promptLine(answer)
            markdown(answer)
            answerActions(answer)
        }
    }

    private func promptLine(_ answer: PCodeSessionResults.Answer) -> some View {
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
    }

    private func markdown(_ answer: PCodeSessionResults.Answer) -> some View {
        PCodeSessionResultsMarkdown(
            markdown: answer.markdown,
            typography: typography.snapshot,
            background: theme.background,
            foreground: theme.foreground,
            isDark: theme.isDark,
            directory: pane.directory,
            openFile: { [weak pane] path, line, endLine in
                pane?.openFileInInspector(path: path, line: line, endLine: endLine)
            })
            .equatable()
    }

    private func answerActions(_ answer: PCodeSessionResults.Answer) -> some View {
        HStack(spacing: 6) {
            actionButton(
                copiedAnswerID == answer.id ? "Copied" : "Copy",
                systemImage: copiedAnswerID == answer.id ? "checkmark" : "doc.on.doc"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(answer.markdown, forType: .string)
                copiedAnswerID = answer.id
                let id = answer.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    if copiedAnswerID == id { copiedAnswerID = nil }
                }
            }
            .help("Copy the answer as Markdown")
            actionButton("Show in transcript", systemImage: "arrow.turn.down.right") {
                showActivity()
                pane.revealTurn(answer.transcriptTurnID)
            }
            .help("Switch to Activity at this turn")
        }
    }

    private func previousSection(_ answers: [PCodeSessionResults.Answer]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Previous answers", detail: "\(answers.count)")
            VStack(spacing: 0) {
                ForEach(Array(answers.enumerated()), id: \.element.id) { index, answer in
                    previousRow(answer)
                    if index < answers.count - 1 {
                        Rectangle()
                            .fill(Color.primary.opacity(isDark ? 0.07 : 0.07))
                            .frame(height: 1)
                    }
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.05 : 0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isDark ? 0.08 : 0.07), lineWidth: 1)
            )
        }
    }

    private func previousRow(_ answer: PCodeSessionResults.Answer) -> some View {
        let expanded = ui.expandedAnswerIDs.contains(answer.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if expanded {
                    ui.expandedAnswerIDs.remove(answer.id)
                } else {
                    ui.expandedAnswerIDs.insert(answer.id)
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(answer.title)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if let when = Self.relativeTime(answer.endedAt) {
                        Text(when)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(answer.title), \(expanded ? "expanded" : "collapsed")")

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    markdown(answer)
                    answerActions(answer)
                }
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 10)
            }
        }
    }

    // MARK: Plan

    private func planSection(_ results: PCodeSessionResults) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Plan steps", detail: "as reported by the model, not verified")
            card {
                VStack(alignment: .leading, spacing: 8) {
                    if !results.remainingSteps.isEmpty {
                        planGroup("Remaining", count: results.remainingSteps.count, items: results.remainingSteps)
                    }
                    if !results.completedSteps.isEmpty {
                        planGroup("Marked completed", count: results.completedSteps.count, items: results.completedSteps)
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

    private func planGroup(_ title: String, count: Int, items: [PCodePlanItem]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(count)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            PCodePlanStepRows(items: items, lineLimit: 2)
        }
    }

    // MARK: Actions

    private func actionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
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

    private func showActivity() {
        viewMode.select(.activity, sessionID: pane.sessionID)
    }

    private func openReview() {
        guard let sessionID = pane.sessionID else { return }
        workspace.showReview(sessionID: sessionID)
    }

    static func relativeTime(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        if now.timeIntervalSince(date) < 60 { return "just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

/// An answer drawn by the app's Markdown reader (the transcript's parser, prose layout,
/// code blocks and tables). Equatable so a Results view re-evaluated for an unrelated
/// change (a tool call, a status tick) does not lay its answers out again.
private struct PCodeSessionResultsMarkdown: View, Equatable {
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
