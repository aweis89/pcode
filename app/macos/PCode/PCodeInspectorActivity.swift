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
    /// Sequence when this entry first appeared, keeping active cards in stable start order.
    let createdSequence: Int
    let turnID: String?
    let turnIndex: Int?
    let turnTitle: String?

    init(
        kind: Kind,
        itemID: String,
        isActive: Bool,
        lastActivityAt: Date,
        sequence: Int,
        createdSequence: Int? = nil,
        turnID: String? = nil,
        turnIndex: Int? = nil,
        turnTitle: String? = nil
    ) {
        self.kind = kind
        self.itemID = itemID
        self.isActive = isActive
        self.lastActivityAt = lastActivityAt
        self.sequence = sequence
        self.createdSequence = createdSequence ?? sequence
        self.turnID = turnID
        self.turnIndex = turnIndex
        self.turnTitle = turnTitle
    }

    var id: String {
        switch kind {
        case .agent: return Self.id(agent: itemID)
        case .command: return Self.id(command: itemID)
        }
    }

    static func id(agent: String) -> String { "agent:\(agent)" }
    static func id(command: String) -> String { "command:\(command)" }

    /// A turn's settled entries, in chronological execution order.
    struct TurnGroup: Identifiable, Equatable, Sendable {
        let turnIndex: Int?
        let turnID: String?
        let turnTitle: String?
        let entries: [PCodeActivityEntry]

        var id: String {
            if let turnIndex { return "turn-\(turnIndex)" }
            return "turn-ungrouped"
        }
    }

    /// The session's activity as one list: active entries pinned in stable start order
    /// (`createdSequence` ascending), followed by settled entries grouped newest turn first
    /// (chronological within each turn).
    /// `agents` are the root agents; a nested one is shown inside its parent.
    static func merged(
        agents: [PCodeInspectorAgentItem],
        commands: [PCodeInspectorCommandItem],
        filter: PCodeActivityFilter = .all,
        includeWorkerCommands: Bool = false
    ) -> [PCodeActivityEntry] {
        var entries: [PCodeActivityEntry] = []
        if filter != .commands {
            entries += agents.map {
                PCodeActivityEntry(
                    kind: .agent,
                    itemID: $0.id,
                    isActive: $0.isActive,
                    lastActivityAt: $0.lastActivityAt,
                    sequence: $0.sequence,
                    createdSequence: $0.createdSequence,
                    turnID: $0.turnID,
                    turnIndex: $0.turnIndex,
                    turnTitle: $0.turnTitle)
            }
        }
        if filter != .agents {
            let visibleCommands: [PCodeInspectorCommandItem]
            switch filter {
            case .all:
                visibleCommands = commands.filter { $0.parentCallID.isEmpty }
            case .commands:
                visibleCommands = includeWorkerCommands
                    ? commands
                    : commands.filter { $0.parentCallID.isEmpty }
            case .agents:
                visibleCommands = []
            }
            entries += visibleCommands.map {
                PCodeActivityEntry(
                    kind: .command,
                    itemID: $0.id,
                    isActive: $0.isRunning,
                    lastActivityAt: $0.lastActivityAt,
                    sequence: $0.sequence,
                    createdSequence: $0.createdSequence,
                    turnID: $0.turnID,
                    turnIndex: $0.turnIndex,
                    turnTitle: $0.turnTitle)
            }
        }
        return entries.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            if lhs.isActive && rhs.isActive {
                if lhs.createdSequence != rhs.createdSequence {
                    return lhs.createdSequence < rhs.createdSequence
                }
                return lhs.id < rhs.id
            }
            if lhs.turnIndex != rhs.turnIndex {
                switch (lhs.turnIndex, rhs.turnIndex) {
                case (let l?, let r?):
                    return l > r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    break
                }
            }
            if lhs.turnIndex != nil {
                if lhs.createdSequence != rhs.createdSequence {
                    return lhs.createdSequence < rhs.createdSequence
                }
                return lhs.id < rhs.id
            }
            if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
            if lhs.sequence != rhs.sequence { return lhs.sequence > rhs.sequence }
            return lhs.id < rhs.id
        }
    }

    /// Groups already-sorted settled entries by turn (preserving newest-turn-first order).
    static func turnGroups(from settledEntries: [PCodeActivityEntry]) -> [TurnGroup] {
        var groups: [TurnGroup] = []
        for entry in settledEntries {
            if let last = groups.last, last.turnIndex == entry.turnIndex {
                let updated = TurnGroup(
                    turnIndex: last.turnIndex,
                    turnID: last.turnID ?? entry.turnID,
                    turnTitle: last.turnTitle ?? entry.turnTitle,
                    entries: last.entries + [entry]
                )
                groups[groups.count - 1] = updated
            } else {
                groups.append(TurnGroup(
                    turnIndex: entry.turnIndex,
                    turnID: entry.turnID,
                    turnTitle: entry.turnTitle,
                    entries: [entry]
                ))
            }
        }
        return groups
    }

    /// How many agents and commands are still going: the tab's running indicator.
    static func activeCount(agents: [PCodeInspectorAgentItem], commands: [PCodeInspectorCommandItem]) -> Int {
        agents.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
            + commands.reduce(0) { $0 + ($1.isRunning && $1.parentCallID.isEmpty ? 1 : 0) }
    }
}

// MARK: - Shared row

/// Where a row sits in its run of rows: runs share one rounded surface, so only the first
/// row rounds its top corners, only the last its bottom ones, and rows after the first draw
/// a hairline above themselves.
struct PCodeActivityRowPosition: Equatable, Sendable {
    let isFirst: Bool
    let isLast: Bool

    static let only = PCodeActivityRowPosition(isFirst: true, isLast: true)

    init(isFirst: Bool, isLast: Bool) {
        self.isFirst = isFirst
        self.isLast = isLast
    }

    init(index: Int, count: Int) {
        self.init(isFirst: index == 0, isLast: index == count - 1)
    }
}

/// How loudly a row asks for attention. Settled fast successes recede so that running,
/// failing and slow work stands out in a long list.
enum PCodeActivityRowProminence: Equatable, Sendable {
    /// Settled and unremarkable: secondary text, faint duration.
    case quiet
    case normal
    case running
    /// Took at least `slowThreshold`: its duration is set more prominently.
    case slow
    case nonZeroExit
    case failed

    /// A command running or taking at least this long is worth noticing.
    static let slowThreshold: TimeInterval = 10

    static func isSlow(_ elapsed: TimeInterval?) -> Bool {
        guard let elapsed else { return false }
        return elapsed >= slowThreshold
    }

    static func forCommand(
        status: PCodeInspectorCommandItem.Status,
        elapsedSeconds: TimeInterval?
    ) -> PCodeActivityRowProminence {
        switch status {
        case .running: return .running
        case .failed: return .failed
        case .exitedNonZero: return .nonZeroExit
        case .succeeded: return isSlow(elapsedSeconds) ? .slow : .quiet
        }
    }

    static func forAgent(status: PCodeInspectorAgentItem.Status) -> PCodeActivityRowProminence {
        switch status {
        case .running, .waiting: return .running
        case .failed: return .failed
        case .completed, .cancelled: return .normal
        }
    }

    var isQuiet: Bool { self == .quiet }

    /// The status color washed over the row, if any.
    var tint: Color? {
        switch self {
        case .failed: return .red
        case .nonZeroExit: return .orange
        case .quiet, .normal, .running, .slow: return nil
        }
    }
}

/// A row's duration, right-aligned in monospaced digits. Slow ones read louder.
struct PCodeActivityDurationText: View {
    let seconds: TimeInterval
    let prominence: PCodeActivityRowProminence

    var body: some View {
        let isSlow = PCodeActivityRowProminence.isSlow(seconds)
        Text(PCodePeekToolCall.formatDuration(seconds))
            // Same size either way: crossing the threshold mid-run must not shift the row.
            .font(.system(size: 10, weight: isSlow ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(style(isSlow: isSlow))
            .frame(minWidth: 30, alignment: .trailing)
    }

    private func style(isSlow: Bool) -> AnyShapeStyle {
        if isSlow { return AnyShapeStyle(.primary) }
        return prominence.isQuiet ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary)
    }
}

/// The frame every Activity entry sits in: a plain row on its run's shared surface, and its
/// detail when expanded.
struct PCodeActivityCard<Header: View, Detail: View>: View {
    let isSelected: Bool
    let isNested: Bool
    let isExpanded: Bool
    var position: PCodeActivityRowPosition = .only
    var tint: Color?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let detail: () -> Detail

    @Environment(\.colorScheme) private var colorScheme

    private static var radius: CGFloat { 8 }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: position.isFirst ? Self.radius : 0,
            bottomLeadingRadius: position.isLast ? Self.radius : 0,
            bottomTrailingRadius: position.isLast ? Self.radius : 0,
            topTrailingRadius: position.isFirst ? Self.radius : 0,
            style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            if !position.isFirst {
                Rectangle()
                    .fill(Color.primary.opacity(isDark ? 0.09 : 0.07))
                    .frame(height: 0.5)
                    .padding(.leading, 10)
            }
            header()
                .background(tint.map { $0.opacity(isDark ? 0.10 : 0.07) } ?? .clear)
            if isExpanded {
                Divider().opacity(0.5)
                detail()
                    .background(Color.primary.opacity(isDark ? 0.025 : 0.02))
            }
        }
        .background(
            shape.fill(Color.primary.opacity(isDark ? (isNested ? 0.035 : 0.045) : (isNested ? 0.025 : 0.03)))
        )
        .overlay(alignment: .leading) {
            if isSelected && isExpanded {
                Rectangle()
                    .fill(Color.accentColor.opacity(isDark ? 0.75 : 0.6))
                    .frame(width: 2)
            }
        }
        .clipShape(shape)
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
    var prominence: PCodeActivityRowProminence = .normal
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
                        .foregroundStyle(prominence.isQuiet && !isExpanded ? .secondary : .primary)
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
            .padding(.vertical, 5)
            .frame(minHeight: 28)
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
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    /// The entry last clicked or focused from the transcript (`PCodeActivityEntry.id`).
    @State var selectedEntryID: String?
    /// A focus from the transcript whose agent or command the store doesn't have yet.
    @State private var pendingFocusEntryID: String?

    // Agents (used by the extension in PCodeInspectorAgents.swift).
    @State var expandedAgentIDs: Set<String> = []
    @State var expandedPromptAgentIDs: Set<String> = []
    @State var expandedToolListAgentIDs: Set<String> = []
    @State var expandedNestedCallKeys: Set<String> = []
    @State var draftMessages: [String: String] = [:]
    @State var copiedReportID: String?
    @State var resolvedSpilledReports: [String: String] = [:]
    @State var failedSpillHandles: Set<String> = []
    @State var reportLineLimits: [String: Int] = [:]
    @State var workerFeedbackByAgentID: [String: (token: UUID, text: String, isError: Bool)] = [:]
    @State var inFlightWorkerAgentIDs: Set<String> = []

    // Commands (used by the extension in PCodeInspectorCommands.swift).
    @State var expandedCommandIDs: Set<String> = []
    @State var followingTailCommandIDs: Set<String> = []
    @State var scrollToBottomTokens: [String: Int] = [:]
    @State var includeWorkerCommands: Bool = false
    @State var resolvedSpilledCommandOutputs: [String: String] = [:]
    @State var failedSpilledCommandIDs: Set<String> = []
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
            agents: agentsStore.rootAgents,
            commands: commandsStore.commands,
            filter: state.activityFilter,
            includeWorkerCommands: includeWorkerCommands)
    }

    private var activeCount: Int {
        PCodeActivityEntry.activeCount(agents: agentsStore.agents, commands: commandsStore.commands)
    }

    private var commandsBadgeCount: Int {
        includeWorkerCommands ? commandsStore.commands.count : commandsStore.mainSessionCommands.count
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
                if state.activityFilter == .commands && commandsStore.workerCommandsCount > 0 {
                    workerCommandsFilterBar
                    Divider().opacity(0.4)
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
            let valid = Set(ids)
            expandedCommandIDs = expandedCommandIDs.intersection(valid)
            followingTailCommandIDs = followingTailCommandIDs.intersection(valid)
            scrollToBottomTokens = scrollToBottomTokens.filter { valid.contains($0.key) }
            resolvedSpilledCommandOutputs = resolvedSpilledCommandOutputs.filter { valid.contains($0.key) }
            failedSpilledCommandIDs = failedSpilledCommandIDs.intersection(valid)
            if let focused = state.focusedCommandID,
               pendingFocusEntryID == PCodeActivityEntry.id(command: focused) {
                focusCommand(focused)
            }
        }
    }

    // MARK: - Toolbar

    private var workerCommandsFilterBar: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                    includeWorkerCommands.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: includeWorkerCommands ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 10))
                        .foregroundStyle(includeWorkerCommands ? Color.accentColor : Color.secondary)
                    Text("Include Sub-agent Commands (\(commandsStore.workerCommandsCount))")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(includeWorkerCommands ? .primary : .secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(includeWorkerCommands ? (isDark ? 0.12 : 0.08) : (isDark ? 0.05 : 0.03)))
                )
            }
            .buttonStyle(.plain)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private var toolbar: some View {
        let visibleEntries = entries
        return HStack(spacing: 8) {
            PCodeInspectorSegments(
                segments: [
                    .init(value: PCodeActivityFilter.all, title: PCodeActivityFilter.all.title),
                    .init(
                        value: PCodeActivityFilter.agents, title: PCodeActivityFilter.agents.title,
                        badge: agentsStore.rootAgents.isEmpty ? nil : "\(agentsStore.rootAgents.count)"),
                    .init(
                        value: PCodeActivityFilter.commands, title: PCodeActivityFilter.commands.title,
                        badge: commandsBadgeCount == 0 ? nil : "\(commandsBadgeCount)"),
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

            if !visibleEntries.isEmpty {
                Menu {
                    Button("Expand All") {
                        withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                            for entry in visibleEntries {
                                switch entry.kind {
                                case .agent:
                                    expandedAgentIDs.insert(entry.itemID)
                                case .command:
                                    expandedCommandIDs.insert(entry.itemID)
                                }
                            }
                        }
                    }
                    Button("Collapse All") {
                        withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                            for entry in visibleEntries {
                                switch entry.kind {
                                case .agent:
                                    expandedAgentIDs.remove(entry.itemID)
                                case .command:
                                    expandedCommandIDs.remove(entry.itemID)
                                }
                            }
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
        .animation(PCodeMotion.disclosure(reduceMotion: reduceMotion), value: activeCount > 0)
    }

    // MARK: - List

    @ViewBuilder
    private var content: some View {
        let entries = entries
        if entries.isEmpty {
            emptyState
        } else {
            let activeEntries = entries.filter(\.isActive)
            let settledEntries = entries.filter { !$0.isActive }
            let turnGroups = PCodeActivityEntry.turnGroups(from: settledEntries)
            let showTurnHeaders = turnGroups.filter { $0.turnIndex != nil }.count > 1

            ScrollViewReader { proxy in
                ScrollView {
                    // Spacing 0: each run of rows shares one surface, split by hairlines.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !activeEntries.isEmpty {
                            if !settledEntries.isEmpty {
                                Text("Active")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 2)
                                    .padding(.top, 2)
                                    .padding(.bottom, 4)
                            }
                            rows(activeEntries)
                        }

                        ForEach(turnGroups) { group in
                            let hasHeader = showTurnHeaders && group.turnIndex != nil
                            let isFirstRun = activeEntries.isEmpty && group.id == turnGroups.first?.id
                            if hasHeader, let turnIndex = group.turnIndex {
                                turnGroupHeader(
                                    turnIndex: turnIndex,
                                    turnTitle: group.turnTitle,
                                    turnID: group.turnID,
                                    // At the very top the stack's own padding already spaces it.
                                    topPadding: isFirstRun ? 6 : 10
                                )
                            }
                            rows(group.entries, gapBefore: hasHeader || isFirstRun ? 0 : 10)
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

    @ViewBuilder
    private func turnGroupHeader(
        turnIndex: Int, turnTitle: String?, turnID: String?, topPadding: CGFloat
    ) -> some View {
        let label: String = {
            if let turnTitle, !turnTitle.isEmpty {
                return "Turn \(turnIndex) · \(turnTitle)"
            }
            return "Turn \(turnIndex)"
        }()
        if let turnID, !turnID.isEmpty {
            Button {
                actions.scrollToTurn(turnID)
            } label: {
                HStack(spacing: 4) {
                    Text(label)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 2)
                .padding(.top, topPadding)
                .padding(.bottom, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Scroll transcript to Turn \(turnIndex)")
        } else {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 2)
                .padding(.top, topPadding)
                .padding(.bottom, 4)
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: String?, animated: Bool) {
        guard let id else { return }
        // A nested agent's row carries its own id inside its parent's card.
        if animated {
            withAnimation(PCodeMotion.scroll(reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: .top) }
        } else {
            proxy.scrollTo(id, anchor: .top)
        }
    }

    /// A run of rows on one shared surface; `gapBefore` separates it from what's above.
    private func rows(_ entries: [PCodeActivityEntry], gapBefore: CGFloat = 0) -> some View {
        // Only entries the stores can still draw count, so a missing one can't leave its
        // neighbour with square corners.
        let entries = entries.filter(isResolvable)
        return ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
            row(for: entry, position: PCodeActivityRowPosition(index: index, count: entries.count))
                .padding(.top, index == 0 ? gapBefore : 0)
                .id(entry.id)
        }
    }

    private func isResolvable(_ entry: PCodeActivityEntry) -> Bool {
        switch entry.kind {
        case .agent: return agentsStore.agent(for: entry.itemID) != nil
        case .command: return commandsStore.command(for: entry.itemID) != nil
        }
    }

    @ViewBuilder
    private func row(for entry: PCodeActivityEntry, position: PCodeActivityRowPosition) -> some View {
        switch entry.kind {
        case .agent:
            if let agent = agentsStore.agent(for: entry.itemID) {
                agentCard(agent, depth: 0, position: position)
            }
        case .command:
            if let command = commandsStore.command(for: entry.itemID) {
                commandCard(command, position: position)
            }
        }
    }

    private func commandCard(_ item: PCodeInspectorCommandItem, position: PCodeActivityRowPosition) -> some View {
        let isExpanded = expandedCommandIDs.contains(item.id)
        let parentWorkerID: String? = item.parentCallID.isEmpty
            ? nil
            : agentsStore.agent(for: item.parentCallID)?.workerID
        let prominence = PCodeActivityRowProminence.forCommand(
            status: item.status, elapsedSeconds: item.elapsedSeconds)
        return PCodeActivityCard(
            isSelected: selectedEntryID == PCodeActivityEntry.id(command: item.id),
            isNested: false,
            isExpanded: isExpanded,
            position: position,
            tint: prominence.tint
        ) {
            PCodeActivityRowHeader(
                title: item.displayTitle,
                subtitle: nil,
                titleIsCode: true,
                kindSystemImage: "terminal",
                kindLabel: item.isBackgroundJob ? "Background job" : "Command",
                statusLabel: Self.statusLabel(for: item),
                isExpanded: isExpanded,
                prominence: prominence,
                status: { commandStatusIcon(for: item.status) },
                trailing: {
                    if let parentWorkerID, !parentWorkerID.isEmpty {
                        PCodeActivityChip(text: parentWorkerID)
                    }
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
                Button("Show in Transcript") { actions.revealInTranscript(item.id) }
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
        withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
            selectedEntryID = PCodeActivityEntry.id(command: item.id)
            if expandedCommandIDs.contains(item.id) {
                expandedCommandIDs.remove(item.id)
            } else {
                expandedCommandIDs.insert(item.id)
                if item.isRunning {
                    followingTailCommandIDs.insert(item.id)
                    scrollToBottomTokens[item.id, default: 0] &+= 1
                } else {
                    followingTailCommandIDs.remove(item.id)
                }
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
        if !command.parentCallID.isEmpty {
            if state.activityFilter != .commands {
                state.activityFilter = .commands
            }
            includeWorkerCommands = true
        }
        pendingFocusEntryID = nil
        selectedEntryID = PCodeActivityEntry.id(command: targetID)
        if !expandedCommandIDs.contains(targetID) {
            expandedCommandIDs.insert(targetID)
            if command.isRunning {
                followingTailCommandIDs.insert(targetID)
            }
        }
    }

    /// Drop per-agent view state for agents that are gone.
    private func reconcileAgents(for ids: [String]) {
        let validIDs = Set(ids)
        expandedAgentIDs = expandedAgentIDs.intersection(validIDs)
        expandedPromptAgentIDs = expandedPromptAgentIDs.intersection(validIDs)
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
