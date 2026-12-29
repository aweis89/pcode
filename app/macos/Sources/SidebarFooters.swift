import AppKit
import SwiftUI

/// How far Read is open. A level names what stays in view above it, not a height, so Read keeps
/// filling the rest as sessions start, finish and are read.
enum SidebarReadLevel: Int, CaseIterable {
    /// Beside every row of the list (which ends in Unread) and of Running.
    case belowRunning = 1
    /// Over Running, which shrinks to its one line, with every row of the list still in view.
    case belowList
    /// Over the list too, as far as Read goes.
    case full

    /// Fewer rows than this aren't worth stopping at.
    static let minimumRows = 4
    /// Heights closer than this are one stop: a press has to visibly do something.
    private static let minimumStep: CGFloat = 22

    /// What Read shares the sidebar with.
    struct Room {
        let total: CGFloat
        let list: CGFloat
        /// As for `RunningTray.RowCount`: nil with nothing running, 0 while folded.
        let runningRows: Int?
        /// Read's height with all its rows in view.
        let read: CGFloat

        var full: CGFloat {
            SidebarFooterLayout.maxResizableFooterHeight(
                totalHeight: total, footerIdeal: read, hasMiddle: runningRows != nil, listIdeal: list)
        }

        /// The least Read opens to: a few rows, or all of them.
        private var enough: CGFloat {
            min(read, SidebarFooterLayout.trayHeaderHeight + RunningTray.rowsHeight(minimumRows))
        }

        /// What `level` leaves for Read, however little.
        private func space(_ level: SidebarReadLevel) -> CGFloat {
            switch level {
            case .belowRunning: total - list - (runningRows.map { RunningTray.idealHeight($0) } ?? 0)
            case .belowList: total - list - (runningRows == nil ? 0 : RunningTray.lineHeight)
            case .full: full
            }
        }

        /// Read's height at `level`. Once open it holds on to a few rows when what is above grows,
        /// rather than going on to the next level: a new reply must not make Read cover Unread.
        func height(_ level: SidebarReadLevel) -> CGFloat {
            min(max(space(level), enough), full)
        }

        /// The levels a press can stop at.
        private var stops: [SidebarReadLevel] {
            SidebarReadLevel.allCases.filter { $0 == .full || space($0) >= enough - 0.5 }
        }

        /// The level one press up from `height`, which the user may have dragged to.
        func level(above height: CGFloat) -> SidebarReadLevel {
            stops.first { self.height($0) > height + minimumStep } ?? .full
        }

        /// The level one press down, or nil to fold.
        func level(below height: CGFloat) -> SidebarReadLevel? {
            let lower = stops.filter { self.height($0) < height - minimumStep }
            // Of levels that are as high for now, the one that keeps more in view later.
            return lower.last.flatMap { last in
                lower.first { self.height(last) - self.height($0) < minimumStep }
            }
        }
    }

    /// Plain-language description of this level for VoiceOver labels and announcements.
    var accessibilityDescription: String {
        switch self {
        case .belowRunning: return "below running sessions"
        case .belowList: return "below session list"
        case .full: return "full height"
        }
    }

    /// VoiceOver value describing the Read tray's current expansion state and level.
    static func accessibilityValue(
        collapsed: Bool,
        level: SidebarReadLevel,
        hasCustomHeight: Bool,
        renderedHeight: CGFloat? = nil
    ) -> String {
        if collapsed { return "Collapsed" }
        if hasCustomHeight {
            if let renderedHeight, renderedHeight > 0 {
                return "Expanded, custom height, \(Int(renderedHeight.rounded())) points"
            }
            return "Expanded, custom height"
        }
        return "Expanded, \(level.accessibilityDescription)"
    }

    /// State transitions for Read tray level stepping, folding, and fork-link reveals.
    /// Collapsing or revealing clears any temporary custom drag height so reopening uses
    /// the intended level instead of snapping back to a stale dragged height.
    struct TrayState: Equatable {
        var level: SidebarReadLevel
        var customHeight: Double
        var collapsed: Bool

        mutating func transition(to nextLevel: SidebarReadLevel?) {
            if let nextLevel {
                level = nextLevel
            }
            customHeight = 0
            collapsed = nextLevel == nil
        }

        mutating func reopenForReveal() {
            customHeight = 0
            collapsed = false
        }
    }

    /// Whether a bottom tray should show a subtle persistent resize grip along its top edge.
    /// Read already has always-visible step chevrons; Done shows a persistent grip whenever
    /// it is open and resizable so resizing is discoverable without hovering a thin strip.
    static func showsPersistentResizeGrip(canResize: Bool, hasStepControls: Bool) -> Bool {
        canResize && !hasStepControls
    }

    @MainActor
    static func announceLevelChange(
        title: String,
        collapsed: Bool,
        level: SidebarReadLevel
    ) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let app = NSApp else { return }
        let value = accessibilityValue(collapsed: collapsed, level: level, hasCustomHeight: false)
        let element: Any = app.keyWindow ?? app
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "\(title), \(value)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }
}

/// The session list with pinned bottom sections (Running above Done in To Do or Read in
/// Status, or Archived in other views).
///
/// The bottom footer takes up to half the sidebar automatically (or `footerCustomHeight`
/// when dragged by the user), never growing past its own content. Any middle tray (Running)
/// floats directly on top of the bottom footer, leaving open space beneath the top list when
/// both fit. When they overflow it takes as many whole rows as its share of the room holds, and
/// the list gets the rest (`RunningTray`).
struct SidebarFooterLayout: Layout {
    var footerMaxFraction: CGFloat = 0.5
    var footerCustomHeight: CGFloat? = nil
    /// Set while Read is open. Without a `footerCustomHeight` it gives Read's height, and Running
    /// gives up its rows before the list does.
    var readLevel: SidebarReadLevel? = nil

    static let trayHeaderHeight: CGFloat = 31
    static let minimumTopHeight: CGFloat = 80
    /// Extra top budget preserved when the Running tray is also visible above Done.
    static let minimumTopHeightWithMiddle: CGFloat = 140
    static let minimumResizableFooterHeight: CGFloat = 76
    /// Compact footer bars (collapsed Done or Archived) always keep their natural height.
    static let compactFooterBarMaxHeight: CGFloat = 40
    /// Compact middle tray bars (collapsed Running) keep their natural height when space permits.
    static let compactMiddleBarMaxHeight: CGFloat = 32

    struct Heights: Equatable {
        let list: CGFloat
        let middle: CGFloat
        let footer: CGFloat
    }

    static func maxResizableFooterHeight(
        totalHeight: CGFloat,
        footerIdeal: CGFloat,
        hasMiddle: Bool = false,
        listIdeal: CGFloat = .infinity
    ) -> CGFloat {
        guard totalHeight > 0 else { return 0 }
        let desiredTop = hasMiddle ? minimumTopHeightWithMiddle : minimumTopHeight
        let neededTop = listIdeal + (hasMiddle ? RunningTray.lineHeight : 0)
        let reservedTop = min(desiredTop, neededTop, totalHeight * (hasMiddle ? 0.35 : 0.25))
        return min(footerIdeal, max(0, totalHeight - reservedTop))
    }

    /// Resolve a user-initiated tray height resize (drag, arrow keys, or VoiceOver).
    /// Returns `nil` to clear the custom height back to the automatic one (half the sidebar
    /// unless given) when the content already fits inside it and the user drags up to full content.
    static func resolvedCustomFooterHeight(
        proposed: CGFloat,
        totalHeight: CGFloat,
        footerIdeal: CGFloat,
        hasMiddle: Bool = false,
        listIdeal: CGFloat = .infinity,
        automaticHeight: CGFloat? = nil
    ) -> CGFloat? {
        let maxFooter = maxResizableFooterHeight(
            totalHeight: totalHeight, footerIdeal: footerIdeal, hasMiddle: hasMiddle, listIdeal: listIdeal
        )
        guard maxFooter >= minimumResizableFooterHeight else { return nil }
        if totalHeight > 0, footerIdeal <= (automaticHeight ?? totalHeight * 0.5) + 0.5, proposed >= footerIdeal - 0.5 {
            return nil
        }
        return min(max(proposed, minimumResizableFooterHeight), maxFooter)
    }

    static func resolveHeights(
        totalHeight: CGFloat,
        listIdeal: CGFloat,
        runningRows: Int?,
        footerIdeal: CGFloat,
        footerMaxFraction: CGFloat = 0.5,
        footerCustomHeight: CGFloat? = nil,
        readLevel: SidebarReadLevel? = nil
    ) -> Heights {
        guard totalHeight > 0 else { return Heights(list: 0, middle: 0, footer: 0) }
        let hasMiddle = runningRows != nil
        let footerHeight: CGFloat
        if let custom = footerCustomHeight, footerIdeal > minimumResizableFooterHeight {
            let maxFooter = maxResizableFooterHeight(
                totalHeight: totalHeight, footerIdeal: footerIdeal, hasMiddle: hasMiddle,
                listIdeal: readLevel == nil ? .infinity : listIdeal
            )
            if maxFooter >= minimumResizableFooterHeight {
                footerHeight = min(max(custom, minimumResizableFooterHeight), maxFooter)
            } else {
                let autoCap = max(totalHeight * footerMaxFraction, min(footerIdeal, compactFooterBarMaxHeight))
                footerHeight = min(footerIdeal, max(0, autoCap))
            }
        } else if let readLevel {
            footerHeight = SidebarReadLevel.Room(
                total: totalHeight, list: listIdeal, runningRows: runningRows, read: footerIdeal
            ).height(readLevel)
        } else {
            let autoCap = max(totalHeight * footerMaxFraction, min(footerIdeal, compactFooterBarMaxHeight))
            footerHeight = min(footerIdeal, max(0, autoCap))
        }
        let clampedFooter = min(max(0, footerHeight), totalHeight)
        let remaining = totalHeight - clampedFooter
        guard let runningRows else {
            return Heights(list: remaining, middle: 0, footer: clampedFooter)
        }
        let middleIdeal = RunningTray.idealHeight(runningRows)
        let middleHalf = remaining / 2
        let middleFloor = min(middleIdeal, compactMiddleBarMaxHeight, remaining)
        let middleHeight: CGFloat
        if readLevel != nil, footerCustomHeight == nil {
            middleHeight = min(middleIdeal, max(middleFloor, remaining - listIdeal))
        } else if middleIdeal > middleHalf {
            middleHeight = max(middleFloor, min(middleIdeal, remaining - min(listIdeal, middleHalf)))
        } else {
            middleHeight = middleIdeal
        }
        let clampedMiddle = min(max(0, RunningTray.idealHeight(runningRows, in: middleHeight)), remaining)
        return Heights(list: remaining - clampedMiddle, middle: clampedMiddle, footer: clampedFooter)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let width = proposal.width, let height = proposal.height { return CGSize(width: width, height: height) }
        let ideals = subviews.map { $0.sizeThatFits(.init(width: proposal.width, height: nil)) }
        return proposal.replacingUnspecifiedDimensions(by: CGSize(
            width: ideals.map(\.width).max() ?? 0, height: ideals.map(\.height).reduce(0, +)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 || subviews.count == 3 else { return }
        let unbounded = ProposedViewSize(width: bounds.width, height: nil)
        let list = subviews[0]
        let middle = subviews.count == 3 ? subviews[1] : nil
        let footer = subviews[subviews.count - 1]
        let runningRows = middle.map { $0[RunningTray.RowCount.self] }
        let footerIdeal = footer.sizeThatFits(unbounded).height
        let listIdeal = middle != nil || readLevel != nil ? list.sizeThatFits(unbounded).height : 0
        let heights = Self.resolveHeights(
            totalHeight: bounds.height,
            listIdeal: listIdeal,
            runningRows: runningRows,
            footerIdeal: footerIdeal,
            footerMaxFraction: footerMaxFraction,
            footerCustomHeight: footerCustomHeight,
            readLevel: readLevel
        )
        list.place(at: bounds.origin, proposal: .init(width: bounds.width, height: heights.list))
        if let middle {
            middle.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + heights.list),
                proposal: .init(width: bounds.width, height: heights.middle))
        }
        footer.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + heights.list + heights.middle),
            proposal: .init(width: bounds.width, height: heights.footer))
    }
}

struct SidebarHeaderSteps {
    let canExpand: Bool
    let accessibilityValue: String
    let expandLabel: String
    let collapseLabel: String
    let expand: () -> Void
    let collapse: () -> Void
}

/// The title line of a bottom tray.
struct SidebarSectionHeader<Icon: View>: View {
    let title: String
    let count: Int
    /// Unread sessions in here, which folding would otherwise hide.
    var unread = 0
    /// The count pulses each time this changes.
    var arrivals = 0
    @Binding var collapsed: Bool
    var height: CGFloat = 28
    /// Opens and folds a level at a time, in place of the fold arrow.
    var steps: SidebarHeaderSteps?
    @ViewBuilder var icon: (_ hovering: Bool) -> Icon
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var arrowWidth: CGFloat { 10 }

    var body: some View {
        HStack(spacing: 0) {
            accessibleFoldButton
            if let steps {
                // Expand keeps its place at the end, where folded Read has it alone.
                if !collapsed {
                    SidebarStepButton(
                        symbol: "chevron.down",
                        label: steps.collapseLabel,
                        help: "Show Less of \(title)",
                        accessibilityValue: steps.accessibilityValue,
                        action: steps.collapse
                    )
                }
                SidebarStepButton(
                    symbol: "chevron.up",
                    label: steps.expandLabel,
                    help: "Show More of \(title)",
                    accessibilityValue: steps.accessibilityValue,
                    action: steps.expand
                )
                    .disabled(!steps.canExpand)
                    .padding(.trailing, 14 - (SidebarStepButton.width - Self.arrowWidth) / 2)
            }
        }
        .frame(height: height)
    }

    @ViewBuilder
    private var accessibleFoldButton: some View {
        let base = foldButton
            .accessibilityLabel("\(title), \(count) sessions" + (unread > 0 ? ", \(unread) unread" : ""))
            .accessibilityValue(steps?.accessibilityValue ?? (collapsed ? "Collapsed" : "Expanded"))
        if let steps {
            base.accessibilityAdjustableAction { direction in
                switch direction {
                case .increment:
                    if steps.canExpand { steps.expand() }
                case .decrement:
                    if !collapsed { steps.collapse() }
                @unknown default:
                    break
                }
            }
        } else {
            base
        }
    }

    private var foldButton: some View {
        Button { collapsed.toggle() } label: {
            HStack(spacing: 6) {
                HStack(spacing: SidebarLayout.rowStatusGap) {
                    icon(hovering).frame(width: SidebarLayout.rowStatusSlot)
                    Text(title)
                        .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                }
                Text(count, format: .number).monospacedDigit()
                    .foregroundStyle(Color.secondary.opacity(0.7))
                    .contentTransition(.identity) // The old number would blur into the new one.
                    .phaseAnimator(reduceMotion ? [false] : [false, true], trigger: arrivals) { label, lit in
                        label.brightness(lit ? 0.25 : 0).scaleEffect(lit ? 1.25 : 1)
                    } animation: { lit in
                        .easeOut(duration: Motion.scaled(Motion.countPulseDuration * (lit ? 0.35 : 0.65)))
                    }
                if unread > 0 {
                    UnreadDot(size: 6)
                }
                Spacer(minLength: 0)
                if steps == nil {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                        .frame(width: Self.arrowWidth)
                }
            }
            .font(.system(size: 12, weight: .medium))
            // The icon and title sit in the columns of a session row's.
            .padding(.leading, 11)
            .padding(.trailing, steps == nil ? 14 : 0)
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(collapsed ? "Show" : "Hide") \(title.lowercased()) sessions")
    }
}

/// One of the two arrows that open and fold a tray a level at a time.
private struct SidebarStepButton: View {
    static let width: CGFloat = 22

    let symbol: String
    let label: String
    let help: String
    let accessibilityValue: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(hovering && isEnabled ? Color.primary.opacity(0.9) : Color.secondary)
                .opacity(isEnabled ? 1 : 0.35)
                .frame(width: Self.width)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityValue(accessibilityValue)
    }
}

extension View {
    /// Draws a line along the bottom of a scroll view while rows continue below it. With
    /// everything in view, the space above the next section separates them well enough.
    func sidebarOverflowLine(enabled: Bool) -> some View {
        modifier(SidebarOverflowLine(enabled: enabled))
    }
}

/// Keeps the scroll state to itself, so scrolling never redraws the rows.
private struct SidebarOverflowLine: ViewModifier {
    let enabled: Bool
    @State private var overflows = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height - geometry.visibleRect.maxY > 1
            } action: { _, below in
                overflows = below
            }
            .overlay(alignment: .bottom) {
                if enabled && overflows {
                    Divider().allowsHitTesting(false)
                }
            }
    }
}

/// The top edge of a group of sessions: a line with the group's actions and fold arrow at its
/// end. The rows' icons say what they are, so it only names them while they are folded away:
/// then it is a plain row like the Read tray's, its icon and name in the columns of a session's.
struct SidebarSectionEdge<Icon: View, Controls: View>: View {
    let kind: SidebarFlatSectionKind
    let count: Int
    /// Unread sessions in here, which folding would otherwise hide.
    var unread = 0
    @Binding var collapsed: Bool
    /// Less inside the list, whose own margins make up the difference.
    var leadingInset: CGFloat = 14
    var trailingInset: CGFloat = 14
    @ViewBuilder var icon: () -> Icon
    @ViewBuilder var controls: () -> Controls
    @State private var hovering = false

    private var help: String { "\(collapsed ? "Show" : "Hide") \(kind.title.lowercased()) sessions" }

    var body: some View {
        // The margins belong to the buttons, so the whole line but its actions folds.
        HStack(spacing: 0) {
            Button { collapsed.toggle() } label: {
                HStack(spacing: 6) {
                    if collapsed {
                        HStack(spacing: SidebarLayout.rowStatusGap) {
                            icon().frame(width: SidebarLayout.rowStatusSlot, height: SidebarLayout.rowStatusSlot)
                            Text(kind.title)
                                .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                        }
                        Text(count, format: .number).monospacedDigit()
                            .foregroundStyle(Color.secondary.opacity(0.7))
                        if unread > 0 { UnreadDot(size: 6) }
                        Spacer(minLength: 0)
                    } else {
                        Rectangle()
                            .fill(Color(nsColor: .separatorColor))
                            .frame(height: 1)
                        Text(count, format: .number).monospacedDigit()
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.secondary.opacity(hovering ? 1 : 0.7))
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                // A session row's icon starts a little left of the lines.
                .padding(.leading, collapsed ? leadingInset - 3 : leadingInset)
                .padding(.trailing, 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel("\(kind.title), \(count) sessions" + (unread > 0 ? ", \(unread) unread" : ""))
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            controls()
            Button { collapsed.toggle() } label: {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                    .frame(width: 10)
                    .padding(.leading, 8)
                    .padding(.trailing, trailingInset)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            // The line beside it is the same control.
            .accessibilityHidden(true)
        }
        .frame(height: collapsed ? 28 : 22)
        .onHover { hovering = $0 }
    }
}

/// Shows every running session at once, or goes back to the sessions that were open.
struct RunningGridButton: View {
    static let width: CGFloat = 20
    @ObservedObject var workspace: Workspace
    @State private var hovering = false

    var body: some View {
        let open = workspace.runningGrid != nil
        let empty = !open && workspace.gridRows.isEmpty
        Button { workspace.toggleRunningGrid() } label: {
            Image(systemName: open ? "square.grid.2x2.fill" : "square.grid.2x2")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(open ? Color.accentColor : hovering ? Color.primary.opacity(0.9) : .secondary)
                .frame(width: Self.width, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .disabled(empty)
        .help(open ? "Close the grid (Esc)" : empty ? "Sessions running in a plain terminal can’t be shown here" : "Show all running sessions")
        .accessibilityLabel(open ? "Close running sessions grid" : "Show all running sessions")
    }
}

/// Holds the latest sidebar footer container height without triggering SwiftUI invalidations
/// while the bottom tray is collapsed or absent.
final class SidebarHeightCache {
    var height: CGFloat = 0
    /// All the list's rows.
    var list: CGFloat = 0
}

/// The section pinned below the list so its sessions stay out of the way: Done in To Do, Read
/// in Status.
/// Opened, Done takes up to half the sidebar and Read what its level gives it
/// (`SidebarReadLevel`), until the top edge is dragged to resize it.
struct TrayFooter<Content: View, FoldedRow: View>: View {
    private var headerHeight: CGFloat { SidebarFooterLayout.trayHeaderHeight }

    let kind: SidebarFlatSectionKind
    let count: Int
    let unread: Int
    /// Rows that have visibly moved here (`SidebarReadMove`).
    let arrivals: Int
    /// Row key that just arrived from Unread, when `kind == .read`.
    var arrivedKey: String? = nil
    /// Currently selected session row key, to reveal an active arrival in expanded Read.
    var selectedRowKey: String? = nil
    let hasRunningTray: Bool
    /// Changes when a fork link or keyboard navigation asks to see the session it selected.
    let revealSignal: Int
    @Binding var collapsed: Bool
    @Binding var customHeight: Double
    let containerHeight: CGFloat
    /// Read's level and what it is up against; nil for Done, which only opens and folds.
    var levels: Levels?
    let onResizeStateChange: (Bool) -> Void
    @ViewBuilder var content: () -> Content
    /// The row left in view while the tray is folded, if any.
    @ViewBuilder var foldedRow: () -> FoldedRow
    @State private var resizeHovered = false
    @State private var dragStartHeight: CGFloat?
    @State private var renderedHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var userScrolling = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct Levels {
        @Binding var level: SidebarReadLevel
        let listHeight: CGFloat
        let runningRows: Int?
        /// The heights as they are now, also while Read is folded.
        let measured: SidebarHeightCache
    }

    private var footerIdealHeight: CGFloat { headerHeight + contentHeight }
    private var listIdeal: CGFloat { levels?.listHeight ?? .infinity }

    /// Opens Read at `level`, dropping any dragged height, or folds it.
    private func open(at level: SidebarReadLevel?) {
        guard let levels else {
            collapsed = level == nil
            return
        }
        var state = SidebarReadLevel.TrayState(
            level: levels.level,
            customHeight: customHeight,
            collapsed: collapsed
        )
        state.transition(to: level)
        levels.level = state.level
        customHeight = state.customHeight
        collapsed = state.collapsed
        SidebarReadLevel.announceLevelChange(
            title: kind.title,
            collapsed: state.collapsed,
            level: state.level
        )
    }

    private var steps: SidebarHeaderSteps? {
        guard let levels else { return nil }
        let currentRoom = room(levels)
        let nextUp = currentRoom.level(above: collapsed ? 0 : renderedHeight)
        let nextDown = currentRoom.level(below: renderedHeight)
        let value = SidebarReadLevel.accessibilityValue(
            collapsed: collapsed,
            level: levels.level,
            hasCustomHeight: customHeight > 0,
            renderedHeight: renderedHeight
        )
        let expandLabel = "Show more of \(kind.title), \(nextUp.accessibilityDescription)"
        let collapseLabel = nextDown.map { "Show less of \(kind.title), \($0.accessibilityDescription)" }
            ?? "Collapse \(kind.title)"
        return SidebarHeaderSteps(
            canExpand: collapsed || renderedHeight < maxAllowedHeight - 1,
            accessibilityValue: value,
            expandLabel: expandLabel,
            collapseLabel: collapseLabel,
            expand: { open(at: room(levels).level(above: collapsed ? 0 : renderedHeight)) },
            collapse: { open(at: room(levels).level(below: renderedHeight)) }
        )
    }

    private func room(_ levels: Levels) -> SidebarReadLevel.Room {
        SidebarReadLevel.Room(
            total: levels.measured.height, list: levels.measured.list, runningRows: levels.runningRows,
            // Folded, its rows aren't there to measure.
            read: collapsed ? headerHeight + RunningTray.rowsHeight(count) : footerIdealHeight)
    }

    private var maxAllowedHeight: CGFloat {
        guard containerHeight > 0 else { return footerIdealHeight }
        return SidebarFooterLayout.maxResizableFooterHeight(
            totalHeight: containerHeight,
            footerIdeal: footerIdealHeight,
            hasMiddle: hasRunningTray,
            listIdeal: listIdeal
        )
    }

    private var canResize: Bool {
        !collapsed && footerIdealHeight > SidebarFooterLayout.minimumResizableFooterHeight + 1
            && maxAllowedHeight > SidebarFooterLayout.minimumResizableFooterHeight + 1
    }

    private var resizeCursorDirection: SidebarLayout.FolderResizeCursorDirection {
        let minHeight = SidebarFooterLayout.minimumResizableFooterHeight
        let atBottom = renderedHeight <= minHeight + 1
        let atTop = renderedHeight >= maxAllowedHeight - 1
        if atTop && !atBottom { return .downOnly }
        if atBottom && !atTop { return .upOnly }
        return .both
    }

    /// Does nothing unless the selected row is in here. Two hops: the drawer takes its height
    /// from its content once that is measured.
    private func revealSelected(
        in proxy: ScrollViewProxy,
        animated: Bool = false,
        respectingUserDrag: Bool = false
    ) {
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                if respectingUserDrag, userScrolling || dragStartHeight != nil { return }
                if animated {
                    withAnimation(.easeOut(duration: Motion.scaled(Motion.readArrivalDuration))) {
                        proxy.scrollTo(SidebarScrollTarget.selectedRowID)
                    }
                } else {
                    proxy.scrollTo(SidebarScrollTarget.selectedRowID)
                }
            }
        }
    }

    private func applyResize(_ proposed: CGFloat) {
        let resolved = SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: proposed,
            totalHeight: containerHeight > 0 ? containerHeight : max(renderedHeight, footerIdealHeight),
            footerIdeal: footerIdealHeight,
            hasMiddle: hasRunningTray,
            listIdeal: listIdeal,
            automaticHeight: levels.map { room($0).height($0.level) }
        )
        customHeight = Double(resolved ?? 0)
    }

    var body: some View {
        let resizeActive = canResize && (resizeHovered || dragStartHeight != nil)
        let showsPersistentGrip = SidebarReadLevel.showsPersistentResizeGrip(
            canResize: canResize,
            hasStepControls: levels != nil
        )
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    // Marks the edge that resizes an open drawer. Always 1pt tall, so neither
                    // opening it nor hovering the handle shifts the header.
                    Rectangle()
                        .fill(collapsed ? Color.clear : Color(nsColor: .separatorColor))
                        .frame(height: 1)
                    SidebarSectionHeader(
                        title: kind.title, count: count, unread: unread, arrivals: arrivals,
                        collapsed: levels == nil ? $collapsed : Binding(
                            get: { collapsed }, set: { $0 ? open(at: nil) : steps?.expand() }),
                        height: 30, steps: steps
                    ) { hovering in
                        let opacity = hovering ? 0.95 : (colorScheme == .dark ? 0.78 : 0.85)
                        Image(systemName: kind == .done ? "checkmark.circle.fill" : SidebarRowLayout.markReadSymbol)
                            .font(.system(size: kind == .done ? 13 : 12))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle((kind == .done ? Color.green : Color.secondary).opacity(opacity))
                    }
                }

                if resizeActive {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.6))
                        .frame(height: 2)
                        .allowsHitTesting(false)
                }

                if showsPersistentGrip {
                    Capsule(style: .continuous)
                        .fill(resizeActive ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.35))
                        .frame(width: 28, height: 3)
                        .padding(.top, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }

                if canResize {
                    ResizeHandle(
                        orientation: .vertical,
                        verticalConstraint: resizeCursorDirection,
                        onHover: { resizeHovered = $0 },
                        onDoubleClick: { customHeight = 0 },
                        onDragStart: {
                            dragStartHeight = renderedHeight
                            onResizeStateChange(true)
                        },
                        onDragChanged: { delta in
                            let start = dragStartHeight ?? renderedHeight
                            applyResize(start - delta)
                        },
                        onDragEnded: {
                            dragStartHeight = nil
                            onResizeStateChange(false)
                        }
                    )
                    .frame(height: 6)
                    .modifier(DividerControls(
                        label: "\(kind.title) section height",
                        size: renderedHeight,
                        growth: .up,
                        actionTitle: "Reset \(kind.title) height",
                        action: { customHeight = 0 },
                        resize: applyResize
                    ))
                    .help(customHeight > 0 ? "Drag to resize \(kind.title) · Double-click to reset" : "Drag to resize \(kind.title)")
                }
            }
            if collapsed {
                foldedRow()
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        content()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if abs(height - contentHeight) > 0.5 { contentHeight = height }
                            }
                    }
                    .onScrollPhaseChange { _, phase in
                        userScrolling = phase == .interacting || phase == .tracking || phase == .decelerating
                    }
                    // The link itself may have just opened the tray.
                    .onAppear { revealSelected(in: proxy) }
                    .onChange(of: revealSignal) { _, _ in revealSelected(in: proxy) }
                    .onChange(of: arrivals) { _, _ in
                        guard SidebarReadMove.shouldRevealExpandedArrival(
                            arrivedKey: arrivedKey,
                            selectedKey: selectedRowKey,
                            trayExpanded: !collapsed,
                            isUserDragging: dragStartHeight != nil || userScrolling
                        ) else { return }
                        revealSelected(in: proxy, animated: !reduceMotion, respectingUserDrag: true)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(height - renderedHeight) > 0.5 { renderedHeight = height }
        }
        .onChange(of: collapsed) { _, isCollapsed in
            if isCollapsed {
                contentHeight = 0
                userScrolling = false
                if levels != nil, customHeight != 0 {
                    customHeight = 0
                }
            }
        }
    }
}
