import AppKit
import SwiftUI

/// The grid owns identity and sizing. Focusing a card only changes its frame, so its
/// scroll position, transcript subscription and draft can all stay in place.
struct PCodeAgentOverviewCard: View {
    let agent: PCodeInspectorAgentItem
    let agentsStore: PCodeInspectorAgentsStore
    let actions: PCodeInspectorActions
    let focused: Bool
    let canFocus: Bool
    let theme: PCodeTranscriptTheme
    let sessionDirectory: String?
    let toggleFocus: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var showActivity = false

    private typealias Activity = PCodeInspectorActivityView
    private var title: String {
        let purpose = Activity.cleanAgentTitle(for: agent)
        return purpose.prefix(1).uppercased() + purpose.dropFirst()
    }
    private var hasActivity: Bool { agent.hasLiveOutput || !agent.nestedCalls.isEmpty }
    private var hasReport: Bool { !agent.isActive && !agent.reportMarkdown.isEmpty }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        VStack(spacing: 0) {
            header
            Divider().opacity(0.55)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            if agent.isActive {
                PCodeAgentOverviewComposer(agent: agent, actions: actions, steering: agentsStore.overview.input(for: agent.id))
            }
        }
        .padding(.bottom, agent.isActive ? 0 : 7)
        // Round the surface, not the embedded AppKit views: a SwiftUI shape mask can
        // obscure the native transcript and Markdown reader when nested in a scroll view.
        .background(shape.fill(Color(nsColor: theme.background))
            .shadow(color: .black.opacity(scheme == .dark ? 0.14 : 0.05), radius: 2, y: 1))
        .overlay(shape.strokeBorder(PCodeSessionAgents.isWaiting(agent)
            ? Color.orange.opacity(0.58) : Color.primary.opacity(scheme == .dark ? 0.13 : 0.10))
            .allowsHitTesting(false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-overview-\(agent.id)")
    }

    private var header: some View {
        let model = PCodeAgentModelPresentation.parse(agent.model)
        let tint = (model?.palette ?? .neutral).tint(isDark: scheme == .dark)
        return HStack(spacing: 3) {
            Image(nsImage: PCodeDelegateModelBadgeView.providerIcon(model) ?? NSImage())
                .renderingMode(.template)
                .resizable().scaledToFit().frame(width: 16, height: 16)
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
                .padding(.trailing, 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .help(agent.taskPrompt.isEmpty ? title : agent.taskPrompt)
                HStack(spacing: 5) {
                    statusIcon
                        .accessibilityHidden(true)
                    Text(Activity.statusLabel(for: agent.status))
                        .fixedSize()
                    if !metadata.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            Text("·  " + metadata).fixedSize()
                            Text("·  " + compactMetadata)
                        }
                        .help([agent.model, agent.workerID].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                .foregroundStyle(.secondary)
                .font(.system(size: 11))
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { if canFocus || focused { toggleFocus() } }
            .accessibilityElement(children: .combine)

            if hasReport && hasActivity {
                PCodeInspectorIconButton(systemImage: showActivity ? "doc.text" : "list.bullet",
                                         label: showActivity ? "Show report" : "Show activity") {
                    showActivity.toggle()
                }
            }
            if canFocus || focused {
                PCodeInspectorIconButton(systemImage: focused ? "square.grid.2x2" : "viewfinder",
                                         label: focused ? "Show all workers" : "Focus worker", action: toggleFocus)
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 9)
        .background(Color.primary.opacity(0.018), in: UnevenRoundedRectangle(topLeadingRadius: 13, topTrailingRadius: 13))
    }

    private var compactMetadata: String {
        agent.model.map(PCodeWorkerIdentity.shortName) ?? agent.workerID ?? metadata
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
        case .waiting: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        case .cancelled: Image(systemName: "slash.circle")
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
                        .padding(12)
                }
                .frame(maxHeight: hasActivity || hasReport ? 78 : .infinity)
                .background(Color.red.opacity(0.08))
            }
            if hasReport && !showActivity {
                PCodeAgentOverviewReport(agent: agent, agentsStore: agentsStore, actions: actions,
                                         theme: theme, sessionDirectory: sessionDirectory)
            } else if hasActivity {
                // The same native scroll host as PCodeFittedEventTranscript. The card,
                // unlike an inspector row, already has a bounded viewport to fill.
                PCodeEventTranscriptView(
                    feed: agentsStore.streamFeed(for: agent.id), theme: theme,
                    typographyTransform: Activity.reportTypography,
                    onInspectFile: { actions.openSource($0, $1, $2) })
            } else if notice?.isEmpty != false {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(initialMessage).foregroundStyle(.secondary)
                        if agent.isActive && !agent.taskPrompt.isEmpty && agent.taskPrompt != title {
                            Text(agent.taskPrompt).textSelection(.enabled)
                        }
                    }
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(13)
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

struct PCodeAgentOverviewReport: View {
    let agent: PCodeInspectorAgentItem
    let agentsStore: PCodeInspectorAgentsStore
    let actions: PCodeInspectorActions
    let theme: PCodeTranscriptTheme
    let sessionDirectory: String?

    var embedded = false
    @ObservedObject private var typography = PCodeTypography.shared
    @State private var loadedBody: String?
    @State private var unavailable = false

    var body: some View {
        let spill = PCodeAgentReportResolver.parseSpill(agent.reportMarkdown)
        let markdown = loadedBody ?? spill?.previewBody ?? PCodeAgentReportResolver.stripWorkerHeader(agent.reportMarkdown)
        VStack(spacing: 0) {
            if unavailable {
                Text("Full report unavailable. Showing preview.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
            }
            PCodeMarkdownReaderView(
                markdown: markdown,
                typography: PCodeInspectorActivityView.reportTypography(typography.snapshot),
                surfaceBackground: Color(nsColor: theme.background), foregroundColor: theme.foreground,
                isDark: theme.isDark, embedInScrollView: !embedded,
                contentPadding: EdgeInsets(top: 10, leading: 13, bottom: 12, trailing: 13),
                emptyMessage: "No report text",
                onCopyCode: { actions.copyToClipboard($0) },
                onOpenFileLink: { actions.openSource($0, $1, $2) },
                pathBaseDirectories: sessionDirectory.map { [$0] } ?? [])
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
        .padding(9)
        .background(answering ? Color.orange.opacity(0.08) : .clear,
                    in: UnevenRoundedRectangle(bottomLeadingRadius: 13, bottomTrailingRadius: 13))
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
