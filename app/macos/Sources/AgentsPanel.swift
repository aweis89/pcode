import AppKit
import Combine
import SwiftUI

/// The team the reader's last message set to work, listed on top of the editor
/// (`dev/session-display.md`, "Sub-agents are participants"). An agent keeps its line when it is
/// done, which then opens its report, so the panel only changes height when agents are added.
struct AgentsPanel: Equatable {
    /// The rows shown, in the order the agents were delegated.
    var rows: [ActiveAgents.Entry] = []
    /// Agents with no row of their own.
    var hiddenCount = 0
    var runningCount = 0
    var finishedCount = 0
    /// Of the finished ones, those that failed, and those that were stopped or never got to report.
    var failedCount = 0
    var stoppedCount = 0
    /// Finished agents with a report to open.
    var reportedIDs: Set<String> = []
    var questionCount = 0
    /// The lead is done: only agents are still going.
    var isLeadIdle = false

    /// Past this, the last row counts the rest.
    static let rowLimit = 4

    var count: Int { rows.count + hiddenCount }

    /// `finished` holds the IDs of finished agents to keep listing.
    @MainActor
    static func build(agents: [InspectorAgentItem], finished: Set<String>, isLeadBusy: Bool) -> AgentsPanel {
        let listed = agents
            .filter { $0.isActive || finished.contains($0.id) }
            .sorted { $0.createdSequence < $1.createdSequence }
        var panel = AgentsPanel(isLeadIdle: !isLeadBusy)
        panel.runningCount = listed.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
        panel.finishedCount = listed.count - panel.runningCount
        let entries = listed.map(entry)
        panel.failedCount = entries.reduce(0) { $0 + ($1.state == .failed ? 1 : 0) }
        panel.stoppedCount = entries.reduce(0) { $0 + ($1.state == .cancelled ? 1 : 0) }
        panel.reportedIDs = Set(listed.lazy.filter { !$0.isActive && !$0.reportMarkdown.isEmpty }.map(\.id))
        panel.questionCount = entries.reduce(0) { $0 + ($1.question == nil ? 0 : 1) }
        guard entries.count > rowLimit else {
            panel.rows = entries
            return panel
        }
        // A question never hides behind the count, and running agents come before finished ones.
        func rank(_ entry: ActiveAgents.Entry) -> Int { entry.question != nil ? 0 : entry.state.isFinished ? 2 : 1 }
        let shown = entries.indices.sorted { (rank(entries[$0]), $0) < (rank(entries[$1]), $1) }.prefix(rowLimit - 1)
        panel.rows = shown.sorted().map { entries[$0] }
        panel.hiddenCount = entries.count - panel.rows.count
        return panel
    }

    /// A finished agent says what it found.
    @MainActor
    private static func entry(_ agent: InspectorAgentItem) -> ActiveAgents.Entry {
        var entry = ActiveAgents.entry(agent)
        if entry.state == .done {
            // Only its opening: this runs again with every change in the session.
            let opening = String(agent.reportMarkdown.prefix(4000))
            let report = AgentReportResolver.parseSpill(opening)?.previewBody
                ?? AgentReportResolver.stripWorkerHeader(opening)
            let preview = TranscriptEventCard.reportPreview(report[...])
            if !preview.isEmpty { entry.operation = preview }
        }
        return entry
    }

    var doneCount: Int { finishedCount - failedCount - stoppedCount }

    /// "2 running · 1 done", or how they all ended.
    var summary: String {
        var parts: [String] = []
        if runningCount > 0 { parts.append("\(runningCount) running") }
        if doneCount > 0 { parts.append("\(doneCount) done") }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        if stoppedCount > 0 { parts.append("\(stoppedCount) stopped") }
        return parts.joined(separator: " · ")
    }

    var questionText: String? {
        questionCount == 0 ? nil : "\(questionCount) need\(questionCount == 1 ? "s" : "") you"
    }

    /// What the caret says: the one thing worth knowing with the rows out of sight.
    var shortText: String { questionText ?? (runningCount > 0 ? "\(runningCount) running" : summary) }
}

/// Keeps one session's panel up to date.
@MainActor
final class AgentsPanelState: ObservableObject {
    /// Whether the panel is open, in every session: as the reader left it.
    static let openKey = "PCodeAgentsPanelOpen"

    @Published private(set) var panel = AgentsPanel()
    private weak var pane: SessionPane?
    private var subscription: AnyCancellable?
    /// Agents seen at work since the reader's last message. Those of an old session's history
    /// are not, so opening one lists nothing.
    private var seen: Set<String> = []
    private var turn = 0

    init(pane: SessionPane) {
        self.pane = pane
        guard !pane.composer.isConductor else { return }
        subscription = pane.agentsStore.$agents.map { _ in () }
            .merge(with: pane.composer.objectWillChange.map { _ in () })
            // Both publish before they change.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.sync() }
        sync()
    }

    private func sync() {
        guard let pane else { return }
        update(
            agents: pane.agentsStore.agents, turn: pane.agentsStore.readerTurnIndex,
            isLeadBusy: pane.composer.isTurnRunning && !pane.composer.state.isOnlyMCPWork)
    }

    /// `turn` changes with each message of the reader's, which clears the finished agents.
    func update(agents: [InspectorAgentItem], turn: Int, isLeadBusy: Bool) {
        if turn != self.turn {
            self.turn = turn
            seen.removeAll()
        }
        seen.formUnion(agents.lazy.filter(\.isActive).map(\.id))
        // One already done when this session was opened mid-turn belongs to the team too.
        let finished = seen.isEmpty ? [] : seen.union(agents.lazy.filter { $0.turnIndex == turn }.map(\.id))
        let next = AgentsPanel.build(agents: agents, finished: finished, isLeadBusy: isLeadBusy)
        if next != panel { panel = next }
    }
}

extension SessionPane {
    /// What a line of the panel opens: a finished agent's report below the transcript, or a
    /// running one's stream in place of it.
    @MainActor
    func openFromPanel(_ entry: ActiveAgents.Entry) {
        guard entry.state.isFinished else { return showActiveAgent(entry.id) }
        _ = showAgentThread(
            worker: entry.id, in: commandWorkspace,
            messageID: agentsPanel.panel.reportedIDs.contains(entry.id) ? "report:" + entry.id : nil)
    }
}

// MARK: - Views

/// Where a view of the session shows its sub-agents.
enum AgentsPanelPlace {
    /// On top of the editor, unless the reader closed it.
    case panel
    /// The pane is too short to spare the lines: the caret opens the overview instead.
    case overview
    /// Peek can't switch to an agent, so it only shows the count.
    case countOnly

    /// Below this the panel, the editor and its controls would leave no room to read.
    static let minimumPaneHeight: CGFloat = 360

    /// - Parameter paneHeight: 0 until the pane is laid out.
    init(canSwitchAgents: Bool, paneHeight: CGFloat) {
        guard canSwitchAgents else {
            self = .countOnly
            return
        }
        self = paneHeight > 0 && paneHeight < Self.minimumPaneHeight ? .overview : .panel
    }
}

/// The panel's lines on top of the editor. Nothing while there are no agents, or it is closed.
struct AgentsPanelView: View {
    let pane: SessionPane
    @ObservedObject var state: AgentsPanelState
    let theme: TranscriptTheme
    /// The agent whose stream covers the transcript.
    var selectedID: String?
    /// Drawn on the editor's own surface, rather than on one of its own.
    let isUnified: Bool
    let surface: ComposerSurface
    @AppStorage(AgentsPanelState.openKey) private var isOpen = true
    @State private var width: CGFloat = 0
    @ObservedObject private var typography = Typography.shared

    private static let rowHeight: CGFloat = 24

    var body: some View {
        let panel = state.panel
        if isOpen, panel.count > 0 {
            VStack(alignment: .leading, spacing: 0) {
                header(panel)
                ForEach(panel.rows) { entry in row(entry) }
                if panel.hiddenCount > 0 { more(panel.hiddenCount) }
            }
            .lineLimit(1)
            .font(Font(ToolRowHeader.labelFont(typography.snapshot)))
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                if isUnified {
                    Rectangle().fill(Color(nsColor: theme.foreground).opacity(0.09))
                        .frame(height: 1).padding(.horizontal, 14).allowsHitTesting(false)
                }
            }
            .background { if !isUnified { surface.allowsHitTesting(false) } }
            .padding(.bottom, isUnified ? 0 : surface.style.detachedSpacing)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sub-agents")
        }
    }

    private func header(_ panel: AgentsPanel) -> some View {
        HStack(spacing: 8) {
            Button { isOpen = false } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).frame(width: 14)
                    if panel.isLeadIdle, panel.runningCount > 0 { AgentsPanelSpinner() }
                    Text(verbatim: panel.summary)
                    if let question = panel.questionText {
                        Text(verbatim: "· " + question).foregroundStyle(Color.pcodeAttention)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(AgentsPanelButtonStyle(theme: theme))
            .help("Collapse sub-agents")
            .accessibilityLabel("Collapse sub-agents, \([panel.summary, panel.questionText].compactMap { $0 }.joined(separator: ", "))")
            .quickCornerBadge(.app(.nextAgent), in: pane.commandWorkspace, pane: pane)
            Button { pane.showAgentOverview(in: pane.commandWorkspace) } label: {
                Text("All agents ›").fixedSize().frame(minHeight: Self.rowHeight).contentShape(Rectangle())
            }
            .buttonStyle(AgentsPanelButtonStyle(theme: theme))
            .accessibilityLabel("Show all sub-agents")
        }
        .foregroundStyle(Color(nsColor: ToolRowHeader.primaryColor(theme)))
    }

    private func row(_ entry: ActiveAgents.Entry) -> some View {
        let asks = entry.question != nil, finished = entry.state.isFinished
        let hasReport = state.panel.reportedIDs.contains(entry.id)
        let quiet = Color(nsColor: ToolRowHeader.primaryColor(theme))
        return Button { pane.openFromPanel(entry) } label: {
            HStack(spacing: 7) {
                mark(entry).frame(width: 14)
                Text(verbatim: entry.title)
                    .foregroundStyle(finished
                        ? Color(nsColor: theme.accent) : Color(nsColor: ToolRowHeader.primaryColor(theme, running: true)))
                    // What it asks or found matters more than the rest of a long task.
                    .pcodeIdealWidth(atMost: max(80, width * (asks || finished ? 0.34 : 0.5)))
                    .layoutPriority(1)
                Text(verbatim: entry.question ?? entry.operation).foregroundStyle(asks ? Color.pcodeAttention : quiet)
                Spacer(minLength: 4)
                if asks {
                    Text("Answer ›").fontWeight(.medium).foregroundStyle(Color.pcodeAttention).fixedSize()
                } else if finished {
                    Text(hasReport ? "Report ›" : "Open ›").foregroundStyle(quiet).fixedSize()
                } else {
                    if width >= 520, let model = entry.model {
                        Text(verbatim: WorkerIdentity.shortName(model))
                            .foregroundStyle(Color(nsColor: ToolRowHeader.secondaryColor(theme))).fixedSize()
                    }
                    if let startedAt = entry.startedAt {
                        LiveClockLabel(startedAt: startedAt, color: ToolRowHeader.primaryColor(theme)) {
                            ComposerStatus.liveClock($0)
                        }
                        // As wide as most get, so the names beside them end on one edge.
                        .frame(minWidth: 50, alignment: .trailing)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AgentsPanelButtonStyle(theme: theme, isSelected: entry.id == selectedID))
        .help(entry.tooltip(now: .now))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(entry.id == selectedID ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel(asks
            ? "\(entry.title), asks: \(entry.question ?? "")" : "\(entry.title), \(finished ? "finished, " : "")\(entry.operation)")
        .accessibilityHint(asks ? "Opens the sub-agent to answer it" : hasReport ? "Opens its report" : "Opens the sub-agent")
        .accessibilityAction { pane.openFromPanel(entry) }
    }

    @ViewBuilder private func mark(_ entry: ActiveAgents.Entry) -> some View {
        if entry.state.isFinished {
            Image(systemName: entry.state == .done ? "checkmark" : entry.state == .failed ? "xmark" : "stop.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(entry.state == .done ? Color.green : .secondary)
        } else {
            let identity = AgentModelPresentation.parse(entry.model)
            if let icon = DelegateModelBadgeView.providerIcon(identity) {
                Image(nsImage: icon).renderingMode(.template)
                    .foregroundStyle(entry.question != nil
                        ? Color.pcodeAttention : identity?.palette.tint(isDark: theme.isDark) ?? .secondary)
            }
        }
    }

    private func more(_ count: Int) -> some View {
        Button { pane.showAgentOverview(in: pane.commandWorkspace) } label: {
            Text(verbatim: "\(count) more")
                .foregroundStyle(Color(nsColor: ToolRowHeader.primaryColor(theme)))
                .padding(.leading, 21)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(AgentsPanelButtonStyle(theme: theme))
        .help("Show all sub-agents")
        .accessibilityLabel("\(count) more sub-agents")
    }
}

/// The closed panel, as a caret among the editor's controls: how many run, or that one asks.
struct AgentsPanelCaret: View {
    let pane: SessionPane
    @ObservedObject var state: AgentsPanelState
    let place: AgentsPanelPlace
    /// Only the number, beside the text.
    var compact = false
    @AppStorage(AgentsPanelState.openKey) private var isOpen = true
    @Environment(\.pcodeStripDensity) private var density

    var body: some View {
        let panel = state.panel
        if panel.count > 0, !(place == .panel && isOpen) {
            let canOpen = place != .countOnly
            let asks = panel.questionCount > 0
            let short = compact || !density.showsLabels
            let number = asks ? panel.questionCount : panel.runningCount > 0 ? panel.runningCount : panel.count
            let label = HStack(spacing: 4) {
                if canOpen { Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold)) }
                if panel.isLeadIdle, panel.runningCount > 0 { AgentsPanelSpinner() }
                if short, panel.doneCount == panel.count { Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold)) }
                Text(verbatim: short ? "\(number)" : panel.shortText).monospacedDigit().lineLimit(1)
            }
            .font(.system(size: ComposerToolbarLayout.labelSize, weight: .medium))
            .foregroundStyle(asks ? Color.pcodeAttention : .secondary)
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(minHeight: 20)
            let spoken = "Sub-agents: " + [panel.summary, panel.questionText].compactMap { $0 }.joined(separator: ", ")
            if canOpen {
                Button {
                    if place == .panel { isOpen = true } else { pane.showAgentOverview(in: pane.commandWorkspace) }
                } label: { label.contentShape(Capsule()) }
                    .modifier(ComposerControl())
                    .help("Show sub-agents")
                    .accessibilityLabel(spoken)
                    .accessibilityHint("Shows the sub-agents")
                    .quickCornerBadge(.app(.nextAgent), in: pane.commandWorkspace, pane: pane)
            } else {
                label.help(spoken).accessibilityLabel(spoken)
            }
        }
    }
}

/// Agents still work after the lead is done, when nothing else moves.
private struct AgentsPanelSpinner: View {
    var body: some View {
        MinimalArcSpinner(primary: .pcodeRunning, secondary: .pcodeRunningTrail).frame(width: 11, height: 11)
    }
}

/// Text that lights up under the pointer, with room for the light around it.
private struct AgentsPanelButtonStyle: ButtonStyle {
    let theme: TranscriptTheme
    var isSelected = false

    func makeBody(configuration: Configuration) -> some View {
        Label(configuration: configuration, theme: theme, isSelected: isSelected)
    }

    private struct Label: View {
        let configuration: Configuration
        let theme: TranscriptTheme
        let isSelected: Bool
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: ToolRowHeader.hugCornerRadius)
                        .fill(Color(nsColor: theme.foreground)
                            .opacity(configuration.isPressed ? 0.12 : isSelected ? 0.09 : isHovered ? 0.05 : 0))
                        .padding(.horizontal, -4)
                }
                .onHover { isHovered = $0 }
        }
    }
}
