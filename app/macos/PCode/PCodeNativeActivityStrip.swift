import AppKit
import Combine
import SwiftUI

/// Quiet, frameless live-activity row above the native composer card. Its height is always
/// reserved; it holds turn activity on the left and stable trailing pills (plan progress and
/// MCP status) anchored to the right so spinner and elapsed-clock updates never shift them.
struct PCodeNativeActivityStrip: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.pcodeWorkspace) private var workspace
    let draftProject: PCodeDraftProjectControls?
    let sessionID: String?
    let status: PCodeComposerStatus
    let startedAt: Date?
    var tasks: [PCodePlanItem] = []
    var mcp: PCodeMCPState = PCodeMCPState()
    @Binding var mcpPopoverShown: Bool
    @Binding var planPopoverShown: Bool
    /// The plan's checklist is showing, as the card or the popover.
    var planShown = false
    var interactive: Bool = true
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject var btwDrawer: PCodeDrawer
    @ObservedObject var commandsStore: PCodeInspectorCommandsStore
    var agentsStore: PCodeInspectorAgentsStore? = nil
    /// Whether the transcript shows thinking, for the trailing toggle.
    let showsThinking: Bool
    /// Whether to show the trailing Thinking toggle; defaults to `interactive`, hidden
    /// over Peek's result, which shows no thinking.
    var showsThinkingToggle: Bool? = nil
    /// Whether Activity's top Active Agents strip is mounted for this pane.
    var activeAgentsStripEnabled = false
    let colorScheme: ColorScheme
    /// Shows a compact Stop button when the main composer card is tucked away during a busy turn.
    var showsCompactStop = false
    /// Shows or hides the plan's checklist; nil where the strip is only a picture.
    var onTogglePlan: (() -> Void)? = nil
    /// Jumps to a waiting worker's stream in Activity when clicked from the strip.
    var onOpenWaitingWorker: ((String) -> Void)? = nil
    /// Opens a background job in the Session Inspector's Activity tab.
    var onOpenJobsPill: (() -> Void)? = nil

    private var stripColorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    /// Always offered in interactive panes so `/btw` is discoverable; a static picture
    /// shows it only when there is side activity to report.
    private var showsBtwPill: Bool {
        !session.isConductor
            && (interactive || status.btwRunning > 0 || status.btwReady > 0
                || session.btwThreadCount > 0 || btwDrawer.isOpen)
    }

    private var showsJobsPill: Bool {
        status.jobs > 0 || !commandsStore.postTurnFailedJobIDs.isEmpty
    }

    private var activityBadges: [String] {
        var items: [String] = []
        if status.steeringPending > 0 { items.append("\(status.steeringPending) steering") }
        if status.queued > 0 { items.append("\(status.queued) queued") }
        return items
    }

    var body: some View {
        HStack(spacing: 8) {
            if status.busy || status.starting {
                let colors = PCodeGyroSpinner.paletteColors(for: ghostty.config)
                HStack(spacing: 6) {
                    PCodeStripActivityIndicator(
                        phase: status.phase,
                        primary: colors.primary,
                        secondary: colors.secondary,
                        isLight: stripColorScheme == .light,
                        phaseStabilized: true
                    )
                    if let startedAt {
                        PCodeAppKitElapsedLabel(
                            startedAt: startedAt,
                            minWidth: 0,
                            alignment: .left,
                            isLightOverride: stripColorScheme == .light
                        ) { elapsed in
                            guard elapsed >= 1 else { return nil }
                            return PCodeElapsedLabelStyle(
                                text: PCodeComposerStatus.formatElapsed(elapsed),
                                fontSize: 11,
                                weight: .regular,
                                color: .secondaryLabelColor,
                                alpha: 0.75
                            )
                        }
                        .fixedSize()
                    }
                }
                .layoutPriority(1)
            } else if let draftProject {
                draftProject
            } else if let workspace, let sessionID {
                PCodeSessionIdleLabel(workspace: workspace, sessionID: sessionID,
                                      idle: session.state.stripIdle, frozen: session.hasDraft)
            } else {
                // Idle, the row says what the session is, or what a new one can do.
                PCodeStripIdleLabel(idle: session.state.stripIdle, frozen: session.hasDraft)
            }

            if status.busy, let agentsStore {
                PCodeActivityStripDetailView(
                    busy: status.busy,
                    phase: status.phase,
                    hostPhase: session.state.phase,
                    target: session.state.phaseTarget,
                    workerActivity: session.workerActivity,
                    leadModel: session.state.model,
                    activeAgentsStripEnabled: activeAgentsStripEnabled,
                    agentsStore: agentsStore,
                    isDark: stripColorScheme == .dark,
                    onOpenWaitingWorker: onOpenWaitingWorker)
            } else if status.busy, let first = session.workerActivity.first {
                let workers = session.workerActivity
                let summary = PCodeWorkerActivity.label(workers, lead: session.state.model)
                let palette = PCodeAgentModelPresentation.parse(first.identity.model)?.palette
                Text(summary)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette?.tint(isDark: stripColorScheme == .dark) ?? Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(workers.map { $0.identity.help }.joined(separator: "\n\n"))
                    .accessibilityLabel("Delegating: \(summary)")
            }

            if !status.cacheNote.isEmpty {
                Text(status.cacheNote)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.orange.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if !activityBadges.isEmpty || showsJobsPill || !tasks.isEmpty || mcp.shouldShowIndicator {
                HStack(spacing: 6) {
                    ForEach(Array(activityBadges.enumerated()), id: \.offset) { _, badge in
                        Text(badge)
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
                    }

                    if showsJobsPill {
                        PCodeJobsStripPill(
                            runningCount: status.jobs,
                            failedCount: commandsStore.postTurnFailedJobIDs.count
                        ) {
                            onOpenJobsPill?()
                        }
                        .allowsHitTesting(interactive && onOpenJobsPill != nil)
                    }

                    if !tasks.isEmpty {
                        PCodeTaskStripSummary(items: tasks, isOpen: planShown, onToggle: onTogglePlan)
                            .allowsHitTesting(onTogglePlan != nil)
                            .floatingCard(isPresented: $planPopoverShown, alignment: .trailing) {
                                PCodePlanPopover(
                                    session: session,
                                    onClose: { planPopoverShown = false })
                            }
                    }

                    if mcp.shouldShowIndicator {
                        PCodeMCPStripPill(
                            mcp: mcp,
                            interactive: interactive,
                            popoverShown: $mcpPopoverShown,
                            session: session,
                            colorScheme: colorScheme)
                            .layoutPriority(0.8)
                    }
                }
                .layoutPriority(0.5)
            }

            // Left of Thinking so its changing width grows into free space instead of
            // shifting the Thinking toggle pinned at the trailing edge.
            if showsBtwPill {
                PCodeBtwStripPill(
                    running: status.btwRunning,
                    ready: status.btwReady,
                    threadCount: session.btwThreadCount,
                    isOpen: btwDrawer.isOpen
                ) {
                    session.toggleBtw()
                }
                .allowsHitTesting(interactive)
                .layoutPriority(0.85)
            }

            if showsThinkingToggle ?? interactive {
                PCodeThinkingToggle(shown: showsThinking) { session.toggleThinking() }
                    .layoutPriority(0.9)
            }

            if showsCompactStop {
                Button { session.cancel() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 7.5, weight: .bold))
                        Text("Stop")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.red)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(Color.red.opacity(stripColorScheme == .dark ? 0.20 : 0.13)))
                    .overlay(Capsule(style: .continuous).strokeBorder(Color.red.opacity(0.45), lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Stop turn")
                .accessibilityLabel("Stop")
                .layoutPriority(1)
            }
        }
        .frame(height: PCodeDock.statusStripHeight)
        .environment(\.colorScheme, stripColorScheme)
    }
}

/// Observes the worker store locally so its changes do not re-render the rest of the
/// composer tray.
private struct PCodeActivityStripDetailView: View {
    let busy: Bool
    let phase: String
    let hostPhase: String
    let target: String
    let workerActivity: [PCodeWorkerActivity]
    let leadModel: String
    let activeAgentsStripEnabled: Bool
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    let isDark: Bool
    let onOpenWaitingWorker: ((String) -> Void)?

    var body: some View {
        let waitingWorkers = agentsStore.agents.filter {
            $0.isActive && !($0.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        let stripVisible = activeAgentsStripEnabled
            && PCodeActiveAgents.hasEntries(
                agents: agentsStore.agents,
                currentTurnIndex: agentsStore.currentTurnIndex)

        if let detail = PCodeActivityStripDetail.detail(
            busy: busy,
            phase: phase,
            hostPhase: hostPhase,
            target: target,
            workerQuestions: waitingWorkers.count
        ) {
            switch detail {
            case .target(let target):
                Text(target)
                    .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(.secondary.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(target)
            case .workerQuestions:
                let label = HStack(spacing: 4) {
                    Image(systemName: "questionmark.bubble.fill")
                        .font(.system(size: 9.5))
                    Text(detail.text)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule(style: .continuous).fill(Color.orange.opacity(isDark ? 0.18 : 0.12)))
                .contentShape(Capsule())

                if let targetID = waitingWorkers.first?.id, let onOpenWaitingWorker {
                    Button {
                        onOpenWaitingWorker(targetID)
                    } label: {
                        label
                    }
                    .buttonStyle(.plain)
                    .help("Jump to the worker waiting for your answer")
                } else {
                    label
                }
            }
        }

        if PCodeActivityStripDetail.showsWorkerSummary(
            busy: busy,
            hasWorkerActivity: !workerActivity.isEmpty,
            activeAgentsStripVisible: stripVisible
        ), let first = workerActivity.first {
            let summary = PCodeWorkerActivity.label(workerActivity, lead: leadModel)
            let palette = PCodeAgentModelPresentation.parse(first.identity.model)?.palette
            Text(summary)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette?.tint(isDark: isDark) ?? Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(workerActivity.map { $0.identity.help }.joined(separator: "\n\n"))
                .accessibilityLabel("Delegating: \(summary)")
        }
    }
}

/// Attention can clear without a host update. Observe the workspace only in the idle label.
private struct PCodeSessionIdleLabel: View {
    @ObservedObject var workspace: PCodeWorkspace
    let sessionID: String
    let idle: PCodeStripIdle
    let frozen: Bool

    var body: some View {
        PCodeStripIdleLabel(idle: idle, frozen: frozen, attention: workspace.attention(for: sessionID))
    }
}

/// The activity strip's left side while no turn runs: the last turn's outcome and the
/// session's name, or a new session's capability tips, one at a time.
struct PCodeStripIdleLabel: View {
    let idle: PCodeStripIdle
    /// Unsent text holds the tip still, so it never changes under someone typing.
    let frozen: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Which tip shows; starts anywhere so sessions don't all open on the same one.
    @State private var step = Int.random(in: 0..<1024)

    static let tipInterval: Duration = .seconds(10)

    static func tipText(_ tip: String) -> AttributedString {
        var text = AttributedString()
        for part in PCodeStripIdle.tipParts(tip) {
            var piece = AttributedString(part.text)
            if part.isCode {
                piece.font = .system(size: 10.5, weight: .medium, design: .monospaced)
                piece.foregroundColor = .primary.opacity(0.72)
            }
            text += piece
        }
        return text
    }

    var attention: PCodeSessionAttention? = nil

    var badge: (symbol: String, tint: Color, label: String)? {
        if let attention, attention.isActionable {
            return (attention.symbolName, attention.tintColor, attention.label)
        }
        guard case .title(let outcome?, _) = idle else { return nil }
        return (outcome.symbol, Self.tint(outcome), outcome.label)
    }

    private var name: String {
        if case .title(_, let name) = idle { return name }
        return ""
    }

    var accessibilityText: String {
        [badge?.label, name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    var body: some View {
        if badge != nil || !name.isEmpty {
            HStack(spacing: 5) {
                if let badge {
                    Image(systemName: badge.symbol)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(badge.tint)
                }
                Text(name.isEmpty ? (badge?.label ?? "") : name)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.secondary.opacity(0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
        } else if case .tips(let tips) = idle {
            let tip = tips.isEmpty ? "" : tips[step % tips.count]
            HStack(spacing: 5) {
                Image(systemName: "sparkle")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                ZStack(alignment: .leading) {
                    Text(Self.tipText(tip))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .id(tip)
                        .transition(.opacity)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Tip: " + tip.replacingOccurrences(of: "`", with: ""))
            .task(id: frozen) {
                guard !frozen else { return }
                while true {
                    try? await Task.sleep(for: Self.tipInterval)
                    if Task.isCancelled { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) { step += 1 }
                }
            }
        }
    }

    private static func tint(_ outcome: PCodeStripIdle.Outcome) -> Color {
        switch outcome {
        case .done: return .green.opacity(0.8)
        case .cancelled, .interrupted: return .secondary.opacity(0.8)
        case .failed: return .red.opacity(0.85)
        }
    }
}

/// Jobs pill on the activity strip: shows running background jobs, and surfaces any
/// background job that exited non-zero or failed after the turn ended.
struct PCodeJobsStripPill: View {
    let runningCount: Int
    let failedCount: Int
    let action: () -> Void

    @State private var hovered = false

    static func label(runningCount: Int, failedCount: Int) -> String {
        if runningCount > 0 && failedCount > 0 {
            let jobs = runningCount == 1 ? "job" : "jobs"
            return "\(runningCount) \(jobs) · \(failedCount) failed"
        }
        if failedCount > 0 {
            let jobs = failedCount == 1 ? "job" : "jobs"
            return "\(failedCount) \(jobs) failed"
        }
        let jobs = runningCount == 1 ? "job" : "jobs"
        return "\(runningCount) \(jobs)"
    }

    var body: some View {
        let isError = failedCount > 0
        Button(action: action) {
            HStack(spacing: 3.5) {
                if isError {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                Text(Self.label(runningCount: runningCount, failedCount: failedCount))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isError ? Color.red.opacity(0.92) : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(isError
                        ? Color.red.opacity(hovered ? 0.20 : 0.13)
                        : Color.primary.opacity(hovered ? 0.10 : 0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(isError ? "Show failed background job in Activity" : "Show background jobs in Activity")
    }
}

/// Show/hide thinking pill on the trailing edge of the status strip above the composer.
struct PCodeThinkingToggle: View {
    let shown: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: shown ? "eye" : "eye.slash")
                    .font(.system(size: 9.5, weight: .semibold))
                Text("Thinking")
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(.secondary.opacity(shown ? 0.85 : 0.62))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.08 : 0)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(shown ? "Hide thinking (/show-thinking)" : "Show thinking (/show-thinking)")
        .accessibilityLabel(shown ? "Hide thinking" : "Show thinking")
    }
}

/// Compact MCP indicator pill anchored on the trailing edge of the status strip above the
/// composer. Shows live server count or connecting/alert state without printing into the
/// transcript, and opens `PCodeMCPPopover` on click.
private struct PCodeMCPStripPill: View {
    let mcp: PCodeMCPState
    let interactive: Bool
    @Binding var popoverShown: Bool
    let session: PCodeComposerSession
    let colorScheme: ColorScheme

    @State private var hovered = false

    private var accentTint: Color? {
        switch mcp.tone {
        case .error: return .red
        case .warning: return .orange
        case .inactive, .connecting, .active: return nil
        }
    }

    private var fillColor: Color {
        if let accentTint {
            return accentTint.opacity(hovered ? 0.18 : 0.12)
        }
        return Color.primary.opacity(hovered ? 0.08 : 0)
    }

    private var textColor: Color {
        if let accentTint { return accentTint.opacity(0.95) }
        return mcp.tone == .inactive ? .secondary.opacity(0.82) : .secondary
    }

    @ViewBuilder
    private var indicatorDot: some View {
        if mcp.busy {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.55)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)
        } else {
            switch mcp.tone {
            case .active:
                Circle()
                    .fill(Color.green.opacity(0.85))
                    .frame(width: 5.5, height: 5.5)
            case .warning:
                Circle()
                    .fill(Color.orange.opacity(0.92))
                    .frame(width: 5.5, height: 5.5)
            case .error:
                Circle()
                    .fill(Color.red.opacity(0.9))
                    .frame(width: 5.5, height: 5.5)
            case .connecting:
                Circle()
                    .fill(Color.accentColor.opacity(0.85))
                    .frame(width: 5.5, height: 5.5)
            case .inactive:
                Circle()
                    .strokeBorder(Color.secondary.opacity(0.55), lineWidth: 1)
                    .frame(width: 5.5, height: 5.5)
            }
        }
    }

    private var pillLabel: some View {
        HStack(spacing: 5) {
            indicatorDot
            Text(mcp.pillLabel)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 1.5)
        .background(Capsule(style: .continuous).fill(fillColor))
        .overlay(
            Capsule(style: .continuous)
                .stroke(accentTint?.opacity(0.32) ?? .clear, lineWidth: 0.5))
        .contentShape(Capsule())
    }

    var body: some View {
        if interactive {
            Button { popoverShown.toggle() } label: { pillLabel }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help(mcp.tooltipText)
                .accessibilityLabel(mcp.accessibilityLabel)
                .accessibilityHint("Shows MCP servers and per-session controls")
                .floatingCard(isPresented: $popoverShown) {
                    PCodeMCPPopover(session: session)
                }
        } else {
            pillLabel
                .help(mcp.tooltipText)
                .accessibilityLabel(mcp.accessibilityLabel)
        }
    }
}

/// Popover anchored to the status strip's plan meter: the checklist, in a pane too narrow
/// for the plan card. It observes the session so the steps keep up while it is open.
private struct PCodePlanPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @ObservedObject private var shortcuts = PCodeShortcutStore.shared
    let onClose: () -> Void

    var body: some View {
        PCodePlanListPanel(
            items: session.state.plan,
            maxListHeight: 11 * PCodePlanProgress.sectionRowHeight)
            .environment(\.pcodePlanTurnRunning, session.state.hasActiveTurn)
            .frame(width: PCodePlanCardLayout.popoverWidth)
            .padding(.vertical, 2)
            .background {
                Button("") { onClose() }
                    .pcodeShortcut(.togglePlan, store: shortcuts)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

/// Popover anchored to the status strip's MCP pill: live per-session server toggles,
/// sign-in/error actions, default-on preferences, and quick access to `mcp.json`.
private struct PCodeMCPPopover: View {
    @ObservedObject var session: PCodeComposerSession
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var mcp: PCodeMCPState { session.mcpState }
    private var isConnected: Bool { session.connection == .attached }
    private var canControlSession: Bool { isConnected && mcp.available && !mcp.busy }

    private var headerIconColor: Color {
        switch mcp.tone {
        case .active: return .green
        case .warning: return .orange
        case .error: return .red
        case .connecting: return .accentColor
        case .inactive: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PCodeCardHeader(icon: "puzzlepiece.extension", iconColor: headerIconColor, title: "MCP Servers") {
                if mcp.busy {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                        if !mcp.enablingDefaults {
                            Button("Cancel") { session.cancelMCP() }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(!isConnected)
                        }
                    }
                } else {
                    PCodeCardBadge(
                        text: mcp.enabledCount > 0 ? "\(mcp.enabledCount) active" : "None active",
                        tint: mcp.enabledCount > 0 ? .green : nil)
                }
            }

            if !mcp.configError.isEmpty {
                Text(mcp.configError)
                    .cardFont(.body)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if mcp.busy, !mcp.status.isEmpty {
                Text(mcp.status)
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !mcp.servers.isEmpty {
                PCodeCardDivider()

                Group {
                    if mcp.servers.count > 6 {
                        ScrollView {
                            serverList
                        }
                        .frame(maxHeight: 260)
                    } else {
                        serverList
                    }
                }
            }

            PCodeCardDivider()

            HStack(spacing: 8) {
                if mcp.locked {
                    Text("MCP disabled by remote profile")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                } else if !mcp.available {
                    Text("Requires a live model")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                } else if !isConnected {
                    Text("Reconnecting to session…")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                } else if mcp.hasOffConfiguredServers {
                    Button("Enable All") { session.enableAllMCP() }
                        .buttonStyle(.plain)
                        .cardFont(.body, weight: .medium)
                        .foregroundStyle(cardStyle?.palette.accent.color ?? Color.accentColor)
                        .disabled(mcp.busy)
                } else if session.composerStatus.busy {
                    Text("Changes apply on next model request")
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if !mcp.configPath.isEmpty {
                    Button("Open mcp.json") { openConfig(mcp.configPath) }
                        .buttonStyle(.plain)
                        .cardFont(.body)
                        .foregroundStyle(.secondary)
                        .help(mcp.configPath)
                }
            }
        }
        .padding(12)
        .frame(width: 330)
    }

    private var serverList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(mcp.servers) { server in
                serverRow(server)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func serverRow(_ server: PCodeMCPServerState) -> some View {
        HStack(alignment: .top, spacing: 8) {
            serverDot(server)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(server.name)
                        .cardFont(.body, weight: .medium)
                        .foregroundStyle(server.enabled || server.hasIssue ? .primary : .secondary)
                        .lineLimit(1)
                    if server.defaultOn {
                        Text(server.defaultSource == "profile" ? "profile default" : "default")
                            .cardFont(.caption, weight: .medium)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(Capsule(style: .continuous).fill(.primary.opacity(0.08)))
                    }
                    if server.oauth {
                        Text("OAuth")
                            .cardFont(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                if server.hasError {
                    Text(server.error)
                        .cardFont(.detail)
                        .foregroundStyle(server.enabled ? Color.orange : Color.red)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(server.error)
                } else if server.needsSignIn {
                    Text("Needs browser sign-in")
                        .cardFont(.detail)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if !server.subtitle.isEmpty {
                    Text(server.subtitle)
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                if server.enabling {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 28, height: 18)
                } else if server.needsSignIn {
                    Button("Sign In") {
                        session.setMCPEnabled(server.name, enabled: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!canControlSession)
                } else if !server.enabled && server.hasError {
                    Button("Retry") {
                        session.setMCPEnabled(server.name, enabled: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(!canControlSession)
                } else {
                    Toggle("", isOn: Binding(
                        get: { server.enabled },
                        set: { session.setMCPEnabled(server.name, enabled: $0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(!canControlSession)
                }

                let canToggleDefault = server.configured && mcp.canEditDefaults
                let canRetryConnection = server.configured && server.enabled && server.hasError
                let canLogout = server.oauth && mcp.canEditDefaults
                if canToggleDefault || canRetryConnection || canLogout {
                    Menu {
                        if canToggleDefault {
                            Button {
                                session.setMCPDefault(server.name, enabled: !server.defaultOn)
                            } label: {
                                Label(
                                    server.defaultOn ? "Don't start by default" : "Start on by default",
                                    systemImage: server.defaultOn ? "checkmark.circle.fill" : "circle")
                            }
                            .disabled(!isConnected)
                        }
                        if canRetryConnection {
                            Button("Retry connection") {
                                session.setMCPEnabled(server.name, enabled: true)
                            }
                            .disabled(!canControlSession)
                        }
                        if canLogout {
                            if canToggleDefault || canRetryConnection {
                                Divider()
                            }
                            Button("Sign Out & Disable", role: .destructive) {
                                session.logoutMCP(server.name)
                            }
                            .disabled(!canControlSession)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .cardFont(.detail, weight: .medium)
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Server options")
                }
            }
        }
    }

    @ViewBuilder
    private func serverDot(_ server: PCodeMCPServerState) -> some View {
        if server.enabling {
            Circle()
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: 6, height: 6)
        } else if server.enabled {
            Circle()
                .fill(server.hasError ? Color.orange.opacity(0.92) : Color.green.opacity(0.85))
                .frame(width: 6, height: 6)
        } else if server.hasError {
            Circle()
                .fill(Color.red.opacity(0.9))
                .frame(width: 6, height: 6)
        } else if server.needsSignIn {
            Circle()
                .fill(Color.orange.opacity(0.92))
                .frame(width: 6, height: 6)
        } else {
            Circle()
                .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1)
                .frame(width: 6, height: 6)
        }
    }

    private func openConfig(_ rawPath: String) {
        let url = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }
}
