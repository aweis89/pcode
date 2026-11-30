import AppKit
import SwiftUI

// The Session Inspector's Activity tab: the session's plan pinned on top
// (PCodeInspectorPlanSection.swift), then its sub-agents and commands in one list.
// The stores stay separate (PCodeInspectorAgents.swift, PCodeInspectorCommands.swift), as
// do the two kinds' detail views; this file merges them and draws the shared row.

// MARK: - Ordering

/// Hands out one increasing number per event to the agents and commands stores of a pane,
/// so entries that land at the same instant (a replayed history) still have an order
/// between the two stores. Only ever touched by those stores, on the main actor.
final class PCodeActivitySequencer {
    private var value = 0

    func next() -> Int {
        value += 1
        return value
    }
}

/// One row of the Activity list: a root sub-agent or a command.
struct PCodeActivityEntry: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case agent
        case command
    }

    let kind: Kind
    /// The agent's or command's own id (its tool call id).
    let itemID: String
    /// Still running, or a sub-agent waiting on an answer.
    let isActive: Bool
    let lastActivityAt: Date
    let sequence: Int

    var id: String {
        switch kind {
        case .agent: return Self.id(agent: itemID)
        case .command: return Self.id(command: itemID)
        }
    }

    static func id(agent: String) -> String { "agent:\(agent)" }
    static func id(command: String) -> String { "command:\(command)" }

    /// The session's activity as one list: what is still running first, then newest first.
    /// `agents` are the root agents; a nested one is shown inside its parent.
    static func merged(
        agents: [PCodeInspectorAgentItem],
        commands: [PCodeInspectorCommandItem],
        filter: PCodeActivityFilter = .all
    ) -> [PCodeActivityEntry] {
        var entries: [PCodeActivityEntry] = []
        if filter != .commands {
            entries += agents.map {
                PCodeActivityEntry(
                    kind: .agent, itemID: $0.id, isActive: $0.isActive,
                    lastActivityAt: $0.lastActivityAt, sequence: $0.sequence)
            }
        }
        if filter != .agents {
            entries += commands.map {
                PCodeActivityEntry(
                    kind: .command, itemID: $0.id, isActive: $0.isRunning,
                    lastActivityAt: $0.lastActivityAt, sequence: $0.sequence)
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
            if lhs.sequence != rhs.sequence { return lhs.sequence > rhs.sequence }
            return lhs.id < rhs.id
        }
    }

    /// How many agents and commands are still going: the tab's running indicator.
    static func activeCount(agents: [PCodeInspectorAgentItem], commands: [PCodeInspectorCommandItem]) -> Int {
        agents.reduce(0) { $0 + ($1.isActive ? 1 : 0) } + commands.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
    }
}

// MARK: - Shared row

/// The frame every Activity entry sits in: a header row, and its detail when expanded.
struct PCodeActivityCard<Header: View, Detail: View>: View {
    let isSelected: Bool
    let isNested: Bool
    let isExpanded: Bool
    @ViewBuilder let header: () -> Header
    @ViewBuilder let detail: () -> Detail

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 0) {
            header()
            if isExpanded {
                Divider().opacity(0.6)
                detail()
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isDark ? (isNested ? 0.035 : 0.05) : (isNested ? 0.025 : 0.035)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isSelected && isExpanded
                        ? Color.accentColor.opacity(isDark ? 0.5 : 0.4)
                        : Color.primary.opacity(isDark ? 0.10 : 0.08),
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// The row shape agents and commands share: status, kind, title, what's notable about it,
/// how long it took, and a disclosure chevron.
struct PCodeActivityRowHeader<Status: View, Trailing: View>: View {
    let title: String
    let subtitle: String?
    /// A command line is set in the code font; an agent's role in the text font.
    let titleIsCode: Bool
    let kindSystemImage: String
    let kindLabel: String
    let statusLabel: String
    let isExpanded: Bool
    @ViewBuilder let status: () -> Status
    @ViewBuilder let trailing: () -> Trailing
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 8) {
                status()
                    .frame(width: 14, height: 14)

                Image(systemName: kindSystemImage)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(titleIsCode
                            ? .system(size: 11.5, design: .monospaced)
                            : .system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(isExpanded && !titleIsCode ? 3 : 1)
                        .truncationMode(.tail)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(isExpanded ? 3 : 1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    trailing()
                }
                .fixedSize()

                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 10)
            }
            .padding(.leading, 10)
            .padding(.trailing, 9)
            .padding(.vertical, 7)
            .frame(minHeight: 32)
            .background(Color.primary.opacity(hovered ? 0.03 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(kindLabel): \(title), \(statusLabel)")
        .accessibilityValue(isExpanded ? "expanded" : "collapsed")
        .accessibilityHint("Shows its details")
    }
}

/// A small label chip in a row's trailing area: a worker id, `BG`, an exit code.
struct PCodeActivityChip: View {
    let text: String
    var tint: Color?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundStyle(tint ?? Color.secondary)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill((tint ?? Color.primary).opacity(colorScheme == .dark ? 0.14 : 0.09))
            )
    }
}

// MARK: - Activity tab

/// One chronological list of the session's sub-agents and commands. Running entries lead;
/// each row expands in place into the detail its kind has always had (an agent's nested
/// calls, report and steering controls; a command's live output and Kill / Copy / Reference).
struct PCodeInspectorActivityView: View {
    @ObservedObject var state: PCodeInspectorState
    @ObservedObject var agentsStore: PCodeInspectorAgentsStore
    @ObservedObject var commandsStore: PCodeInspectorCommandsStore
    /// The pane's native composer, whose plan is pinned above the list; nil in a pane that
    /// runs the terminal editor, which shows its plan itself.
    let composer: PCodeComposerSession?
    let actions: PCodeInspectorActions
    let codeFont: NSFont?
    let foregroundColor: NSColor?

    @Environment(\.colorScheme) var colorScheme

    /// The entry last clicked or focused from the transcript (`PCodeActivityEntry.id`).
    @State var selectedEntryID: String?
    /// A focus from the transcript whose agent or command the store doesn't have yet.
    @State private var pendingFocusEntryID: String?

    // Agents (used by the extension in PCodeInspectorAgents.swift).
    @State var expandedAgentIDs: Set<String> = []
    @State var expandedToolListAgentIDs: Set<String> = []
    @State var expandedNestedCallKeys: Set<String> = []
    @State var draftMessages: [String: String] = [:]
    @State var copiedReportID: String?
    @State var resolvedSpilledReports: [String: String] = [:]
    @State var failedSpillHandles: Set<String> = []
    @State var reportLineLimits: [String: Int] = [:]
    @State var workerFeedbackByAgentID: [String: (token: UUID, text: String, isError: Bool)] = [:]
    @State var inFlightWorkerAgentIDs: Set<String> = []

    // Commands (used by the extension in PCodeInspectorCommands.swift). One command's
    // output is open at a time, so its tail-following state is a single value.
    @State var expandedCommandID: String?
    @State var isFollowingTail: Bool = true
    @State var scrollToBottomToken: Int = 0
    @State var copiedCommandID: String?
    @State var copiedCommandLineID: String?

    init(
        state: PCodeInspectorState,
        agentsStore: PCodeInspectorAgentsStore,
        commandsStore: PCodeInspectorCommandsStore,
        composer: PCodeComposerSession? = nil,
        actions: PCodeInspectorActions = .noop,
        codeFont: NSFont? = nil,
        foregroundColor: NSColor? = nil
    ) {
        self.state = state
        self.agentsStore = agentsStore
        self.commandsStore = commandsStore
        self.composer = composer
        self.actions = actions
        self.codeFont = codeFont
        self.foregroundColor = foregroundColor
    }

    var isDark: Bool { colorScheme == .dark }

    var resolvedCodeFont: NSFont {
        if let codeFont { return codeFont }
        return PCodeTypography.shared.snapshot.diffCodeNSFont()
    }

    private var entries: [PCodeActivityEntry] {
        PCodeActivityEntry.merged(
            agents: agentsStore.rootAgents, commands: commandsStore.commands, filter: state.activityFilter)
    }

    private var activeCount: Int {
        PCodeActivityEntry.activeCount(agents: agentsStore.agents, commands: commandsStore.commands)
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                toolbar
                    .frame(height: PCodeInspectorFilesTabView.toolbarHeight)
                Divider().opacity(0.6)
                if let composer {
                    // Above the list whatever the filter: the filter is about agents and commands.
                    PCodeInspectorPlanSection(state: state, session: composer, tabHeight: geometry.size.height)
                }
                content
            }
        }
        .onAppear {
            reconcileAgents(for: agentsStore.agents.map(\.id))
            focusAgent(state.focusedAgentID)
            focusCommand(state.focusedCommandID)
        }
        .onChange(of: state.focusedAgentID) { focusAgent($0) }
        .onChange(of: state.focusedCommandID) { focusCommand($0) }
        .onChange(of: agentsStore.agents.map(\.id)) { reconcileAgents(for: $0) }
        .onChange(of: commandsStore.commands.map(\.id)) { ids in
            if let expanded = expandedCommandID, !ids.contains(expanded) { expandedCommandID = nil }
            if let focused = state.focusedCommandID,
               pendingFocusEntryID == PCodeActivityEntry.id(command: focused) {
                focusCommand(focused)
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 8) {
            PCodeInspectorSegments(
                segments: [
                    .init(value: PCodeActivityFilter.all, title: "All"),
                    .init(
                        value: PCodeActivityFilter.agents, title: "Agents",
                        badge: agentsStore.agents.isEmpty ? nil : "\(agentsStore.rootAgents.count)"),
                    .init(
                        value: PCodeActivityFilter.commands, title: "Commands",
                        badge: commandsStore.commands.isEmpty ? nil : "\(commandsStore.commands.count)"),
                ],
                selection: $state.activityFilter,
                accessibilityLabel: "Activity filter")

            Spacer(minLength: 2)

            if activeCount > 0 {
                HStack(spacing: 5) {
                    PCodeInspectorPulseDot(pulsing: true)
                    Text("\(activeCount) running")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .transition(.opacity)
                .accessibilityElement(children: .combine)
            }

            if !entries.isEmpty {
                Menu {
                    Button("Expand All Agents") {
                        withAnimation(.easeOut(duration: 0.14)) {
                            expandedAgentIDs = Set(agentsStore.agents.map(\.id))
                        }
                    }
                    .disabled(agentsStore.agents.isEmpty)
                    Button("Collapse All") {
                        withAnimation(.easeOut(duration: 0.14)) {
                            expandedAgentIDs.removeAll()
                            expandedCommandID = nil
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("List options")
                .accessibilityLabel("List options")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 8)
        .animation(.easeOut(duration: 0.14), value: activeCount > 0)
    }

    // MARK: - List

    @ViewBuilder
    private var content: some View {
        let entries = entries
        if entries.isEmpty {
            emptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(entries) { entry in
                            row(for: entry)
                                .id(entry.id)
                        }
                    }
                    .padding(8)
                }
                .onAppear {
                    focusAgent(state.focusedAgentID)
                    focusCommand(state.focusedCommandID)
                    scroll(proxy, to: selectedEntryID, animated: false)
                }
                .onChange(of: selectedEntryID) { id in
                    scroll(proxy, to: id, animated: true)
                }
                .onChange(of: state.activityRevealToken) { _ in
                    focusAgent(state.focusedAgentID)
                    focusCommand(state.focusedCommandID)
                    scroll(proxy, to: selectedEntryID, animated: true)
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: String?, animated: Bool) {
        guard let id else { return }
        // A nested agent's row carries its own id inside its parent's card.
        if animated {
            withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(id, anchor: .top) }
        } else {
            proxy.scrollTo(id, anchor: .top)
        }
    }

    @ViewBuilder
    private func row(for entry: PCodeActivityEntry) -> some View {
        switch entry.kind {
        case .agent:
            if let agent = agentsStore.agent(for: entry.itemID) {
                agentCard(agent, depth: 0)
            }
        case .command:
            if let command = commandsStore.command(for: entry.itemID) {
                commandCard(command)
            }
        }
    }

    private func commandCard(_ item: PCodeInspectorCommandItem) -> some View {
        let isExpanded = expandedCommandID == item.id
        return PCodeActivityCard(
            isSelected: selectedEntryID == PCodeActivityEntry.id(command: item.id),
            isNested: false,
            isExpanded: isExpanded
        ) {
            PCodeActivityRowHeader(
                title: item.displayTitle,
                subtitle: nil,
                titleIsCode: true,
                kindSystemImage: "terminal",
                kindLabel: item.isBackgroundJob ? "Background job" : "Command",
                statusLabel: Self.statusLabel(for: item),
                isExpanded: isExpanded,
                status: { commandStatusIcon(for: item.status) },
                trailing: {
                    if item.isBackgroundJob {
                        PCodeActivityChip(text: "BG")
                    }
                    if let code = item.exitCode, code != 0 {
                        PCodeActivityChip(text: "exit \(code)", tint: item.status == .failed ? .red : .orange)
                    }
                    commandElapsedLabel(for: item)
                },
                action: { toggleCommand(item) }
            )
            // The title is cut to one line: hovering shows the whole command, and the menu copies it.
            .help(Self.fullCommand(item))
            .contextMenu {
                Button("Copy Command") { actions.copyToClipboard(Self.fullCommand(item)) }
            }
        } detail: {
            commandDetailPane(for: item)
        }
    }

    static func statusLabel(for item: PCodeInspectorCommandItem) -> String {
        switch item.status {
        case .running: return "Running"
        case .succeeded: return "Succeeded"
        case .exitedNonZero: return item.exitCode.map { "Exited \($0)" } ?? "Exited non-zero"
        case .failed: return "Failed"
        }
    }

    private func toggleCommand(_ item: PCodeInspectorCommandItem) {
        withAnimation(.easeOut(duration: 0.14)) {
            selectedEntryID = PCodeActivityEntry.id(command: item.id)
            if expandedCommandID == item.id {
                expandedCommandID = nil
            } else {
                expandedCommandID = item.id
                isFollowingTail = item.isRunning
                if item.isRunning { scrollToBottomToken &+= 1 }
            }
        }
        if state.focusedCommandID != item.id {
            state.focusedCommandID = item.id
        }
    }

    private var emptyState: some View {
        let (icon, title, detail): (String, String, String) = {
            switch state.activityFilter {
            case .all:
                return ("bolt.horizontal", "No activity yet",
                        "Sub-agents and shell commands the session runs appear here, live.")
            case .agents:
                return ("person.2", "No sub-agents",
                        "Sub-agents appear here when the model delegates a task.")
            case .commands:
                return ("terminal", "No commands yet",
                        "Shell commands and background jobs appear here with live output.")
            }
        }()
        return VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 250)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Focus from the transcript

    /// A sub-agent card in the transcript was opened: select it, open it and its ancestors.
    private func focusAgent(_ targetID: String?) {
        guard let targetID else { return }
        guard agentsStore.agents.contains(where: { $0.id == targetID }) else {
            pendingFocusEntryID = PCodeActivityEntry.id(agent: targetID)
            return
        }
        pendingFocusEntryID = nil
        selectedEntryID = PCodeActivityEntry.id(agent: targetID)
        expandedAgentIDs.insert(targetID)
        expandedAgentIDs.formUnion(agentsStore.ancestorIDs(of: targetID))
    }

    /// A command card in the transcript was opened: select it and show its output.
    private func focusCommand(_ targetID: String?) {
        guard let targetID else { return }
        guard let command = commandsStore.command(for: targetID) else {
            pendingFocusEntryID = PCodeActivityEntry.id(command: targetID)
            return
        }
        pendingFocusEntryID = nil
        selectedEntryID = PCodeActivityEntry.id(command: targetID)
        if expandedCommandID != targetID {
            expandedCommandID = targetID
            isFollowingTail = command.isRunning
        }
    }

    /// Drop per-agent view state for agents that are gone.
    private func reconcileAgents(for ids: [String]) {
        let validIDs = Set(ids)
        expandedAgentIDs = expandedAgentIDs.intersection(validIDs)
        draftMessages = draftMessages.filter { validIDs.contains($0.key) }
        reportLineLimits = reportLineLimits.filter { validIDs.contains($0.key) }
        workerFeedbackByAgentID = workerFeedbackByAgentID.filter { validIDs.contains($0.key) }
        let activeSpillHandles = Set(
            agentsStore.agents.compactMap { PCodeAgentReportResolver.parseSpill($0.reportMarkdown)?.handle }
        )
        resolvedSpilledReports = resolvedSpilledReports.filter { activeSpillHandles.contains($0.key) }
        failedSpillHandles = failedSpillHandles.intersection(activeSpillHandles)
        if let copied = copiedReportID, !validIDs.contains(copied) {
            copiedReportID = nil
        }
        if let focused = state.focusedAgentID, validIDs.contains(focused),
           pendingFocusEntryID == PCodeActivityEntry.id(agent: focused) {
            focusAgent(focused)
        }
    }
}
