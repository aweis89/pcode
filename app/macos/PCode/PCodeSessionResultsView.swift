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
    @Published var changedFilesExpanded = false
    @Published var verificationHistoryExpanded = false
    @Published var expandedVerificationIDs: Set<String> = []
    @Published var expandedWorkerIDs: Set<String> = []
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
    let supportsSplit: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 32

    var body: some View {
        let isDark = colorScheme == .dark
        ZStack {
            HStack(spacing: 2) {
                ForEach(PCodeSessionViewMode.allCases, id: \.self) { mode in
                    if supportsSplit || mode != .split { segment(mode, isDark: isDark) }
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
        let selected = !supportsSplit && viewMode.mode == .split ? mode == .activity : viewMode.mode == mode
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
        .help(mode == .split ? "Show live work below Activity" :
            (mode == .activity ? "What the session is doing" : "What came out of the session"))
        .accessibilityLabel(mode.title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A work-first projection in the same lower slot as the sub-agent cards.
struct PCodeResultsTray: View {
    let pane: PCodeSessionPane
    let session: PCodeComposerSession
    let workspace: PCodeWorkspace?
    let theme: PCodeTranscriptTheme
    let width: CGFloat
    @Binding var halfHeight: Bool
    @StateObject private var ui = PCodeSessionResultsUIState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Label("Results", systemImage: "rectangle.bottomthird.inset.filled")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(halfHeight ? "½" : "⅓") {
                    withAnimation(PCodeMotion.panel(reduceMotion: reduceMotion)) { halfHeight.toggle() }
                }
                .help(halfHeight ? "Shrink to one third" : "Grow to half")
                .accessibilityLabel(halfHeight ? "Shrink to one third" : "Grow to half")
                Button { pane.viewMode.select(.results, sessionID: pane.sessionID) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }.help("Show full Results").accessibilityLabel("Show full Results")
                Button { pane.viewMode.select(.activity, sessionID: pane.sessionID) } label: {
                    Image(systemName: "xmark")
                }.help("Close split").accessibilityLabel("Close split")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .frame(height: PCodeAgentOverviewSize.bar)
            PCodeSessionResultsView(pane: pane, session: session, workspace: workspace, theme: theme,
                contentWidth: max(0, width - 32), canOpenInspector: true, previewUI: ui)
        }
        .background(Color(nsColor: theme.background))
    }
}

/// The outcome of a session: what needs the user, the work, the answers, completed artifacts and evidence.
struct PCodeSessionResultsView: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var session: PCodeComposerSession
    /// Nil where there is no workspace (e.g. non-workspace previews), in which case the view stays empty.
    let workspace: PCodeWorkspace?
    let theme: PCodeTranscriptTheme
    /// The widest the text column may be: the composer card's width.
    let contentWidth: CGFloat
    let canOpenInspector: Bool
    var previewUI: PCodeSessionResultsUIState? = nil

    var body: some View {
        if let workspace {
            PCodeSessionResultsBody(
                pane: pane,
                session: session,
                workspace: workspace,
                viewMode: pane.viewMode,
                treeStore: pane.treeStore,
                agentsStore: pane.agentsStore,
                changesStore: pane.changesStore,
                commandsStore: pane.commandsStore,
                browserStore: pane.browserStore,
                downloadList: pane.browserStore.settings.downloadList,
                ui: previewUI ?? pane.resultsUI,
                preview: previewUI != nil,
                theme: theme,
                contentWidth: contentWidth,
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
    @ObservedObject var commandsStore: PCodeInspectorCommandsStore
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    @ObservedObject var downloadList: PCodeBrowserDownloadList
    @ObservedObject var ui: PCodeSessionResultsUIState
    let preview: Bool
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
    @State private var copiedDocID: String?
    @State private var refreshingReviewSessionID: String?
    @State private var refreshReviewError: String?
    @State private var pastPRs: [PCodePastPR] = []
    @State private var pastPRChecks: [PCodePastPR.CheckID: PCodePastPR.Check] = [:]
    @State private var isLoadingPastPRs = false
    @State private var pastPRRevision = 0

    private var isRefreshingCurrentReview: Bool {
        guard let sid = pane.sessionID else { return false }
        return refreshingReviewSessionID == sid
    }

    private var isDark: Bool { colorScheme == .dark }

    /// The transcript's own prose measure, so an answer wraps here as it does there.
    private var columnWidth: CGFloat {
        max(0, min(contentWidth, PCodeTranscriptDocumentView.readingMeasures(for: typography.snapshot).prose))
    }

    private var reviewItem: PCodeReviewItem? {
        pane.sessionID.flatMap { workspace.reviewItems[$0] }
    }

    private var savedSession: PCodeSessionInfo? {
        guard let sessionID = pane.sessionID, !sessionID.isEmpty else { return nil }
        return workspace.savedSession(sessionID) ?? workspace.allHistory.first(where: { $0.id == sessionID })
    }

    private struct PastPRTaskKey: Equatable {
        let sessionID: String?
        let updated: String
        let status: String
        let isArchived: Bool
        let isHidden: Bool
        let livePRID: String?
        let revision: Int
    }

    private var pastPRTaskKey: PastPRTaskKey {
        let saved = savedSession
        return PastPRTaskKey(
            sessionID: pane.sessionID,
            updated: saved?.updated ?? "",
            status: saved?.status ?? "",
            isArchived: saved?.isArchived ?? false,
            isHidden: saved.map { workspace.hiddenFolders.contains($0.normalizedProjectPath) } ?? false,
            livePRID: reviewItem.flatMap { PCodePastPR.liveID($0.snapshot) },
            revision: pastPRRevision)
    }

    private var results: PCodeSessionResults {
        let sessionID = pane.sessionID
        let item = reviewItem
        let review = item?.snapshot
        let browserSnapshot = PCodeSessionResults.browserSnapshot(from: browserStore)
        return PCodeSessionResults.build(
            tree: treeStore.tree,
            plan: session.state.plan,
            isRunning: pane.isTurnInFlight,
            review: review,
            reviewCheckedAt: item?.checkedAt,
            reviewable: review?.showsChange ?? false,
            attention: sessionID.flatMap { workspace.attention(for: $0) },
            approval: session.pendingApproval.map { ($0.title, $0.message) },
            agents: agentsStore.agents,
            changes: changesStore.sessionFiles,
            commands: commandsStore.commands,
            pastPRs: pastPRs,
            pastPRChecks: pastPRChecks,
            browserPages: browserSnapshot.pages,
            browserDownloads: browserSnapshot.downloads,
            trackedWork: sessionID.map { workspace.trackedWork(for: $0) } ?? [])
    }

    var body: some View {
        let results = results
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                if preview {
                    workCards(results)
                } else {
                    fullResults(results)
                }
            }
            .frame(width: preview ? contentWidth : columnWidth, alignment: .leading)
            .padding(.top, preview ? 6 : 16)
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
            // Hydrate agents, commands, and files stores for idle sessions even when Inspector
            // is closed, without disturbing deferred replay on unselected/background panes.
            pane.flushDeferredInspectorEvents()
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
        .onChange(of: pane.sessionID) { _, _ in
            pane.flushDeferredInspectorEvents()
            refreshReviewError = nil
            pastPRs = []
            pastPRChecks = [:]
            isLoadingPastPRs = false
        }
        .onReceive(pane.deferredInspectorEventsBuffered) {
            // Flush late history or reconnect replays arriving while Results is already mounted.
            pane.flushDeferredInspectorEvents()
        }
        .onReceive(NotificationCenter.default.publisher(for: PCodeFolderTrust.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            pastPRChecks.removeAll()
            pastPRRevision &+= 1
        }
        .task(id: pastPRTaskKey) {
            if !preview { await loadPastPullRequests(key: pastPRTaskKey) }
        }
        .background(Color(nsColor: theme.background))
    }

    @ViewBuilder private func workCards(_ results: PCodeSessionResults) -> some View {
        let column = GridItem(.adaptive(minimum: max(1, min(440, contentWidth))), spacing: 14, alignment: .topLeading)
        LazyVGrid(columns: [column], spacing: 14) {
            if let work = results.work { currentWorkSection(work) }
            PCodeTrackedWorkList(items: results.trackedWork)
            evidenceCards(results)
        }
        if let pending = results.pending {
            if !results.hasWorkCards { pendingRow(pending) }
        } else if let latest = results.latest {
            answerSection(latest, isLatest: true).frame(maxWidth: columnWidth, alignment: .leading)
        } else if !results.hasWorkCards {
            emptyState
        }
    }

    @ViewBuilder private func fullResults(_ results: PCodeSessionResults) -> some View {
        if results.isEmpty {
            emptyState
        }
        if !results.needsYou.isEmpty {
            needsYouSection(results.needsYou)
        }
        if let work = results.work {
            currentWorkSection(work)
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
        if !results.trackedWork.isEmpty {
            sectionTitle("Tracked work", detail: nil)
            PCodeTrackedWorkList(items: results.trackedWork)
        }
        if !results.previous.isEmpty {
            previousSection(results.previous)
        }
        // Secondary & historical artifacts and evidence stay below the Answer so the
        // Answer is always reachable without scrolling past a wall of cards.
        if !results.pastPullRequests.isEmpty {
            pastPullRequestsSection(results.pastPullRequests)
        }
        evidenceCards(results)
    }

    @ViewBuilder private func evidenceCards(_ results: PCodeSessionResults) -> some View {
        if !results.verifications.isEmpty {
            verificationSection(results.verifications)
        }
        if !results.workerOutcomes.isEmpty {
            workerOutcomesSection(results.workerOutcomes)
        }
        if !results.documents.isEmpty {
            documentsSection(results.documents)
        }
        if let browser = results.browser {
            browserSection(browser)
        }
        if !results.completedSteps.isEmpty || !results.remainingSteps.isEmpty {
            planSection(results)
        }
    }

    private struct ScrollEdge: Equatable {
        let offset: CGFloat
        let bottom: CGFloat
    }

    private static let contentSpace = "PCodeSessionResultsContent"

    @MainActor
    private func loadPastPullRequests(key: PastPRTaskKey) async {
        guard let session = savedSession, !workspace.hiddenFolders.contains(session.normalizedProjectPath) else {
            pastPRs = []
            pastPRChecks = [:]
            isLoadingPastPRs = false
            return
        }
        isLoadingPastPRs = true
        defer {
            if pastPRTaskKey == key { isLoadingPastPRs = false }
        }
        let scanned = await PCodePRHistory.shared.scan(session: session)
        guard !Task.isCancelled, pastPRTaskKey == key else { return }
        pastPRs = scanned.rows
        let visible = scanned.rows.filter { $0.id != key.livePRID }
        let visibleIDs = Set(visible.map(\.checkID))
        pastPRChecks = pastPRChecks.filter { visibleIDs.contains($0.key) }
        let missing = visible.filter { pastPRChecks[$0.checkID] == nil }
        guard !missing.isEmpty else { return }
        await PCodePRHistory.shared.check(missing, current: { pastPRTaskKey == key }) { update in
            guard !Task.isCancelled, pastPRTaskKey == key else { return }
            pastPRChecks.merge(update) { _, new in new }
        }
    }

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

    private func listCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) {
            content()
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

    private var hairline: some View {
        Rectangle()
            .fill(Color.primary.opacity(isDark ? 0.07 : 0.07))
            .frame(height: 1)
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
                    if let approval = session.pendingApproval {
                        // Reuse the composer's approval card so MCP Cancel, server identity,
                        // and scrollable selectable command details stay identical without
                        // showing a second copy above the composer.
                        PCodeApprovalCard(approval: approval) {
                            session.resolveApproval($0, id: approval.id)
                        }
                        .id(approval.id)
                    } else {
                        needsYouRow(
                            symbol: "hand.raised.fill", tint: .orange, title: title, text: message
                        ) { EmptyView() }
                    }
                case .workerQuestion(let agentID, let worker, let question):
                    needsYouRow(
                        symbol: "questionmark.bubble.fill", tint: .orange,
                        title: "Question from \(worker)", text: question
                    ) {
                        Button("Answer") {
                            // Route straight to Activity with this worker selected so the
                            // reader answers inline without opening the Inspector.
                            pane.openForWorkerQuestion(agentID: agentID)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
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

    // MARK: Current work (git/PR artifacts; tracked work list slots beside this)

    private func currentWorkSection(_ work: PCodeSessionResults.Work) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Current work")
            card {
                VStack(alignment: .leading, spacing: 8) {
                    if let pr = work.pullRequest {
                        livePullRequestBlock(pr, canReview: work.canReview)
                    }
                    if let changes = work.changes {
                        if work.pullRequest != nil { hairline }
                        localChangesBlock(
                            changes,
                            branchSummary: work.pullRequest == nil ? work.branchSummary : "",
                            canReview: work.pullRequest == nil && work.canReview)
                    } else if work.pullRequest == nil {
                        HStack(spacing: 10) {
                            if !work.branchSummary.isEmpty {
                                branchLabel(work.branchSummary)
                            }
                            Spacer(minLength: 8)
                            if work.canReview {
                                actionButton("Review", systemImage: "eye") { openReview() }
                            }
                        }
                    }
                }
            }
        }
    }

    private func livePullRequestBlock(_ pr: PCodeSessionResults.PullRequest, canReview: Bool) -> some View {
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
                statusChip(pr.status)
            }

            if !pr.branchSummary.isEmpty {
                branchLabel(pr.branchSummary)
            }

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
                if let item = reviewItem {
                    refreshReviewButton(item)
                }
                if canReview {
                    actionButton("Review", systemImage: "eye") { openReview() }
                }
                if let url = pr.url {
                    actionButton("Open PR", systemImage: "arrow.up.right") { NSWorkspace.shared.open(url) }
                }
            }

            if let error = refreshReviewError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    private func refreshReviewButton(_ item: PCodeReviewItem) -> some View {
        Button {
            refreshLiveReview(item)
        } label: {
            HStack(spacing: 4) {
                if isRefreshingCurrentReview {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                }
                Text("Refresh")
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
        .disabled(isRefreshingCurrentReview)
        .help("Refresh pull request and check status from GitHub")
    }

    private func refreshLiveReview(_ item: PCodeReviewItem) {
        guard refreshingReviewSessionID != item.id else { return }
        refreshingReviewSessionID = item.id
        refreshReviewError = nil
        Task { @MainActor in
            defer {
                if refreshingReviewSessionID == item.id { refreshingReviewSessionID = nil }
            }
            do {
                try await workspace.refreshReview(item)
            } catch {
                if pane.sessionID == item.id {
                    refreshReviewError = error.localizedDescription
                }
            }
        }
    }

    private func localChangesBlock(
        _ changes: PCodeSessionResults.LocalChanges,
        branchSummary: String,
        canReview: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    ui.changedFilesExpanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(ui.changedFilesExpanded ? 90 : 0))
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
                .help(ui.changedFilesExpanded ? "Hide changed files" : "Show changed files")

                if !branchSummary.isEmpty {
                    branchLabel(branchSummary)
                }

                Spacer(minLength: 8)

                if canOpenInspector {
                    actionButton("Files", systemImage: "sidebar.right") {
                        pane.flushDeferredInspectorEvents()
                        pane.inspectorState.openChanges(scope: .session)
                    }
                    .help("Show this session's changes in Inspector Files")
                }
                if canReview {
                    actionButton("Review", systemImage: "eye") { openReview() }
                }
            }

            if ui.changedFilesExpanded, !changes.files.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(changes.files) { file in
                        Button {
                            guard canOpenInspector else { return }
                            pane.flushDeferredInspectorEvents()
                            pane.inspectorState.openChanges(filePath: file.path, scope: .session)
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
                        .disabled(!canOpenInspector)
                        .help("Open \(file.path) diff in Inspector Files")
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
            markdownView(answer.markdown)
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

    private func markdownView(_ markdown: String) -> some View {
        PCodeSessionResultsMarkdown(
            markdown: markdown,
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
                if !preview { showActivity() }
                pane.revealTurn(answer.transcriptTurnID)
            }
            .help("Switch to Activity at this turn")

            if answer.canBranch {
                actionButton("Branch", systemImage: "arrow.triangle.branch") {
                    branchFromTurn(answer.id)
                }
                .disabled(pane.isTurnInFlight || treeStore.isBusy || treeStore.isNavigatingTree)
                .help("Rewind context to this turn and continue on a new branch")
            }

            if answer.canFork, pane.sessionID != nil {
                actionButton("Fork", systemImage: "square.on.square") {
                    forkFromTurn(answer)
                }
                .help("Launch a separate forked session starting from this turn")
            }
        }
    }

    private func previousSection(_ answers: [PCodeSessionResults.Answer]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Previous answers", detail: "\(answers.count)")
            listCard {
                ForEach(Array(answers.enumerated()), id: \.element.id) { index, answer in
                    previousRow(answer)
                    if index < answers.count - 1 { hairline }
                }
            }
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
                    markdownView(answer.markdown)
                    answerActions(answer)
                }
                .padding(.horizontal, 12)
                .padding(.top, 2)
                .padding(.bottom, 10)
            }
        }
    }

    // MARK: Past pull requests

    private func pastPullRequestsSection(_ prs: [PCodeSessionResults.PastPullRequest]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle("Past pull requests", detail: "\(prs.count)")
                Spacer(minLength: 8)
                if isLoadingPastPRs {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                } else {
                    Button {
                        pastPRChecks.removeAll()
                        pastPRRevision &+= 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Refresh past pull request status")
                }
            }
            listCard {
                ForEach(Array(prs.enumerated()), id: \.element.id) { index, pr in
                    pastPRRow(pr)
                    if index < prs.count - 1 { hairline }
                }
            }
        }
    }

    private func pastPRRow(_ pr: PCodeSessionResults.PastPullRequest) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Button {
                    NSWorkspace.shared.open(pr.url)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.pull")
                            .font(.system(size: 10.5))
                        Text(verbatim: "\(pr.repo)#\(pr.number)")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9.5))
                    }
                    .foregroundStyle(Color.accentColor)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(pr.url.absoluteString)

                if !pr.title.isEmpty {
                    Text(pr.title)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                pastPRStatusChip(pr.check)
            }

            HStack(spacing: 8) {
                if !pr.branchSummary.isEmpty {
                    Text(pr.branchSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if let when = Self.relativeTime(pr.recorded) {
                    Text(when)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func pastPRStatusChip(_ check: PCodePastPR.Check?) -> some View {
        let label = check?.label ?? "Checking…"
        let tint: Color
        switch check?.status?.state {
        case .merged: tint = .purple
        case .open where check?.status?.isDraft == false: tint = .green
        case .closed: tint = .red
        default: tint = .secondary
        }
        return Text(label)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Capsule().fill(tint.opacity(isDark ? 0.18 : 0.12)))
            .fixedSize()
    }

    // MARK: Verification (observed command results)

    private func verificationSection(_ items: [PCodeSessionResults.VerificationResult]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Verification")
            DisclosureGroup(isExpanded: $ui.verificationHistoryExpanded) {
                listCard {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        verificationRow(item)
                        if index < items.count - 1 { hairline }
                    }
                }
            } label: {
                PCodeChipFlowLayout(spacing: 12) {
                    ForEach(PCodeSessionResults.verificationSummaries(from: items), id: \.kind) { summary in
                        HStack(spacing: 4) {
                            verificationStatusGlyph(summary.status)
                            Text(summary.label).font(.system(size: 12))
                        }
                    }
                }
                .help("Show verification commands and output")
            }
        }
    }

    private func verificationRow(_ item: PCodeSessionResults.VerificationResult) -> some View {
        let expanded = ui.expandedVerificationIDs.contains(item.id)
        let hasDetails = !item.outputSnippet.isEmpty || canOpenInspector
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetails else { return }
                if expanded {
                    ui.expandedVerificationIDs.remove(item.id)
                } else {
                    ui.expandedVerificationIDs.insert(item.id)
                }
            } label: {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .opacity(hasDetails ? 1 : 0)
                        .rotationEffect(.degrees(expanded ? 90 : 0))

                    verificationStatusGlyph(item.status)

                    Text(item.kind.label)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(
                            Capsule().fill(Color.primary.opacity(isDark ? 0.08 : 0.06))
                        )
                        .fixedSize()

                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.command)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if let turnTitle = item.turnTitle {
                            Text(turnTitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 8)

                    if case .failed(let code) = item.status, let code {
                        Text("exit \(code)")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.red)
                            .fixedSize()
                    }
                    if let elapsed = item.elapsedSeconds, elapsed >= 0.1 {
                        Text(PCodeComposerStatus.formatElapsed(elapsed))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    if !item.outputSnippet.isEmpty {
                        Text(item.outputSnippet)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(isDark ? 0.06 : 0.04))
                            )
                    }
                    if canOpenInspector {
                        actionButton("Open in Inspector", systemImage: "terminal") {
                            pane.flushDeferredInspectorEvents()
                            pane.inspectorState.openCommand(callID: item.id)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 9)
            }
        }
    }

    @ViewBuilder
    private func verificationStatusGlyph(_ status: PCodeSessionResults.VerificationResult.Status) -> some View {
        switch status {
        case .running:
            PCodeInspectorPulseDot(pulsing: true)
        case .passed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
        }
    }

    // MARK: Worker outcomes

    private func workerOutcomesSection(_ outcomes: [PCodeSessionResults.WorkerOutcome]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Worker outcomes", detail: "\(outcomes.count)")
            listCard {
                ForEach(Array(outcomes.enumerated()), id: \.element.id) { index, outcome in
                    workerOutcomeRow(outcome)
                    if index < outcomes.count - 1 { hairline }
                }
            }
        }
    }

    private func workerOutcomeRow(_ outcome: PCodeSessionResults.WorkerOutcome) -> some View {
        let expanded = ui.expandedWorkerIDs.contains(outcome.id)
        let hasDetails = !outcome.reportMarkdown.isEmpty || outcome.error != nil || canOpenInspector
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetails else { return }
                if expanded {
                    ui.expandedWorkerIDs.remove(outcome.id)
                } else {
                    ui.expandedWorkerIDs.insert(outcome.id)
                }
            } label: {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .opacity(hasDetails ? 1 : 0)
                        .rotationEffect(.degrees(expanded ? 90 : 0))

                    workerStatusGlyph(outcome.status)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(outcome.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let verdict = outcome.reviewVerdict {
                                Text(verdict)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .frame(height: 17)
                                    .background(
                                        Capsule().fill(Color.primary.opacity(isDark ? 0.09 : 0.07))
                                    )
                                    .lineLimit(1)
                            }
                        }
                        if let turnTitle = outcome.turnTitle {
                            Text(turnTitle)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 8)

                    if let elapsed = outcome.elapsedSeconds, elapsed >= 1 {
                        Text(PCodeComposerStatus.formatElapsed(elapsed))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let error = outcome.error {
                        Text(error)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    if !outcome.reportMarkdown.isEmpty {
                        markdownView(outcome.reportMarkdown)
                    }
                    if canOpenInspector {
                        actionButton("Open in Inspector", systemImage: "person.2") {
                            pane.flushDeferredInspectorEvents()
                            pane.inspectorState.openAgent(callID: outcome.id)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder
    private func workerStatusGlyph(_ status: PCodeSessionResults.WorkerOutcome.Status) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "stop.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Generated documents

    private func documentsSection(_ docs: [PCodeSessionResults.DocumentArtifact]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Documents", detail: "\(docs.count)")
            listCard {
                ForEach(Array(docs.enumerated()), id: \.element.id) { index, doc in
                    documentRow(doc)
                    if index < docs.count - 1 { hairline }
                }
            }
        }
    }

    private func documentRow(_ doc: PCodeSessionResults.DocumentArtifact) -> some View {
        HStack(spacing: 8) {
            Image(systemName: documentSymbol(for: doc.fileExtension))
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(doc.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if doc.path != doc.name {
                    Text(doc.path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if doc.addedLines > 0 {
                Text("+\(doc.addedLines)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Color.green.opacity(0.9))
            }
            if canOpenInspector {
                actionButton("Open", systemImage: "doc.text") {
                    pane.openFileInInspector(path: doc.absolutePath ?? doc.path)
                }
                .help("Open \(doc.path) in Inspector")
            }
            actionButton(
                copiedDocID == doc.id ? "Copied" : "Copy path",
                systemImage: copiedDocID == doc.id ? "checkmark" : "doc.on.doc"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(doc.absolutePath ?? doc.path, forType: .string)
                copiedDocID = doc.id
                let id = doc.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    if copiedDocID == id { copiedDocID = nil }
                }
            }
            .help("Copy path to clipboard")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func documentSymbol(for ext: String) -> String {
        switch ext {
        case "png", "jpg", "jpeg", "webp", "svg": return "photo"
        case "html", "htm": return "globe"
        case "pdf": return "doc.richtext"
        default: return "doc.text"
        }
    }

    // MARK: Browser artifacts

    private func browserSection(_ browser: PCodeSessionResults.BrowserArtifacts) -> some View {
        let parts = [
            browser.pages.isEmpty ? nil : "\(browser.pages.count) page\(browser.pages.count == 1 ? "" : "s")",
            browser.downloads.isEmpty ? nil : "\(browser.downloads.count) download\(browser.downloads.count == 1 ? "" : "s")",
        ].compactMap { $0 }
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Browser", detail: parts.joined(separator: " · "))
            listCard {
                ForEach(Array(browser.pages.enumerated()), id: \.element.id) { index, page in
                    browserPageRow(page)
                    if index < browser.pages.count - 1 || !browser.downloads.isEmpty { hairline }
                }
                ForEach(Array(browser.downloads.enumerated()), id: \.element.id) { index, download in
                    browserDownloadRow(download)
                    if index < browser.downloads.count - 1 { hairline }
                }
            }
        }
    }

    private func browserPageRow(_ page: PCodeSessionResults.BrowserPage) -> some View {
        Button {
            browserStore.selectTab(page.id)
            if canOpenInspector {
                pane.inspectorState.openBrowser()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(page.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(page.url)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canOpenInspector)
        .help("Open this tab in Inspector Browser")
    }

    private func browserDownloadRow(_ download: PCodeSessionResults.BrowserDownload) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(download.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(downloadStatusText(download))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            if download.state == .completed, let destination = download.destination {
                actionButton("Reveal", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
                .help("Reveal in Finder")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func downloadStatusText(_ download: PCodeSessionResults.BrowserDownload) -> String {
        switch download.state {
        case .completed:
            if let bytes = download.byteCount {
                return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            }
            return "Downloaded"
        case .downloading, .waiting:
            return "Downloading…"
        case .failed:
            return "Failed"
        case .interrupted:
            return "Interrupted"
        case .cancelled:
            return "Cancelled"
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

    private func branchFromTurn(_ turnID: String) {
        guard !pane.isTurnInFlight, !treeStore.isBusy, !treeStore.isNavigatingTree else { return }
        treeStore.isNavigatingTree = true
        PCodeHostControlRPC.navigateTree(
            nodeID: turnID,
            edit: false,
            sessionID: pane.sessionID,
            hostID: pane.controlHostID
        ) { [weak pane] result in
            guard let pane else { return }
            pane.treeStore.isNavigatingTree = false
            switch result {
            case .success:
                pane.showActivityForReveal()
                DispatchQueue.main.async { pane.refocusAfterTreeNavigation() }
            case .failure(let error):
                if let composer = pane.composer {
                    composer.showToast(error.localizedDescription)
                } else {
                    NSSound.beep()
                }
            }
        }
    }

    private func forkFromTurn(_ answer: PCodeSessionResults.Answer) {
        guard let target = workspace.forkTarget(
            for: pane,
            turnID: answer.id,
            turnNumber: answer.turnNumber,
            turnPromptExcerpt: answer.title.isEmpty ? nil : answer.title
        ) else { return }
        workspace.presentForkSheet(target)
    }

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

/// An answer or worker report drawn by the app's Markdown reader (the transcript's parser,
/// prose layout, code blocks and tables). Equatable so a Results view re-evaluated for an
/// unrelated change (a tool call, a status tick) does not lay its Markdown out again.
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
