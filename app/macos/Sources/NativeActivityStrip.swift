import AppKit
import Combine
import SwiftUI

/// Pane-local controls remain available even when the transcript tail is off screen.
struct NativeActivityStrip: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let pane: SessionPane
    let hasTitleControls: Bool
    /// The title bar has the Side button, so this row doesn't.
    var sideInTitleBar = false
    let status: ComposerStatus
    var tasks: [PlanItem] = []
    var mcp: MCPState = MCPState()
    @Binding var mcpPopoverShown: Bool
    /// The plan's checklist is showing, in the drawer or the inspector.
    var planShown = false
    var interactive: Bool = true
    @ObservedObject var session: ComposerSession
    @ObservedObject var btwDrawer: Drawer
    @ObservedObject var commandsStore: InspectorCommandsStore
    var agentsStore: InspectorAgentsStore? = nil
    /// Whether the transcript shows thinking, for the trailing toggle.
    let showsThinking: Bool
    /// Whether to show the trailing Thinking toggle; defaults to `interactive`, hidden
    /// over Peek's result, which shows no thinking, and in Conductor's panel, which keeps
    /// to the main composer's controls.
    var showsThinkingToggle: Bool? = nil
    /// The composer already presents the team in its switcher.
    var activeAgentsStripEnabled = false
    var viewingWorker = false
    let colorScheme: ColorScheme
    /// Keep Stop independent of the draft, including during dictation.
    var showsCompactStop = false
    /// Shows or hides the plan's checklist; nil where the strip is only a picture.
    var onTogglePlan: (() -> Void)? = nil
    /// Jumps to a waiting worker's stream in Activity when clicked from the strip.
    var onOpenWaitingWorker: ((String) -> Void)? = nil
    /// Opens a background job in the Session Inspector's Activity tab.
    var onOpenJobsPill: (() -> Void)? = nil
    /// Context window usage (`42k/200k`) when the composer shows it on this row; empty otherwise.
    var context = ""
    var contextPopoverShown: Binding<Bool> = .constant(false)
    var controlScale: CGFloat = 1
    /// The transcript has scrolled away from its end (`TranscriptLatestReader`).
    var showsLatest = false
    /// The MCP card was opened from the overflow menu, so it stays anchored there.
    @State private var mcpOpenedFromMenu = false
    /// The same for the context card.
    @State private var contextOpenedFromMenu = false
    @Environment(\.pcodeStripDensity) private var density

    private var stripColorScheme: ColorScheme {
        NSColor(surfaceColors.background).isLightColor ? .light : .dark
    }

    /// Always offered in interactive panes so `/btw` is discoverable; a static picture
    /// shows it only when there is side activity to report.
    private var showsBtwPill: Bool {
        !session.isConductor && !sideInTitleBar
            && (interactive || status.btwRunning > 0 || status.btwReady > 0
                || session.btwThreadCount > 0 || btwDrawer.isOpen)
    }

    /// Whether the strip offers MCP: not where the title bar has it, and in Conductor's
    /// panel (which keeps to the main composer's controls) only to flag a broken config.
    private var mcpOffered: Bool {
        MCPState.stripShowsIndicator(mcp, hasTitleControls: hasTitleControls, isConductor: session.isConductor)
    }

    private var mcpIndicatorShown: Bool {
        // An open card keeps its anchor, though a server's state may change under it.
        if mcpPopoverShown { return mcpOffered && !mcpOpenedFromMenu }
        return mcpOffered && density.showsMCP(needsAttention: mcp.tone == .error || mcp.tone == .warning)
    }

    private var sideShown: Bool {
        showsBtwPill && density.showsSide(active: status.btwRunning > 0 || status.btwReady > 0 || btwDrawer.isOpen)
    }

    private var offersThinking: Bool { showsThinkingToggle ?? interactive }

    private var hasJobs: Bool {
        status.jobs > 0 || !commandsStore.postTurnFailedJobIDs.isEmpty
    }

    private var showsJobsPill: Bool {
        hasJobs && density.showsJobs(failed: !commandsStore.postTurnFailedJobIDs.isEmpty)
    }

    private var contextShown: Bool {
        // As the MCP pill: an open card keeps its anchor while the row gets tighter.
        if contextPopoverShown.wrappedValue { return !context.isEmpty && !contextOpenedFromMenu }
        return !context.isEmpty && density.showsContext(fill: SessionMetadataDisplay.contextFillRatio(context))
    }

    private var pendingMessages: [String] {
        var items: [String] = []
        if status.steeringPending > 0 { items.append("\(status.steeringPending) steering") }
        if status.queued > 0 { items.append("\(status.queued) queued") }
        return items
    }

    /// Waiting messages as one count where the words don't fit.
    private var activityBadges: [String] {
        let pending = pendingMessages
        guard density.hasOverflow, !pending.isEmpty else { return pending }
        return ["+\(status.steeringPending + status.queued)"]
    }

    /// Whatever this density took off the row, so it stays one click away.
    @ViewBuilder
    private var overflowMenu: some View {
        let mcpHidden = mcpOffered && !mcpIndicatorShown
        let sideHidden = showsBtwPill && !sideShown
        let jobsHidden = hasJobs && !showsJobsPill
        let contextHidden = !context.isEmpty && !contextShown
        // The menu stays while the context card hangs from it, however wide the row gets.
        let anchorsContext = contextPopoverShown.wrappedValue && contextOpenedFromMenu
        if interactive, density.hasOverflow || mcpHidden || anchorsContext,
           mcpHidden || sideHidden || jobsHidden || contextHidden || offersThinking {
            Menu {
                if contextHidden {
                    Text(NativeSessionPaneContent.contextUsageHelp(context))
                    if session.state.contextLimit != nil {
                        Button("Context Limit…") {
                            contextOpenedFromMenu = true
                            contextPopoverShown.wrappedValue = true
                        }
                    }
                    Divider()
                }
                if jobsHidden {
                    // Peek has no Inspector to open them in, but still says they are running.
                    if let onOpenJobsPill {
                        Button("Background Jobs (\(status.jobs))", action: onOpenJobsPill)
                    } else {
                        Text(JobsStripPill.label(runningCount: status.jobs, failedCount: 0))
                    }
                }
                if mcpHidden {
                    Button("MCP Servers…") {
                        mcpOpenedFromMenu = true
                        mcpPopoverShown = true
                    }
                }
                if sideHidden { Button("Open Side Thread") { session.toggleBtw() } }
                if offersThinking {
                    Button(showsThinking ? "Hide Thinking" : "Show Thinking") { session.toggleThinking() }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("More session controls")
            .accessibilityLabel("More session controls")
            .floatingCard(isPresented: mcpHidden ? $mcpPopoverShown : .constant(false), alignment: .trailing) {
                MCPPopover(session: session)
            }
            .floatingCard(
                isPresented: contextHidden ? contextPopoverShown : .constant(false), alignment: .trailing
            ) {
                ContextLimitPopover(session: session)
            }
        }
    }

    var body: some View {
        HStack(spacing: density.showsLabels ? 8 : 6) {
            if showsLatest && !viewingWorker {
                TranscriptLatestButton(
                    pane: pane, isLive: session.isTurnRunning && !session.state.isOnlyMCPWork)
                    .layoutPriority(2)
            }
            if status.busy && session.state.isOnlyMCPWork {
                Text(status.phase).lineLimit(1).foregroundStyle(.secondary).help(status.phase)
                    .pcodeIdealWidth(atMost: density.textCap)
            } else if status.busy, let agentsStore {
                ActivityStripDetailView(
                    busy: status.busy,
                    workerActivity: session.workerActivity,
                    leadModel: session.state.model,
                    activeAgentsStripEnabled: activeAgentsStripEnabled,
                    agentsStore: agentsStore,
                    isDark: stripColorScheme == .dark,
                    onOpenWaitingWorker: onOpenWaitingWorker)
            } else if status.busy, let first = session.workerActivity.first {
                let workers = session.workerActivity
                let summary = WorkerActivity.label(workers, lead: session.state.model)
                let palette = AgentModelPresentation.parse(first.identity.model)?.palette
                Text(summary)
                    .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium))
                    .foregroundStyle(palette?.tint(isDark: stripColorScheme == .dark) ?? Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(workers.map { $0.identity.help }.joined(separator: "\n\n"))
                    .accessibilityLabel("Delegating: \(summary)")
                    .pcodeIdealWidth(atMost: density.textCap)
            }

            if !status.cacheNote.isEmpty {
                Text(status.cacheNote)
                    .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium))
                    .foregroundStyle(.pcodeAttention.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(status.cacheNote)
                    .pcodeIdealWidth(atMost: density.textCap)
            }

            Spacer(minLength: density.showsLabels ? 8 : 4)

            if !activityBadges.isEmpty || showsJobsPill || !tasks.isEmpty || mcpIndicatorShown {
                HStack(spacing: 6) {
                    ForEach(Array(activityBadges.enumerated()), id: \.offset) { _, badge in
                        Text(badge)
                            .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
                            .help(density.hasOverflow ? pendingMessages.joined(separator: ", ") : badge)
                            .accessibilityLabel(density.hasOverflow ? pendingMessages.joined(separator: ", ") : badge)
                    }

                    if showsJobsPill {
                        JobsStripPill(
                            runningCount: status.jobs,
                            failedCount: commandsStore.postTurnFailedJobIDs.count
                        ) {
                            onOpenJobsPill?()
                        }
                        .allowsHitTesting(interactive && onOpenJobsPill != nil)
                    }

                    if !tasks.isEmpty {
                        TaskStripSummary(items: tasks, isOpen: planShown, onToggle: onTogglePlan)
                            .allowsHitTesting(onTogglePlan != nil)
                    }

                    if mcpIndicatorShown {
                        MCPStripPill(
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
            if sideShown {
                BtwStripPill(
                    running: status.btwRunning,
                    ready: status.btwReady,
                    threadCount: session.btwThreadCount,
                    isOpen: btwDrawer.isOpen
                ) {
                    session.toggleBtw()
                }
                .quickCornerBadge(.quick(.sideChat), in: interactive ? pane.commandWorkspace : nil, pane: pane)
                .allowsHitTesting(interactive)
                .layoutPriority(0.85)
            }

            // Also left of Thinking: the count's width changes as a turn streams.
            if contextShown {
                ContextUsageButton(
                    session: session, raw: context, scale: controlScale, interactive: interactive,
                    popoverShown: contextPopoverShown)
                    .layoutPriority(0.85)
            }

            if offersThinking, density.showsThinking {
                ThinkingToggle(shown: showsThinking) { session.toggleThinking() }
                    .layoutPriority(0.9)
            }

            overflowMenu.layoutPriority(0.9)

            if showsCompactStop {
                StripStopButton(help: "Stop turn", startedAt: session.turnStartedAt) { session.cancel() }
                    .environment(\.colorScheme, stripColorScheme)
                .layoutPriority(4)
            }
        }
        .frame(height: ComposerStatus.stripHeight)
        .environment(\.colorScheme, stripColorScheme)
        .onChange(of: mcpPopoverShown) { _, shown in
            if !shown { mcpOpenedFromMenu = false }
        }
        .onChange(of: contextPopoverShown.wrappedValue) { _, shown in
            if !shown { contextOpenedFromMenu = false }
        }
    }
}

/// Observes the worker store locally so its changes do not re-render the rest of the
/// composer tray.
private struct ActivityStripDetailView: View {
    let busy: Bool
    let workerActivity: [WorkerActivity]
    let leadModel: String
    let activeAgentsStripEnabled: Bool
    @ObservedObject var agentsStore: InspectorAgentsStore
    let isDark: Bool
    let onOpenWaitingWorker: ((String) -> Void)?
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        let waitingWorkers = agentsStore.agents.filter {
            $0.isActive && !($0.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        let stripVisible = activeAgentsStripEnabled
            && ActiveAgents.hasEntries(
                agents: agentsStore.agents,
                currentTurnIndex: agentsStore.currentTurnIndex)

        if let text = ActivityStripDetail.workerQuestionsText(
            busy: busy, workerQuestions: waitingWorkers.count
        ) {
            let label = HStack(spacing: 4) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 9.5))
                Text(density.showsLabels ? text : "\(waitingWorkers.count)")
                    .font(.system(size: ComposerToolbarLayout.labelSize, weight: .semibold))
                    .lineLimit(1)
                    .accessibilityLabel(text)
            }
            .foregroundStyle(.pcodeAttention)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule(style: .continuous).fill(Color.pcodeAttention.opacity(isDark ? 0.18 : 0.12)))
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

        if ActivityStripDetail.showsWorkerSummary(
            busy: busy,
            hasWorkerActivity: !workerActivity.isEmpty,
            activeAgentsStripVisible: stripVisible
        ), let first = workerActivity.first {
            let summary = WorkerActivity.label(workerActivity, lead: leadModel)
            let palette = AgentModelPresentation.parse(first.identity.model)?.palette
            Text(summary)
                .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium))
                .foregroundStyle(palette?.tint(isDark: isDark) ?? Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(workerActivity.map { $0.identity.help }.joined(separator: "\n\n"))
                .accessibilityLabel("Delegating: \(summary)")
                .pcodeIdealWidth(atMost: density.textCap)
        }
    }
}

/// Jobs pill on the activity strip: shows running background jobs, and surfaces any
/// background job that exited non-zero or failed after the turn ended.
struct JobsStripPill: View {
    let runningCount: Int
    let failedCount: Int
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.pcodeStripDensity) private var density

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
        let label = Self.label(runningCount: runningCount, failedCount: failedCount)
        Button(action: action) {
            HStack(spacing: 3.5) {
                if isError {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                } else if !density.showsLabels {
                    Image(systemName: "terminal")
                        .font(.system(size: 9.5, weight: .medium))
                }
                Text(density.showsLabels ? label : "\(isError ? failedCount : runningCount)")
                    .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(isError ? Color.pcodeError.opacity(0.92) : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(isError
                        ? Color.pcodeError.opacity(hovered ? 0.20 : 0.13)
                        : Color.primary.opacity(hovered ? 0.10 : 0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help((density.showsLabels ? "" : label + "\n")
            + (isError ? "Show failed background job in Activity" : "Show background jobs in Activity"))
        .accessibilityLabel(label)
    }
}

/// Show/hide thinking pill on the trailing edge of the status strip above the composer.
struct ThinkingToggle: View {
    let shown: Bool
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: shown ? "eye" : "eye.slash")
                    .font(.system(size: 9.5, weight: .semibold))
                if density.showsLabels {
                    Text("Thinking")
                        .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium))
                        .lineLimit(1)
                }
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

/// Stops the running answer, in a composer's controls row.
struct StripStopButton: View {
    let help: String
    /// When the turn's prompt was sent, for the time beside the word.
    var startedAt: Date?
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.pcodePalette) private var palette
    @Environment(\.pcodeStripDensity) private var density
    @Environment(\.pcodeStripMeasuring) private var measuring

    /// The clock widens by itself as it ticks, without the row measuring again, so the
    /// measurement allows for the widest it gets.
    private static let widestClock = "00h 00m"

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 7.5, weight: .bold))
                if density.showsStopWord {
                    Text("Stop")
                        .font(.system(size: ComposerToolbarLayout.labelSize, weight: .semibold))
                }
                if density.showsStopClock, let startedAt {
                    if measuring {
                        Text(Self.widestClock)
                            .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium).monospacedDigit())
                            .lineLimit(1)
                            .padding(.trailing, 1)  // The clock rounds up to a whole point.
                    } else {
                        LiveClockLabel(
                            startedAt: startedAt, fontSize: ComposerToolbarLayout.labelSize, weight: .medium,
                            color: (palette ?? .current).color(.error).withAlphaComponent(0.78)
                        ) { ComposerStatus.liveClock($0) }
                    }
                }
            }
            .foregroundStyle(Color.pcodeError)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Capsule(style: .continuous).fill(Color.pcodeError.opacity(scheme == .dark ? 0.20 : 0.13)))
            .overlay(Capsule(style: .continuous).strokeBorder(Color.pcodeError.opacity(0.45), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("Stop")
        .fixedSize()
    }
}

/// Compact MCP indicator pill anchored on the trailing edge of the status strip above the
/// composer. Shows live server count or connecting/alert state without printing into the
/// transcript, and opens `MCPPopover` on click.
struct MCPStripPill: View {
    let mcp: MCPState
    let interactive: Bool
    @Binding var popoverShown: Bool
    /// Nil for a closed session: a click wakes it, and the popover opens there.
    let session: ComposerSession?
    let colorScheme: ColorScheme

    @State private var hovered = false
    @Environment(\.pcodeStripDensity) private var density

    private var accentTint: Color? {
        switch mcp.tone {
        case .error: return .pcodeError
        case .warning: return .pcodeAttention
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
                    .fill(Color.pcodeSuccess.opacity(0.85))
                    .frame(width: 5.5, height: 5.5)
            case .warning:
                Circle()
                    .fill(Color.pcodeAttention.opacity(0.92))
                    .frame(width: 5.5, height: 5.5)
            case .error:
                Circle()
                    .fill(Color.pcodeError.opacity(0.9))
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
            Text(density.showsLabels ? mcp.pillLabel : "MCP")
                .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium).monospacedDigit())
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
                    if let session { MCPPopover(session: session) }
                }
        } else {
            pillLabel
                .help(mcp.tooltipText)
                .accessibilityLabel(mcp.accessibilityLabel)
        }
    }
}

/// Popover anchored to the status strip's MCP pill: live per-session server toggles,
/// sign-in/error actions, default-on preferences, and quick access to `mcp.json`.
struct MCPPopover: View {
    @ObservedObject var session: ComposerSession
    @Environment(\.pcodeCardStyle) private var cardStyle

    private var mcp: MCPState { session.mcpState }
    private var isConnected: Bool { session.connection == .attached }
    private var canControlSession: Bool { isConnected && mcp.available && !mcp.busy }

    private var headerIconColor: Color {
        switch mcp.tone {
        case .active: return .pcodeSuccess
        case .warning: return .pcodeAttention
        case .error: return .pcodeError
        case .connecting: return .accentColor
        case .inactive: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeader(icon: "puzzlepiece.extension", iconColor: headerIconColor, title: "MCP Servers") {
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
                    CardBadge(
                        text: mcp.enabledCount > 0 ? "\(mcp.enabledCount) active" : "None active",
                        tint: mcp.enabledCount > 0 ? .pcodeSuccess : nil)
                }
            }

            if !mcp.configError.isEmpty {
                Text(mcp.configError)
                    .cardFont(.body)
                    .foregroundStyle(.pcodeError)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if mcp.busy, !mcp.status.isEmpty {
                Text(mcp.status)
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !mcp.servers.isEmpty {
                CardDivider()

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

            CardDivider()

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

    private func serverRow(_ server: MCPServerState) -> some View {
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
                        .foregroundStyle(server.enabled ? Color.pcodeAttention : Color.pcodeError)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(server.error)
                } else if server.needsSignIn {
                    Text("Needs browser sign-in")
                        .cardFont(.detail)
                        .foregroundStyle(.pcodeAttention)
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
    private func serverDot(_ server: MCPServerState) -> some View {
        if server.enabling {
            Circle()
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: 6, height: 6)
        } else if server.enabled {
            Circle()
                .fill(server.hasError ? Color.pcodeAttention.opacity(0.92) : Color.pcodeSuccess.opacity(0.85))
                .frame(width: 6, height: 6)
        } else if server.hasError {
            Circle()
                .fill(Color.pcodeError.opacity(0.9))
                .frame(width: 6, height: 6)
        } else if server.needsSignIn {
            Circle()
                .fill(Color.pcodeAttention.opacity(0.92))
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
