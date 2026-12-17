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

/// One top-level entry of the Activity list: a root sub-agent (its own sub-agents follow it
/// as outline rows, `PCodeAgentOutline`) or a command.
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
    /// `agents` are the root agents; a nested one is an outline row under its root.
    static func merged(
        agents: [PCodeInspectorAgentItem],
        commands: [PCodeInspectorCommandItem],
        filter: PCodeActivityFilter = .all,
        includeWorkerCommands: Bool = false,
        activeSubtreeAgentIDs: Set<String> = [],
        toolFilter: PCodeActivityToolFilter = .all
    ) -> [PCodeActivityEntry] {
        var entries: [PCodeActivityEntry] = []
        if filter != .commands {
            entries += agents.map {
                PCodeActivityEntry(
                    kind: .agent,
                    itemID: $0.id,
                    // A finished root stays with the active rows while a sub-agent of it runs.
                    isActive: $0.isActive || activeSubtreeAgentIDs.contains($0.id),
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
                let base = includeWorkerCommands
                    ? commands
                    : commands.filter { $0.parentCallID.isEmpty }
                visibleCommands = toolFilter == .all
                    ? base
                    : base.filter { toolFilter.matches($0) }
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

// MARK: - Sub-agent outline

/// The sub-agent tree flattened into rows: each root is followed by its descendants, depth
/// first, so the hierarchy is visible without opening anything.
///
/// A subtree folds away under its parent once nothing in it is running or waiting, and the
/// parent then carries the loudest state it hides. `foldOverrides` (true = folded) is what
/// the user chose instead, and `pinnedOpen` holds agents whose detail is open: a subtree is
/// never folded by default over one of those.
struct PCodeAgentOutline {
    struct Node: Equatable, Sendable {
        let id: String
        let parentID: String?
        let status: PCodeInspectorAgentItem.Status

        var isActive: Bool { status == .running || status == .waiting }
    }

    /// What a subtree holds, loudest last: a question outranks a failure, which outranks
    /// work still running.
    enum Rollup: Int, Comparable, Sendable {
        case settled
        case running
        case failed
        case waiting

        init(_ status: PCodeInspectorAgentItem.Status) {
            switch status {
            case .waiting: self = .waiting
            case .failed: self = .failed
            case .running: self = .running
            case .completed, .cancelled: self = .settled
            }
        }

        static func < (lhs: Rollup, rhs: Rollup) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Row: Identifiable, Equatable, Sendable {
        let agentID: String
        /// 0 for a root.
        let depth: Int
        let isLastSibling: Bool
        /// For each ancestor below the root, nearest last: whether it has a later sibling,
        /// so its parent's rail carries on past this row.
        let ancestorRails: [Bool]
        /// Every agent under this one, shown or not.
        let descendantCount: Int
        /// Its sub-agents are hidden; always false without any.
        let isFolded: Bool
        /// The loudest state among its descendants; nil without any.
        let rollup: Rollup?

        var id: String { agentID }
    }

    private struct Summary {
        var count = 0
        var rollup: Rollup?
        var keepsOpen = false
    }

    private let childrenByParent: [String: [Node]]
    private let nodesByID: [String: Node]

    init(nodes: [Node]) {
        var byID: [String: Node] = [:]
        for node in nodes where byID[node.id] == nil { byID[node.id] = node }
        var children: [String: [Node]] = [:]
        var seen: Set<String> = []
        for node in nodes where seen.insert(node.id).inserted {
            if let parentID = node.parentID, !parentID.isEmpty, byID[parentID] != nil {
                children[parentID, default: []].append(node)
            }
        }
        nodesByID = byID
        childrenByParent = children
    }

    init(agents: [PCodeInspectorAgentItem]) {
        self.init(nodes: agents.map { Node(id: $0.id, parentID: $0.parentAgentID, status: $0.status) })
    }

    /// `rootID`'s row followed by the rows of its unfolded descendants.
    func rows(
        under rootID: String,
        foldOverrides: [String: Bool] = [:],
        pinnedOpen: Set<String> = []
    ) -> [Row] {
        guard let root = nodesByID[rootID] else { return [] }
        var rows: [Row] = []
        // A parent cycle can't be reached from a root, but never loop on bad data.
        var visited: Set<String> = []
        // Each subtree is summed once, however many rows sit above it.
        var summaries: [String: Summary] = [:]
        var inProgress: Set<String> = []

        func summary(of node: Node) -> Summary {
            if let known = summaries[node.id] { return known }
            var result = Summary()
            inProgress.insert(node.id)
            for child in childrenByParent[node.id] ?? [] where !inProgress.contains(child.id) {
                let below = summary(of: child)
                result.count += 1 + below.count
                result.rollup = max(result.rollup ?? .settled, Rollup(child.status), below.rollup ?? .settled)
                result.keepsOpen = result.keepsOpen || below.keepsOpen
                    || child.isActive || pinnedOpen.contains(child.id)
            }
            inProgress.remove(node.id)
            summaries[node.id] = result
            return result
        }

        func visit(_ node: Node, depth: Int, isLast: Bool, rails: [Bool]) {
            guard visited.insert(node.id).inserted else { return }
            let below = summary(of: node)
            let isFolded = below.count > 0
                && (foldOverrides[node.id] ?? !(node.isActive || below.keepsOpen))
            rows.append(Row(
                agentID: node.id,
                depth: depth,
                isLastSibling: isLast,
                ancestorRails: rails,
                descendantCount: below.count,
                isFolded: isFolded,
                rollup: below.count > 0 ? below.rollup : nil))
            guard !isFolded else { return }
            let children = childrenByParent[node.id] ?? []
            for (index, child) in children.enumerated() {
                visit(
                    child,
                    depth: depth + 1,
                    isLast: index == children.count - 1,
                    rails: depth == 0 ? [] : rails + [!isLast])
            }
        }

        visit(root, depth: 0, isLast: true, rails: [])
        return rows
    }

    /// `id` or anything under it is still running or waiting on an answer.
    func isSubtreeActive(_ id: String) -> Bool {
        var stack = [id]
        var seen: Set<String> = []
        while let next = stack.popLast() {
            guard seen.insert(next).inserted, let node = nodesByID[next] else { continue }
            if node.isActive { return true }
            stack += (childrenByParent[next] ?? []).map(\.id)
        }
        return false
    }
}

/// The tree lines in an outline row's gutter: a rail per ancestor that still has siblings
/// below, an elbow into the row, and a stub down towards the row's own first child.
struct PCodeActivityRails: Equatable, Sendable {
    /// Gutter width per level.
    static let indent: CGFloat = 18
    /// Rows deeper than this stop indenting, so a narrow inspector keeps room for titles:
    /// they line up under their ancestor at this depth, on its parent's rail.
    static let maxIndentLevels = 4
    /// From a row's leading edge to the middle of its status mark.
    static let statusCenter: CGFloat = 17

    /// One per gutter column before the elbow's: whether a rail runs through it.
    let passThrough: [Bool]
    /// The row is nested, so an elbow turns into it from the last gutter column.
    let hasElbow: Bool
    /// The elbow's rail carries on to a later sibling.
    let continuesBelow: Bool
    /// The header's vertical middle, where the elbow lands.
    var elbowY: CGFloat
    /// The row's sub-agents follow it, indented: a stub runs from under its status mark to
    /// its bottom.
    let hasChildStub: Bool

    var levels: Int { passThrough.count + (hasElbow ? 1 : 0) }
    var width: CGFloat { CGFloat(levels) * Self.indent }

    init(row: PCodeAgentOutline.Row, elbowY: CGFloat, hasChildStub: Bool) {
        let levels = min(row.depth, Self.maxIndentLevels)
        hasElbow = levels > 0
        // A column keeps its meaning at every depth: column n is the rail of the ancestor at
        // depth n.
        passThrough = hasElbow ? Array(row.ancestorRails.prefix(levels - 1)) : []
        let isCapped = row.depth >= Self.maxIndentLevels
        // Rows past the cap share the last rail, which runs on while any of them follows.
        continuesBelow = !row.isLastSibling
            || row.ancestorRails.dropFirst(max(levels - 1, 0)).contains(true)
            || (isCapped && hasChildStub)
        self.elbowY = elbowY
        self.hasChildStub = hasChildStub && !isCapped
    }
}

struct PCodeActivityRailsShape: Shape {
    let rails: PCodeActivityRails

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let indent = PCodeActivityRails.indent
        let center = PCodeActivityRails.statusCenter
        for (column, isOn) in rails.passThrough.enumerated() where isOn {
            let x = CGFloat(column) * indent + center
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        if rails.hasElbow {
            let x = CGFloat(rails.passThrough.count) * indent + center
            let radius: CGFloat = 4
            let y = rect.minY + rails.elbowY
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: y - radius))
            path.addQuadCurve(to: CGPoint(x: x + radius, y: y), control: CGPoint(x: x, y: y))
            // Stops short of the row's status mark.
            path.addLine(to: CGPoint(x: x + indent - 10, y: y))
            if rails.continuesBelow {
                path.move(to: CGPoint(x: x, y: y - radius))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
        }
        if rails.hasChildStub {
            let x = rails.width + center
            path.move(to: CGPoint(x: x, y: min(rect.maxY, rect.minY + rails.elbowY + 10)))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        return path
    }
}

/// On a row with sub-agents: how many, a chevron that folds them away, and when folded the
/// loudest state among them.
struct PCodeAgentSubtreeChip: View {
    let count: Int
    let isFolded: Bool
    let rollup: PCodeAgentOutline.Rollup?
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    /// Only a folded subtree needs flagging: an open one shows its rows.
    private var tint: Color? {
        guard isFolded else { return nil }
        switch rollup {
        case .waiting: return .orange
        case .failed: return .red
        case .running: return .accentColor
        case .settled, nil: return nil
        }
    }

    static func summary(count: Int, isFolded: Bool, rollup: PCodeAgentOutline.Rollup?) -> String {
        var text = count == 1 ? "1 sub-agent" : "\(count) sub-agents"
        switch rollup {
        case .waiting: text += ", waiting on an answer"
        case .failed: text += ", with a failure"
        case .running: text += ", still running"
        case .settled, nil: break
        }
        return text + (isFolded ? " (hidden)" : "")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 7, weight: .bold))
                    .rotationEffect(.degrees(isFolded ? 0 : 90))
                Image(systemName: "person.2")
                    .font(.system(size: 8.5, weight: .medium))
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(tint ?? Color.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill((tint ?? Color.primary).opacity(colorScheme == .dark ? 0.14 : 0.09))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Self.summary(count: count, isFolded: isFolded, rollup: rollup))
        .accessibilityLabel(Self.summary(count: count, isFolded: false, rollup: rollup))
        .accessibilityValue(isFolded ? "hidden" : "shown")
        .accessibilityHint(isFolded ? "Shows its sub-agents" : "Hides its sub-agents")
    }
}

extension PCodeSessionPane {
    private static let debugActivityPath = ProcessInfo.processInfo.environment["PCODE_DEBUG_ACTIVITY_FILE"]

    /// Test hook, off unless `PCODE_DEBUG_ACTIVITY_FILE` is set: that file's JSON list of
    /// journal records (`transcript.jsonl` lines, such as `ToolStarted` and `WorkerStatus`)
    /// replaces the pane's sub-agents and commands whenever it changes, applied as live
    /// events so unfinished ones stay running. A file that only grew applies just the new
    /// records, so appending `ChildText` simulates a streaming sub-agent. The Activity tab
    /// can then be driven without a model that delegates (the preview runtime doesn't).
    /// Every pane replays the same file, over whatever its host reported.
    func startDebugActivityFeed() {
        guard debugActivityTimer == nil, let path = Self.debugActivityPath, !path.isEmpty else { return }
        var last: Data?
        var applied: [PCodeHostEvent] = []
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data != last,
                  let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { return }
            last = data
            let events = records.compactMap(PCodeHostEventDecoder.decodeJournalRecord)
            MainActor.assumeIsolated {
                var fresh = events[...]
                if events.starts(with: applied) {
                    fresh = events.dropFirst(applied.count)
                } else {
                    self.agentsStore.reset()
                    self.commandsStore.reset()
                }
                self.invalidateDeferredInspectorReplay()
                for event in fresh {
                    self.agentsStore.apply(event)
                    self.commandsStore.apply(event)
                }
                applied = events
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        debugActivityTimer = timer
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
    let isExpanded: Bool
    var position: PCodeActivityRowPosition = .only
    var tint: Color?
    /// An outline row's tree lines; the header and detail sit to the right of them.
    var rails: PCodeActivityRails?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let detail: () -> Detail

    @Environment(\.colorScheme) private var colorScheme
    /// The header as laid out: an open row's title can wrap, which moves its status mark.
    @State private var headerHeight: CGFloat?

    private static var radius: CGFloat { 8 }

    /// The rails with their elbow at the header's measured middle.
    private var placedRails: PCodeActivityRails? {
        guard var rails, let headerHeight else { return rails }
        rails.elbowY = (position.isFirst ? 0 : 0.5) + headerHeight / 2
        return rails
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let indent = rails?.width ?? 0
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
                    .padding(.leading, 10 + indent)
            }
            header()
                .background(GeometryReader { geometry in
                    Color.clear
                        .onAppear { headerHeight = geometry.size.height }
                        .onChange(of: geometry.size.height) { headerHeight = $0 }
                })
                .padding(.leading, indent)
                .background(tint.map { $0.opacity(isDark ? 0.10 : 0.07) } ?? .clear)
            if isExpanded {
                Divider().opacity(0.5).padding(.leading, indent)
                detail()
                    .background(Color.primary.opacity(isDark ? 0.025 : 0.02))
                    .padding(.leading, indent)
            }
        }
        .background(shape.fill(Color.primary.opacity(isDark ? 0.045 : 0.03)))
        .overlay {
            if let rails = placedRails {
                PCodeActivityRailsShape(rails: rails)
                    .stroke(
                        Color.primary.opacity(isDark ? 0.24 : 0.2),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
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
struct PCodeActivityRowHeader<Status: View, Trailing: View, Subtitle: View>: View {
    let title: String
    let subtitle: String?
    /// A command line is set in the code font; an agent's role in the text font.
    let titleIsCode: Bool
    let kindSystemImage: String
    let kindLabel: String
    let statusLabel: String
    let isExpanded: Bool
    var prominence: PCodeActivityRowProminence = .normal
    /// A control of its own beside the trailing labels (an agent's sub-agent chip). It sits
    /// over the row's button rather than in it, so a click on it doesn't open the row.
    var accessory: AnyView?
    @ViewBuilder let status: () -> Status
    @ViewBuilder let trailing: () -> Trailing
    let hasCustomSubtitle: Bool
    @ViewBuilder let subtitleContent: () -> Subtitle
    let action: () -> Void

    @State private var hovered = false

    init(
        title: String,
        subtitle: String?,
        titleIsCode: Bool,
        kindSystemImage: String,
        kindLabel: String,
        statusLabel: String,
        isExpanded: Bool,
        prominence: PCodeActivityRowProminence = .normal,
        accessory: AnyView? = nil,
        @ViewBuilder status: @escaping () -> Status,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder subtitleContent: @escaping () -> Subtitle,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.titleIsCode = titleIsCode
        self.kindSystemImage = kindSystemImage
        self.kindLabel = kindLabel
        self.statusLabel = statusLabel
        self.isExpanded = isExpanded
        self.prominence = prominence
        self.accessory = accessory
        self.status = status
        self.trailing = trailing
        self.hasCustomSubtitle = true
        self.subtitleContent = subtitleContent
        self.action = action
    }

    init(
        title: String,
        subtitle: String?,
        titleIsCode: Bool,
        kindSystemImage: String,
        kindLabel: String,
        statusLabel: String,
        isExpanded: Bool,
        prominence: PCodeActivityRowProminence = .normal,
        accessory: AnyView? = nil,
        @ViewBuilder status: @escaping () -> Status,
        @ViewBuilder trailing: @escaping () -> Trailing,
        action: @escaping () -> Void
    ) where Subtitle == EmptyView {
        self.title = title
        self.subtitle = subtitle
        self.titleIsCode = titleIsCode
        self.kindSystemImage = kindSystemImage
        self.kindLabel = kindLabel
        self.statusLabel = statusLabel
        self.isExpanded = isExpanded
        self.prominence = prominence
        self.accessory = accessory
        self.status = status
        self.trailing = trailing
        self.hasCustomSubtitle = false
        self.subtitleContent = { EmptyView() }
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: Self.spacing) {
                status()
                    .frame(width: 14, height: 14)

                Image(systemName: kindSystemImage)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: hasCustomSubtitle ? 2.5 : 2) {
                    Text(title)
                        .font(titleIsCode
                            ? .system(size: 11.5, design: .monospaced)
                            : .system(size: 12, weight: .medium))
                        .foregroundStyle(prominence.isQuiet && !isExpanded ? .secondary : .primary)
                        .lineLimit(isExpanded && !titleIsCode ? 3 : 1)
                        .truncationMode(.tail)
                    if hasCustomSubtitle {
                        subtitleContent()
                    } else if let subtitle {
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

                if let accessory {
                    // Holds the accessory's place; the one that takes clicks is overlaid below.
                    accessory.fixedSize().hidden()
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: Self.chevronWidth)
            }
            .padding(.leading, 10)
            .padding(.trailing, Self.trailingPadding)
            .padding(.vertical, 5)
            .frame(minHeight: 28)
            .background(Color.primary.opacity(hovered ? 0.03 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(["\(kindLabel): \(title)", statusLabel, subtitle].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue(isExpanded ? "expanded" : "collapsed")
        .accessibilityHint("Shows its details")
        .overlay(alignment: .trailing) {
            if let accessory {
                accessory
                    .fixedSize()
                    .padding(.trailing, Self.trailingPadding + Self.chevronWidth + Self.spacing)
            }
        }
    }

    private static var spacing: CGFloat { 8 }
    private static var chevronWidth: CGFloat { 10 }
    private static var trailingPadding: CGFloat { 9 }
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
    /// The inspector's opaque background; sub-agent reports derive their Markdown theme from it.
    let surfaceBackground: Color?
    /// The session's working directory, which relative paths in sub-agent reports resolve against.
    let sessionDirectory: String?

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    /// The entry last clicked or focused from the transcript (`PCodeActivityEntry.id`).
    @State var selectedEntryID: String?
    /// A focus from the transcript whose agent or command the store doesn't have yet.
    @State private var pendingFocusEntryID: String?

    // Agents (used by the extension in PCodeInspectorAgents.swift).
    @FocusState var focusedReplyAgentID: String?
    @State var expandedAgentIDs: Set<String> = []
    /// Agents whose sub-agent rows the user folded (true) or unfolded (false) by hand; the
    /// rest fold once their subtree settles (`PCodeAgentOutline`).
    @State var subtreeFoldOverrides: [String: Bool] = [:]
    @State var expandedPromptAgentIDs: Set<String> = []
    /// Whether each agent's activity transcript is open, once the user toggled it or it was
    /// shown while live; otherwise it is open exactly while the agent runs.
    @State var activityOpenOverrides: [String: Bool] = [:]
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
        foregroundColor: NSColor? = nil,
        surfaceBackground: Color? = nil,
        sessionDirectory: String? = nil
    ) {
        self.state = state
        self.agentsStore = agentsStore
        self.commandsStore = commandsStore
        self.composer = composer
        self.actions = actions
        self.codeFont = codeFont
        self.foregroundColor = foregroundColor
        self.surfaceBackground = surfaceBackground
        self.sessionDirectory = sessionDirectory
    }

    var isDark: Bool { colorScheme == .dark }

    var resolvedCodeFont: NSFont {
        if let codeFont { return codeFont }
        return PCodeTypography.shared.snapshot.diffCodeNSFont()
    }

    private func entries(outline: PCodeAgentOutline) -> [PCodeActivityEntry] {
        let roots = agentsStore.rootAgents
        return PCodeActivityEntry.merged(
            agents: roots,
            commands: commandsStore.commands,
            filter: state.activityFilter,
            includeWorkerCommands: includeWorkerCommands,
            activeSubtreeAgentIDs: Set(roots.map(\.id).filter(outline.isSubtreeActive)),
            toolFilter: state.activityToolFilter)
    }

    /// Agents whose row must stay in the list: an open detail, and the row last clicked, so
    /// closing a detail doesn't fold its row away under the pointer.
    private var pinnedAgentIDs: Set<String> {
        guard let selected = selectedEntryID, selected.hasPrefix("agent:") else { return expandedAgentIDs }
        return expandedAgentIDs.union([String(selected.dropFirst("agent:".count))])
    }

    /// A top-level entry or one of a root agent's outline rows: what the list draws.
    private enum DisplayRow: Identifiable {
        case agent(PCodeAgentOutline.Row)
        case command(String)

        var id: String {
            switch self {
            case .agent(let row): return PCodeActivityEntry.id(agent: row.agentID)
            case .command(let id): return PCodeActivityEntry.id(command: id)
            }
        }
    }

    /// `entries` with each root agent followed by its unfolded sub-agents. Only entries the
    /// stores can still draw count, so a missing one can't leave its neighbour with square
    /// corners.
    private func displayRows(_ entries: [PCodeActivityEntry], outline: PCodeAgentOutline) -> [DisplayRow] {
        entries.flatMap { entry -> [DisplayRow] in
            switch entry.kind {
            case .agent:
                return outline
                    .rows(under: entry.itemID, foldOverrides: subtreeFoldOverrides, pinnedOpen: pinnedAgentIDs)
                    .map(DisplayRow.agent)
            case .command:
                return commandsStore.command(for: entry.itemID) == nil ? [] : [.command(entry.itemID)]
            }
        }
    }

    private var activeCount: Int {
        PCodeActivityEntry.activeCount(agents: agentsStore.agents, commands: commandsStore.commands)
    }

    private var commandsBadgeCount: Int {
        let includeWorkers = state.activityFilter == .commands && includeWorkerCommands
        return commandsStore.count(for: .all, includeWorkerCommands: includeWorkers)
    }

    private var showToolFilterMenu: Bool {
        guard state.activityFilter != .agents else { return false }
        let includeWorkers = state.activityFilter == .commands && includeWorkerCommands
        let kinds = commandsStore.availableToolKinds(includeWorkerCommands: includeWorkers)
        let servers = commandsStore.availableMCPServers(includeWorkerCommands: includeWorkers)
        return kinds.count > 1
            || servers.count > 1
            || commandsStore.workerCommandsCount > 0
            || (state.activityFilter == .commands && (state.activityToolFilter != .all || includeWorkerCommands))
    }

    var body: some View {
        let outline = PCodeAgentOutline(agents: agentsStore.agents)
        let entries = entries(outline: outline)
        return GeometryReader { geometry in
            VStack(spacing: 0) {
                toolbar(entries: entries, outline: outline)
                    .frame(height: PCodeInspectorFilesTabView.toolbarHeight)
                Divider().opacity(0.6)
                if let composer {
                    // Above the list whatever the filter: the filter is about sub-agents and tools.
                    PCodeInspectorPlanSection(state: state, session: composer, tabHeight: geometry.size.height)
                }
                content(entries: entries, outline: outline)
            }
        }
        .onAppear {
            reconcileAgents(for: agentsStore.agents.map(\.id))
            focusAgent(state.focusedAgentID)
            focusCommand(state.focusedCommandID)
        }
        .onChange(of: state.focusedAgentID) { focusAgent($0) }
        .onChange(of: state.focusedCommandID) { focusCommand($0) }
        .onChange(of: state.activityRevealToken) { _ in
            focusAgent(state.focusedAgentID)
            focusCommand(state.focusedCommandID)
        }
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

    private var toolFilterMenu: some View {
        let effectiveIncludeWorkers = state.activityFilter == .commands && includeWorkerCommands
        let kinds = commandsStore.availableToolKinds(includeWorkerCommands: effectiveIncludeWorkers)
        let servers = commandsStore.availableMCPServers(includeWorkerCommands: effectiveIncludeWorkers)
        let totalCount = commandsStore.count(for: .all, includeWorkerCommands: effectiveIncludeWorkers)
        let activeToolFilter = state.activityFilter == .commands ? state.activityToolFilter : .all
        let isFiltered = activeToolFilter != .all || effectiveIncludeWorkers
        let activeCount = activeToolFilter == .all
            ? totalCount
            : commandsStore.count(for: activeToolFilter, includeWorkerCommands: effectiveIncludeWorkers)

        return Menu {
            Section("Tool Type") {
                Button {
                    withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                        state.activityToolFilter = .all
                    }
                } label: {
                    let title = totalCount > 0 ? "All Tools (\(totalCount))" : "All Tools"
                    if activeToolFilter == .all {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }

                ForEach(PCodeActivityToolKind.allCases, id: \.self) { kind in
                    let filter = PCodeActivityToolFilter.kind(kind)
                    let count = commandsStore.count(for: filter, includeWorkerCommands: effectiveIncludeWorkers)
                    if count > 0 || activeToolFilter == filter {
                        Button {
                            withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                                state.activityFilter = .commands
                                state.activityToolFilter = filter
                            }
                        } label: {
                            let title = count > 0 ? "\(kind.title) (\(count))" : kind.title
                            if activeToolFilter == filter {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Label(title, systemImage: kind.systemImage)
                            }
                        }
                    }
                }
            }

            if servers.count >= 2 {
                Section("MCP Servers") {
                    ForEach(servers, id: \.server) { entry in
                        let filter = PCodeActivityToolFilter.mcpServer(entry.server)
                        Button {
                            withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                                state.activityFilter = .commands
                                state.activityToolFilter = filter
                            }
                        } label: {
                            let title = "\(entry.server) (\(entry.count))"
                            if activeToolFilter == filter {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Label(title, systemImage: "puzzlepiece.extension")
                            }
                        }
                    }
                }
            }

            if commandsStore.workerCommandsCount > 0 || includeWorkerCommands {
                Divider()
                Button {
                    withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                        if state.activityFilter != .commands {
                            state.activityFilter = .commands
                            state.activityToolFilter = .all
                            includeWorkerCommands = true
                        } else {
                            includeWorkerCommands.toggle()
                        }
                    }
                } label: {
                    let title = "Include Sub-agent Tools (\(commandsStore.workerCommandsCount))"
                    if effectiveIncludeWorkers {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }

            if isFiltered {
                Divider()
                Button("Reset Filters") {
                    withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                        state.activityToolFilter = .all
                        includeWorkerCommands = false
                    }
                }
            }
        } label: {
            if activeToolFilter != .all {
                HStack(spacing: 3.5) {
                    Image(systemName: activeToolFilter.systemImage)
                        .font(.system(size: 9.5, weight: .medium))
                    Text(activeToolFilter.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                    if activeCount > 0 {
                        Text("\(activeCount)")
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(Color.accentColor.opacity(0.8))
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Color.accentColor.opacity(0.75))
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(
                    Capsule()
                        .fill(Color.accentColor.opacity(isDark ? 0.18 : 0.12))
                )
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 3) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 10, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(isFiltered ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.6))
                }
                .foregroundStyle(isFiltered ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isFiltered ? Color.accentColor.opacity(isDark ? 0.16 : 0.10) : Color.clear)
                )
                .contentShape(Rectangle())
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(
            activeToolFilter != .all
                ? "Filtered to \(activeToolFilter.title)"
                : (kinds.count > 1 ? "Filter tools by type" : "Filter tools")
        )
        .accessibilityLabel("Filter tools")
        .accessibilityValue(activeToolFilter.title)
    }

    private func toolbar(entries: [PCodeActivityEntry], outline: PCodeAgentOutline) -> some View {
        HStack(spacing: 6) {
            PCodeInspectorSegments(
                segments: [
                    .init(value: PCodeActivityFilter.all, title: PCodeActivityFilter.all.title),
                    .init(
                        value: PCodeActivityFilter.agents, title: PCodeActivityFilter.agents.title,
                        badge: agentsStore.agents.isEmpty ? nil : "\(agentsStore.agents.count)"),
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

            if showToolFilterMenu {
                toolFilterMenu
            }

            if !entries.isEmpty {
                Menu {
                    Button("Expand All") {
                        withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                            for row in displayRows(entries, outline: outline) {
                                switch row {
                                case .agent(let agent):
                                    expandedAgentIDs.insert(agent.agentID)
                                case .command(let id):
                                    expandedCommandIDs.insert(id)
                                }
                            }
                        }
                    }
                    Button("Collapse All") {
                        withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                            for row in displayRows(entries, outline: outline) {
                                switch row {
                                case .agent(let agent):
                                    expandedAgentIDs.remove(agent.agentID)
                                case .command(let id):
                                    expandedCommandIDs.remove(id)
                                }
                            }
                        }
                    }
                    if agentsStore.agents.count > agentsStore.rootAgents.count {
                        Divider()
                        Button("Show All Sub-agents") {
                            withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                                for agent in agentsStore.agents { subtreeFoldOverrides[agent.id] = false }
                            }
                        }
                        Button("Hide Finished Sub-agents") {
                            withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                                // Subtrees folded by hand stay folded.
                                subtreeFoldOverrides = subtreeFoldOverrides.filter(\.value)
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
    private func content(entries: [PCodeActivityEntry], outline: PCodeAgentOutline) -> some View {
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
                            rows(activeEntries, outline: outline)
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
                            rows(group.entries, outline: outline, gapBefore: hasHeader || isFirstRun ? 0 : 10)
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
                    // Defer one tick so filter resets (e.g. widening `activityToolFilter`) mount
                    // the target row in `LazyVStack` before scrolling.
                    DispatchQueue.main.async {
                        scroll(proxy, to: selectedEntryID, animated: true)
                    }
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
        if animated {
            withAnimation(PCodeMotion.scroll(reduceMotion: reduceMotion)) { proxy.scrollTo(id, anchor: .top) }
        } else {
            proxy.scrollTo(id, anchor: .top)
        }
    }

    /// A run of rows on one shared surface; `gapBefore` separates it from what's above.
    private func rows(
        _ entries: [PCodeActivityEntry], outline: PCodeAgentOutline, gapBefore: CGFloat = 0
    ) -> some View {
        let rows = displayRows(entries, outline: outline)
        return ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            self.row(for: row, position: PCodeActivityRowPosition(index: index, count: rows.count))
                .padding(.top, index == 0 ? gapBefore : 0)
                .id(row.id)
        }
    }

    @ViewBuilder
    private func row(for row: DisplayRow, position: PCodeActivityRowPosition) -> some View {
        switch row {
        case .agent(let outlineRow):
            if let agent = agentsStore.agent(for: outlineRow.agentID) {
                agentCard(agent, row: outlineRow, position: position)
            }
        case .command(let id):
            if let command = commandsStore.command(for: id) {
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
        let helpText: String = {
            if item.isShell {
                return Self.fullCommand(item)
            }
            if let subtitle = item.displaySubtitle {
                return "\(item.displayTitle) — \(subtitle)"
            }
            return item.displayTitle
        }()
        return PCodeActivityCard(
            isSelected: selectedEntryID == PCodeActivityEntry.id(command: item.id),
            isExpanded: isExpanded,
            position: position,
            tint: prominence.tint
        ) {
            PCodeActivityRowHeader(
                title: item.displayTitle,
                subtitle: item.displaySubtitle,
                titleIsCode: item.titleIsCode,
                kindSystemImage: item.kindSystemImage,
                kindLabel: item.kindAccessibilityLabel,
                statusLabel: Self.statusLabel(for: item),
                isExpanded: isExpanded,
                prominence: prominence,
                status: { commandStatusIcon(for: item.status) },
                trailing: {
                    if let parentWorkerID, !parentWorkerID.isEmpty {
                        PCodeActivityChip(text: parentWorkerID)
                    }
                    if item.isShell && item.isBackgroundJob {
                        PCodeActivityChip(text: "BG")
                    }
                    if item.isShell, let code = item.exitCode, code != 0 {
                        PCodeActivityChip(text: "exit \(code)", tint: item.status == .failed ? .red : .orange)
                    }
                    commandElapsedLabel(for: item)
                },
                action: { toggleCommand(item) }
            )
            // The title is cut to one line: hovering shows the whole command/call, and the menu copies it.
            .help(helpText)
            .contextMenu {
                Button("Show in Transcript") { actions.revealInTranscript(item.id) }
                if item.isShell {
                    Button("Copy Command") { actions.copyToClipboard(Self.fullCommand(item)) }
                } else {
                    let formattedArgs = PCodeInspectorCommandsStore.formattedArguments(
                        item.arguments, unwrapMCPCall: item.isMCPProxyCall
                    )
                    if !formattedArgs.isEmpty {
                        Button("Copy Arguments") { actions.copyToClipboard(formattedArgs) }
                    }
                }
                let outputText = resolvedSpilledCommandOutputs[item.id] ?? item.output
                if !outputText.isEmpty {
                    Button(item.isShell ? "Copy Output" : "Copy Result") {
                        actions.copyToClipboard(outputText)
                    }
                }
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
        if state.focusedAgentID != nil {
            state.focusedAgentID = nil
        }
    }

    private var emptyState: some View {
        let (icon, title, detail, canResetFilter): (String, String, String, Bool) = {
            switch state.activityFilter {
            case .all:
                return ("bolt.horizontal", "No activity yet",
                        "Sub-agents, shell commands, and MCP tools the session runs appear here, live.", false)
            case .agents:
                return ("person.2", "No sub-agents",
                        "Sub-agents appear here when the model delegates a task.", false)
            case .commands:
                switch state.activityToolFilter {
                case .all:
                    return ("wrench.and.screwdriver", "No tools yet",
                            "Shell commands, MCP calls, and other external tools appear here with live output.", false)
                case .kind(.shell):
                    return ("terminal", "No shell commands",
                            "Shell commands and background jobs appear here with live output.", true)
                case .kind(.mcp):
                    return ("puzzlepiece.extension", "No MCP calls",
                            "MCP server searches and tool calls appear here with inputs and results.", true)
                case .kind(.other):
                    return ("wrench.and.screwdriver", "No other tools",
                            "Web searches, code runs, workflows, and extension tools appear here.", true)
                case .mcpServer(let server):
                    return ("puzzlepiece.extension", "No \(server) calls",
                            "Calls to the \(server) MCP server appear here.", true)
                }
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
            if canResetFilter && (!commandsStore.mainSessionCommands.isEmpty || (includeWorkerCommands && !commandsStore.commands.isEmpty)) {
                Button("Show All Tools") {
                    withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                        state.activityToolFilter = .all
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Focus from the transcript

    /// A sub-agent card in the transcript was opened: select it, open it, and unfold the
    /// agents above it so its row is in the list.
    private func focusAgent(_ targetID: String?) {
        guard let targetID else { return }
        guard agentsStore.agents.contains(where: { $0.id == targetID }) else {
            pendingFocusEntryID = PCodeActivityEntry.id(agent: targetID)
            return
        }
        pendingFocusEntryID = nil
        selectedEntryID = PCodeActivityEntry.id(agent: targetID)
        expandedAgentIDs.insert(targetID)
        for ancestorID in agentsStore.ancestorIDs(of: targetID) {
            // The open target pins them; only a fold made by hand is in its way.
            subtreeFoldOverrides[ancestorID] = nil
        }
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
        if state.activityFilter == .commands && !state.activityToolFilter.matches(command) {
            state.activityToolFilter = .all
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
        subtreeFoldOverrides = subtreeFoldOverrides.filter { validIDs.contains($0.key) }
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
