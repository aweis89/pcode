import AppKit
import SwiftUI

/// The session list with pinned bottom sections (Running above Done in To Do or Read in
/// Status, or Archived in other views).
///
/// The bottom footer takes up to half the sidebar automatically (or `footerCustomHeight`
/// when dragged by the user), never growing past its own content. Any middle tray (Running)
/// floats directly on top of the bottom footer, leaving open space beneath the top list when
/// both fit and sharing the remaining room when they overflow.
struct SidebarFooterLayout: Layout {
    var footerMaxFraction: CGFloat = 0.5
    var footerCustomHeight: CGFloat? = nil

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
        hasMiddle: Bool = false
    ) -> CGFloat {
        guard totalHeight > 0 else { return 0 }
        let desiredTop = hasMiddle ? minimumTopHeightWithMiddle : minimumTopHeight
        let reservedTop = min(desiredTop, totalHeight * (hasMiddle ? 0.35 : 0.25))
        return min(footerIdeal, max(0, totalHeight - reservedTop))
    }

    /// Resolve a user-initiated Done height resize (drag, arrow keys, or VoiceOver).
    /// Returns `nil` to clear the custom height back to automatic half-height when Done's
    /// content already fits inside the default half and the user drags up to full content.
    static func resolvedCustomFooterHeight(
        proposed: CGFloat,
        totalHeight: CGFloat,
        footerIdeal: CGFloat,
        hasMiddle: Bool = false,
        footerMaxFraction: CGFloat = 0.5
    ) -> CGFloat? {
        let maxFooter = maxResizableFooterHeight(
            totalHeight: totalHeight, footerIdeal: footerIdeal, hasMiddle: hasMiddle
        )
        guard maxFooter >= minimumResizableFooterHeight else { return nil }
        if totalHeight > 0, footerIdeal <= totalHeight * footerMaxFraction, proposed >= footerIdeal - 0.5 {
            return nil
        }
        return min(max(proposed, minimumResizableFooterHeight), maxFooter)
    }

    static func resolveHeights(
        totalHeight: CGFloat,
        listIdeal: CGFloat,
        middleIdeal: CGFloat,
        footerIdeal: CGFloat,
        footerMaxFraction: CGFloat = 0.5,
        footerCustomHeight: CGFloat? = nil
    ) -> Heights {
        guard totalHeight > 0 else { return Heights(list: 0, middle: 0, footer: 0) }
        let hasMiddle = middleIdeal > 0
        let footerHeight: CGFloat
        if let custom = footerCustomHeight, footerIdeal > minimumResizableFooterHeight {
            let maxFooter = maxResizableFooterHeight(
                totalHeight: totalHeight, footerIdeal: footerIdeal, hasMiddle: hasMiddle
            )
            if maxFooter >= minimumResizableFooterHeight {
                footerHeight = min(max(custom, minimumResizableFooterHeight), maxFooter)
            } else {
                let autoCap = max(totalHeight * footerMaxFraction, min(footerIdeal, compactFooterBarMaxHeight))
                footerHeight = min(footerIdeal, max(0, autoCap))
            }
        } else {
            let autoCap = max(totalHeight * footerMaxFraction, min(footerIdeal, compactFooterBarMaxHeight))
            footerHeight = min(footerIdeal, max(0, autoCap))
        }
        let clampedFooter = min(max(0, footerHeight), totalHeight)
        let remaining = totalHeight - clampedFooter
        guard hasMiddle else {
            return Heights(list: remaining, middle: 0, footer: clampedFooter)
        }
        let middleHalf = remaining / 2
        let middleFloor = min(middleIdeal, compactMiddleBarMaxHeight, remaining)
        let middleHeight: CGFloat
        if middleIdeal > middleHalf {
            middleHeight = max(middleFloor, min(middleIdeal, remaining - min(listIdeal, middleHalf)))
        } else {
            middleHeight = middleIdeal
        }
        let clampedMiddle = min(max(0, middleHeight), remaining)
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
        let middleIdeal = middle?.sizeThatFits(unbounded).height ?? 0
        let footerIdeal = footer.sizeThatFits(unbounded).height
        let listIdeal = middleIdeal > 0 ? list.sizeThatFits(unbounded).height : 0
        let heights = Self.resolveHeights(
            totalHeight: bounds.height,
            listIdeal: listIdeal,
            middleIdeal: middleIdeal,
            footerIdeal: footerIdeal,
            footerMaxFraction: footerMaxFraction,
            footerCustomHeight: footerCustomHeight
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
    @ViewBuilder var icon: (_ hovering: Bool) -> Icon
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var arrowWidth: CGFloat { 10 }

    var body: some View {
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
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                    .frame(width: Self.arrowWidth)
            }
            .font(.system(size: 12, weight: .medium))
            // The icon and title sit in the columns of a session row's.
            .padding(.leading, 11)
            .padding(.trailing, 14)
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(collapsed ? "Show" : "Hide") \(title.lowercased()) sessions")
        .accessibilityLabel("\(title), \(count) sessions" + (unread > 0 ? ", \(unread) unread" : ""))
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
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

/// The Running section of To Do and Status, anchored to the bottom right above Done or Read.
struct RunningFooter<Content: View>: View {
    let count: Int
    /// The selected row's key when it lives inside Running, else `nil`.
    let selectedRowKey: String?
    /// The selected row this last unfolded for. The open session leaves Running for each
    /// question it asks, and coming back must not undo the user folding the section. Kept by
    /// the sidebar, since this view goes away with the last running session.
    @Binding var revealedRowKey: String?
    let workspace: Workspace
    /// False when the section below draws its own top edge.
    let showsOverflowLine: Bool
    @ViewBuilder var content: () -> Content
    @AppStorage("PCodeSidebarRunningCollapsed") private var collapsed = false

    private func unfoldForSelection() {
        guard let selectedRowKey, selectedRowKey != revealedRowKey else { return }
        revealedRowKey = selectedRowKey
        collapsed = false
    }

    private func revealSelected(in proxy: ScrollViewProxy) {
        guard selectedRowKey != nil else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(SidebarScrollTarget.selectedRowID)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SidebarSectionEdge(kind: .running, count: count, collapsed: $collapsed) {
                RunningDot()
            } controls: {
                RunningControls(workspace: workspace)
            }
            if !collapsed {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) { content() }
                        .sidebarOverflowLine(enabled: showsOverflowLine)
                        .onAppear { revealSelected(in: proxy) }
                        .onChange(of: selectedRowKey) { _, key in
                            if key != nil { revealSelected(in: proxy) }
                        }
                }
            }
        }
        .onAppear { unfoldForSelection() }
        .onChange(of: selectedRowKey) { _, _ in unfoldForSelection() }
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
}

/// The section pinned below the list so its sessions stay out of the way: Done in To Do, Read
/// in Status.
/// Opened, it takes up to half the sidebar by default and its top edge can be dragged to resize.
struct TrayFooter<Content: View, FoldedRow: View>: View {
    private var headerHeight: CGFloat { 31 }

    let kind: SidebarFlatSectionKind
    let count: Int
    let unread: Int
    /// Rows that have visibly moved here (`SidebarReadMove`).
    let arrivals: Int
    let hasRunningTray: Bool
    /// Changes when a fork link asks to see the session it selected.
    let revealSignal: Int
    @Binding var collapsed: Bool
    @Binding var customHeight: Double
    let containerHeight: CGFloat
    let onResizeStateChange: (Bool) -> Void
    @ViewBuilder var content: () -> Content
    /// The row left in view while the tray is folded, if any.
    @ViewBuilder var foldedRow: () -> FoldedRow
    @State private var resizeHovered = false
    @State private var dragStartHeight: CGFloat?
    @State private var renderedHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    private var footerIdealHeight: CGFloat { headerHeight + contentHeight }

    private var maxAllowedHeight: CGFloat {
        guard containerHeight > 0 else { return footerIdealHeight }
        return SidebarFooterLayout.maxResizableFooterHeight(
            totalHeight: containerHeight,
            footerIdeal: footerIdealHeight,
            hasMiddle: hasRunningTray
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
    private func revealSelected(in proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            DispatchQueue.main.async { proxy.scrollTo(SidebarScrollTarget.selectedRowID) }
        }
    }

    private func applyResize(_ proposed: CGFloat) {
        let resolved = SidebarFooterLayout.resolvedCustomFooterHeight(
            proposed: proposed,
            totalHeight: containerHeight > 0 ? containerHeight : max(renderedHeight, footerIdealHeight),
            footerIdeal: footerIdealHeight,
            hasMiddle: hasRunningTray
        )
        customHeight = Double(resolved ?? 0)
    }

    var body: some View {
        let resizeActive = canResize && (resizeHovered || dragStartHeight != nil)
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
                        collapsed: $collapsed, height: 30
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
                    .frame(height: 5)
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
                    // The link itself may have just opened the tray.
                    .onAppear { revealSelected(in: proxy) }
                    .onChange(of: revealSignal) { _, _ in revealSelected(in: proxy) }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(height - renderedHeight) > 0.5 { renderedHeight = height }
        }
        .onChange(of: collapsed) { _, isCollapsed in
            if isCollapsed { contentHeight = 0 }
        }
    }
}
