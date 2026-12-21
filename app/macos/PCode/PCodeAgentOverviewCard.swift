import AppKit
import SwiftUI

/// The grid owns identity and sizing. Focusing a card only changes its frame, so its
/// scroll position, transcript subscription and draft can all stay in place. Each card
/// reports the height its content needs (`naturalHeight`) without measuring its own frame.
struct PCodeAgentOverviewCard: View {
    /// Streaming transcripts step upward in chunks so the conversation above stays steady.
    static let liveStep: CGFloat = 48
    /// Floor for a live worker's streaming viewport so one-line output doesn't look cramped.
    static let minimumLiveContentHeight: CGFloat = 64
    /// Below this width, switch from the single-line header to a compact two-line header.
    static let wideHeaderThreshold: CGFloat = 390
    private static let noticeLimit: CGFloat = 78

    let agent: PCodeInspectorAgentItem
    let agentsStore: PCodeInspectorAgentsStore
    let actions: PCodeInspectorActions
    let focused: Bool
    let canFocus: Bool
    /// `nil` when folding does not apply; `true` collapses a finished card to its header bar.
    var folded: Bool? = nil
    var toggleFold: (() -> Void)? = nil
    let theme: PCodeTranscriptTheme
    let sessionDirectory: String?
    let showTranscript: () -> Void
    let toggleFocus: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var showActivity = false
    @State private var isWideHeader = true
    @State private var headerHeight: CGFloat = 0
    @State private var composerHeight: CGFloat = 0
    @State private var noticeHeight: CGFloat = 0
    @State private var textHeight: CGFloat = 0
    @State private var reportHeight: CGFloat = 0
    @State private var transcriptHeight: CGFloat = 0
    @State private var liveHeight: CGFloat = 0
    @State private var liveWidth: CGFloat = 0

    private typealias Activity = PCodeInspectorActivityView
    private var title: String {
        let purpose = Activity.cleanAgentTitle(for: agent)
        return purpose.prefix(1).uppercased() + purpose.dropFirst()
    }
    private var hasActivity: Bool { agent.hasLiveOutput || !agent.nestedCalls.isEmpty }
    private var hasReport: Bool { !agent.isActive && !agent.reportMarkdown.isEmpty }
    private var isFolded: Bool { folded == true }

    static func naturalHeight(header: CGFloat, content: CGFloat, footer: CGFloat, folded: Bool) -> CGFloat {
        guard header > 0 else { return 0 }
        if folded { return header.rounded(.up) }
        guard content > 0 else { return 0 }
        // 1pt for the divider under the header.
        return (header + 1 + content + footer).rounded(.up)
    }

    static func quantizedLiveHeight(_ measured: CGFloat, previous: CGFloat) -> CGFloat {
        guard measured > 0 else { return previous }
        let stepped = max(minimumLiveContentHeight, ceil(measured / liveStep) * liveStep)
        return max(previous, stepped)
    }

    private var naturalHeight: CGFloat {
        if isFolded {
            return Self.naturalHeight(header: headerHeight, content: 0, footer: 0, folded: true)
        }
        let notice = agent.isActive ? nil : agent.error
        let showsNotice = notice.map { !$0.isEmpty && $0 != agent.reportMarkdown } ?? false
        var bodyHeight: CGFloat
        if hasReport && !showActivity {
            bodyHeight = reportHeight
        } else if hasActivity {
            bodyHeight = agent.isActive ? liveHeight : transcriptHeight
        } else if !showsNotice {
            bodyHeight = textHeight
        } else {
            bodyHeight = 0
        }
        if showsNotice {
            let capped = (hasReport || hasActivity) ? min(Self.noticeLimit, noticeHeight) : noticeHeight
            bodyHeight += capped
        }
        return Self.naturalHeight(
            header: headerHeight,
            content: bodyHeight,
            footer: agent.isActive ? composerHeight : 0,
            folded: false)
    }

    private var borderColor: Color {
        if PCodeSessionAgents.isWaiting(agent) { return Color.orange.opacity(0.58) }
        if isFolded && agent.status == .failed { return Color.red.opacity(0.48) }
        return Color.primary.opacity(scheme == .dark ? 0.13 : 0.10)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        VStack(spacing: 0) {
            header
                .modifier(PCodeHeightReader(height: $headerHeight))
            if !isFolded {
                Divider().opacity(0.55)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .clipped()
                if agent.isActive {
                    PCodeAgentOverviewComposer(
                        agent: agent, actions: actions,
                        steering: agentsStore.overview.input(for: agent.id))
                        .modifier(PCodeHeightReader(height: $composerHeight))
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            let wide = width >= Self.wideHeaderThreshold
            if wide != isWideHeader { isWideHeader = wide }
            if abs(width - liveWidth) > 4 {
                liveWidth = width
                liveHeight = Self.quantizedLiveHeight(transcriptHeight, previous: 0)
            }
        }
        // Round the surface, not the embedded AppKit views: a SwiftUI shape mask can
        // obscure the native transcript and Markdown reader when nested in a scroll view.
        .background(shape.fill(Color(nsColor: theme.background))
            .shadow(color: .black.opacity(scheme == .dark ? 0.14 : 0.05), radius: 2, y: 1))
        .overlay(shape.strokeBorder(borderColor).allowsHitTesting(false))
        .preference(
            key: PCodeOverviewCardHeightKey.self,
            value: PCodeOverviewCardMeasurement(height: naturalHeight, folded: isFolded))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-overview-\(agent.id)")
    }

    private var header: some View {
        let model = PCodeAgentModelPresentation.parse(agent.model)
        let tint = (model?.palette ?? .neutral).tint(isDark: scheme == .dark)
        let singleRow = isWideHeader || isFolded
        let statusText = Activity.statusLabel(for: agent.status)
        let fullMeta = metadata.isEmpty ? statusText : "\(statusText) · \(metadata)"
        let shortMeta = compactMetadata.isEmpty ? statusText : "\(statusText) · \(compactMetadata)"
        let metaTooltip = [agent.model, agent.workerID].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 4) {
            Image(nsImage: PCodeDelegateModelBadgeView.providerIcon(model) ?? NSImage())
                .renderingMode(.template)
                .resizable().scaledToFit()
                .frame(width: singleRow ? 12 : 13, height: singleRow ? 12 : 13)
                .foregroundStyle(tint)
                .frame(width: singleRow ? 20 : 22, height: singleRow ? 20 : 22)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
                .padding(.trailing, 3)

            if singleRow {
                applySingleRowHeaderTap(
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(minWidth: isFolded ? 48 : 100, alignment: .leading)
                            .help(agent.taskPrompt.isEmpty ? title : agent.taskPrompt)
                        Spacer(minLength: 0)
                        HStack(spacing: 5) {
                            statusIcon
                                .accessibilityHidden(true)
                            ViewThatFits(in: .horizontal) {
                                Text(fullMeta).fixedSize()
                                Text(shortMeta).fixedSize()
                                Text(statusText)
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)
                        .help(metaTooltip)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                )
                .accessibilityElement(children: .combine)
            } else {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .help(agent.taskPrompt.isEmpty ? title : agent.taskPrompt)
                    HStack(spacing: 4) {
                        statusIcon
                            .accessibilityHidden(true)
                        ViewThatFits(in: .horizontal) {
                            Text(fullMeta).fixedSize()
                            Text(shortMeta)
                        }
                        .help(metaTooltip)
                    }
                    .foregroundStyle(.secondary)
                    .font(.system(size: 10.5))
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if canFocus || focused { toggleFocus() } }
                .accessibilityElement(children: .combine)
            }

            if !isFolded && hasReport && hasActivity {
                PCodeInspectorIconButton(systemImage: showActivity ? "doc.text" : "list.bullet",
                                         label: showActivity ? "Show report" : "Show activity") {
                    showActivity.toggle()
                }
            }
            if let folded, let toggleFold {
                PCodeInspectorIconButton(
                    systemImage: folded ? "chevron.down" : "chevron.up",
                    label: folded ? "Expand worker card" : "Collapse worker card",
                    action: toggleFold)
            }
            if canFocus || focused {
                PCodeInspectorIconButton(systemImage: focused ? "square.grid.2x2" : "viewfinder",
                                         label: focused ? "Show all workers" : "Focus worker", action: toggleFocus)
            }
            PCodeInspectorIconButton(systemImage: "arrow.up.right.square",
                                     label: "Open full worker transcript", action: showTranscript)
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .background(
            Color.primary.opacity(0.018),
            in: isFolded
                ? UnevenRoundedRectangle(topLeadingRadius: 11, bottomLeadingRadius: 11, bottomTrailingRadius: 11, topTrailingRadius: 11)
                : UnevenRoundedRectangle(topLeadingRadius: 11, topTrailingRadius: 11))
    }

    @ViewBuilder
    private func applySingleRowHeaderTap<V: View>(_ view: V) -> some View {
        if isFolded {
            view.onTapGesture { toggleFold?() }
        } else {
            view.onTapGesture(count: 2) { if canFocus || focused { toggleFocus() } }
        }
    }

    static func compactMetadataText(model: String?, workerID: String?, fallback: String) -> String {
        let shortModel = model.flatMap { $0.isEmpty ? nil : PCodeWorkerIdentity.shortName($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let worker = workerID.flatMap { $0.isEmpty ? nil : $0 }
        return shortModel ?? worker ?? fallback
    }

    private var compactMetadata: String {
        Self.compactMetadataText(model: agent.model, workerID: agent.workerID, fallback: metadata)
    }

    private var metadata: String {
        var parts: [String] = []
        if let model = agent.model, !model.isEmpty { parts.append(PCodeWorkerIdentity.shortName(model)) }
        if agent.isActive && !agent.livePlan.isEmpty {
            parts.append("Plan \(PCodePlanProgress.countLabel(agent.livePlan))")
        } else if let tokens = agent.tokens, tokens > 0 {
            parts.append(Activity.formatTokenCount(tokens))
        }
        if let id = agent.workerID, !id.isEmpty, id != title { parts.append(id) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var statusIcon: some View {
        switch agent.status {
        case .running: Circle().fill(Color.accentColor).frame(width: 7, height: 7)
        case .waiting: Image(systemName: "questionmark.circle.fill").font(.system(size: 11)).foregroundStyle(.orange)
        case .completed: Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11)).foregroundStyle(.red)
        case .cancelled: Image(systemName: "slash.circle").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var content: some View {
        let notice = agent.isActive ? nil : agent.error
        VStack(spacing: 0) {
            if let notice, !notice.isEmpty, notice != agent.reportMarkdown {
                ScrollView {
                    Text(notice)
                        .font(.system(size: 12, weight: .medium))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .modifier(PCodeHeightReader(height: $noticeHeight))
                }
                .frame(maxHeight: hasActivity || hasReport ? Self.noticeLimit : .infinity)
                .background(Color.red.opacity(0.08))
            }
            if hasReport && !showActivity {
                PCodeAgentOverviewReport(
                    agent: agent, agentsStore: agentsStore, actions: actions,
                    theme: theme, sessionDirectory: sessionDirectory,
                    onContentHeightChange: { height in
                        if abs(height - reportHeight) > 0.5 { reportHeight = height }
                    })
            } else if hasActivity {
                // The same native scroll host as PCodeFittedEventTranscript. The card,
                // unlike an inspector row, already has a bounded viewport to fill.
                PCodeEventTranscriptView(
                    feed: agentsStore.streamFeed(for: agent.id), theme: theme,
                    typographyTransform: Activity.reportTypography,
                    onContentHeightChange: { height in
                        if abs(height - transcriptHeight) > 0.5 { transcriptHeight = height }
                        let stepped = Self.quantizedLiveHeight(height, previous: liveHeight)
                        if abs(stepped - liveHeight) > 0.5 { liveHeight = stepped }
                    },
                    onInspectFile: { actions.openSource($0, $1, $2) })
            } else if notice?.isEmpty != false {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(initialMessage).foregroundStyle(.secondary)
                        if agent.isActive && !agent.taskPrompt.isEmpty && agent.taskPrompt != title {
                            Text(agent.taskPrompt).textSelection(.enabled)
                        }
                    }
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(11)
                    .modifier(PCodeHeightReader(height: $textHeight))
                }
            }
        }
    }

    private var initialMessage: String {
        switch agent.status {
        case .running:
            if let step = agent.livePlan.first(where: { $0.status == "in_progress" }) {
                return step.activeForm.isEmpty ? step.content : step.activeForm
            }
            return agent.activityPhase.isEmpty ? "Waiting for first activity…" : agent.activityPhase
        case .waiting: return "Waiting for an answer…"
        case .cancelled: return "Worker stopped."
        case .failed: return agent.detail.isEmpty ? "Worker failed before returning a report." : agent.detail
        case .completed: return "Worker finished without a report."
        }
    }
}

/// Reports a view's intrinsic height inside a container (header, composer, or scroll-view content).
private struct PCodeHeightReader: ViewModifier {
    @Binding var height: CGFloat

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { new in
            if abs(new - height) > 0.5 { height = new }
        }
    }
}

struct PCodeAgentOverviewReport: View {
    /// Past this a report fills any card, so it stays lazy instead of eager-laying-out to measure.
    private static let measuredLimit = 24_000
    private static let largeReportHeight: CGFloat = 10_000

    let agent: PCodeInspectorAgentItem
    let agentsStore: PCodeInspectorAgentsStore
    let actions: PCodeInspectorActions
    let theme: PCodeTranscriptTheme
    let sessionDirectory: String?

    var embedded = false
    var onContentHeightChange: ((CGFloat) -> Void)? = nil
    @ObservedObject private var typography = PCodeTypography.shared
    @State private var loadedBody: String?
    @State private var unavailable = false

    var body: some View {
        let spill = PCodeAgentReportResolver.parseSpill(agent.reportMarkdown)
        let markdown = loadedBody ?? spill?.previewBody ?? PCodeAgentReportResolver.stripWorkerHeader(agent.reportMarkdown)
        let wantsMeasure = !embedded && onContentHeightChange != nil
        let isLong = markdown.utf8.count > Self.measuredLimit
        Group {
            if wantsMeasure && !isLong {
                ScrollView(.vertical) {
                    reportStack(markdown: markdown, embedInScrollView: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            onContentHeightChange?(height)
                        }
                }
                .background(Color(nsColor: theme.background))
            } else {
                reportStack(markdown: markdown, embedInScrollView: !embedded)
                    .onAppear {
                        if wantsMeasure && isLong { onContentHeightChange?(Self.largeReportHeight) }
                    }
                    .onChange(of: isLong) { _, long in
                        if wantsMeasure && long { onContentHeightChange?(Self.largeReportHeight) }
                    }
            }
        }
        .task(id: spill?.handle) {
            loadedBody = nil
            unavailable = false
            guard let handle = spill?.handle else { return }
            let report = await Task.detached(priority: .userInitiated) {
                PCodeAgentReportResolver.loadSpilledReportWithMetadata(handle: handle)
            }.value
            guard !Task.isCancelled else { return }
            loadedBody = report?.body
            unavailable = report == nil
            if let metadata = report?.metadata {
                agentsStore.applySpilledMetadata(callID: agent.id, metadata: metadata)
            }
        }
    }

    private func reportStack(markdown: String, embedInScrollView: Bool) -> some View {
        VStack(spacing: 0) {
            if unavailable {
                Text("Full report unavailable. Showing preview.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
            }
            PCodeMarkdownReaderView(
                markdown: markdown,
                typography: PCodeInspectorActivityView.reportTypography(typography.snapshot),
                surfaceBackground: Color(nsColor: theme.background), foregroundColor: theme.foreground,
                isDark: theme.isDark, embedInScrollView: embedInScrollView,
                contentPadding: EdgeInsets(top: 8, leading: 12, bottom: 10, trailing: 12),
                emptyMessage: "No report text",
                onCopyCode: { actions.copyToClipboard($0) },
                onOpenFileLink: { actions.openSource($0, $1, $2) },
                pathBaseDirectories: sessionDirectory.map { [$0] } ?? [])
        }
    }
}

struct PCodeAgentOverviewComposer: View {
    let agent: PCodeInspectorAgentItem
    let actions: PCodeInspectorActions
    @ObservedObject var steering: PCodeAgentOverviewSteering
    var showQuestion = true
    @FocusState private var editing: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let answering = PCodeSessionAgents.isWaiting(agent)
        let prompt = answering ? "Answer worker…" : "Message worker…"
        let direct = PCodeAgentOverviewSteering.directID(agent, actions: actions) != nil
        let label = direct ? (answering ? "Send answer" : "Send message") : "Prefill in main composer"
        VStack(alignment: .leading, spacing: 8) {
            if showQuestion, let question = agent.pendingQuestion, !question.isEmpty {
                // Keep the question with its answer field. Long questions scroll without
                // forcing the transcript or reply button below the bottom of the card.
                let text = Text(question).font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                text.lineLimit(4).hidden()
                    .overlay {
                        ScrollView { text.textSelection(.enabled) }
                            .scrollBounceBehavior(.basedOnSize)
                    }
                    .padding(.horizontal, 4).padding(.top, 2)
            }
            if let error = steering.error {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(2).help(error)
            }
            HStack(spacing: 6) {
                TextField("", text: $steering.draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($editing)
                    .overlay(alignment: .leading) {
                        if steering.draft.isEmpty {
                            Text(prompt).font(.system(size: 12)).foregroundStyle(.secondary)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel(prompt)
                    .disabled(steering.busy)
                    .onSubmit { steering.submit(agent, actions: actions) }
                if steering.busy {
                    ProgressView().controlSize(.mini).frame(width: 21, height: 21)
                } else {
                    Button { steering.submit(agent, actions: actions) } label: {
                        Image(systemName: direct ? "arrow.up.circle.fill" : "arrow.turn.up.left.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(steering.canSubmit ? Color.accentColor : Color.secondary.opacity(0.45))
                            .frame(width: 21, height: 21)
                    }
                    .buttonStyle(.plain)
                    .disabled(!steering.canSubmit)
                    .accessibilityLabel(label)
                    .help(label)
                }
            }
            .padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 4)
            .background(Color.primary.opacity(0.055), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(editing ? 0.85 : 0)).allowsHitTesting(false))
        }
        .padding(8)
        .background(answering ? Color.orange.opacity(0.08) : .clear,
                    in: UnevenRoundedRectangle(bottomLeadingRadius: 11, bottomTrailingRadius: 11))
        .onChange(of: enabled) { _, enabled in if !enabled { editing = false } }
    }
}

@MainActor
final class PCodeAgentOverviewSteering: ObservableObject {
    @Published var draft = ""
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    private var body: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canSubmit: Bool { !busy && !body.isEmpty }

    static func directID(_ agent: PCodeInspectorAgentItem, actions: PCodeInspectorActions) -> String? {
        // Nested workers live in their parent's hub, not the top-level RPC registry.
        guard actions.manageWorker != nil,
              let id = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, !id.contains(".") else { return nil }
        return id
    }

    func submit(_ agent: PCodeInspectorAgentItem, actions: PCodeInspectorActions) {
        guard agent.isActive, canSubmit else { return }
        let message = body
        error = nil
        guard let id = Self.directID(agent, actions: actions), let manage = actions.manageWorker else {
            let prompt = PCodeSessionAgents.isWaiting(agent)
                ? PCodeInspectorActivityView.answerActionPrompt(for: agent, body: message)
                : PCodeInspectorActivityView.messageActionPrompt(for: agent, body: message)
            actions.prefillWorkerAction(prompt)
            draft = ""
            return
        }
        busy = true
        manage(PCodeSessionAgents.isWaiting(agent) ? "answer" : "message", id, message) { [weak self] result in
            guard let self else { return }
            busy = false
            switch result {
            case .success: if body == message { draft = "" }
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }
}
