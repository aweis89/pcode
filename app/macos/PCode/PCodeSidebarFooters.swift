import AppKit
import SwiftUI

/// The session list with pinned bottom sections (Running above Done in To Do, or Archived
/// in other views).
///
/// The bottom footer takes up to half the sidebar automatically (or `footerCustomHeight`
/// when dragged by the user), never growing past its own content. Any middle tray (Running)
/// floats directly on top of the bottom footer, leaving open space beneath the top list when
/// both fit and sharing the remaining room when they overflow.
struct PCodeSidebarFooterLayout: Layout {
    var footerMaxFraction: CGFloat = 0.5
    var footerCustomHeight: CGFloat? = nil

    static let minimumTopHeight: CGFloat = 80
    static let minimumResizableFooterHeight: CGFloat = 76
    /// Compact footer bars (collapsed Done or Archived) always keep their natural height.
    static let compactFooterBarMaxHeight: CGFloat = 40

    struct Heights: Equatable {
        let list: CGFloat
        let middle: CGFloat
        let footer: CGFloat
    }

    static func maxResizableFooterHeight(totalHeight: CGFloat, footerIdeal: CGFloat) -> CGFloat {
        let reservedTop = min(minimumTopHeight, totalHeight * 0.25)
        return max(minimumResizableFooterHeight, min(footerIdeal, totalHeight - reservedTop))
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
        let footerHeight: CGFloat
        if let custom = footerCustomHeight, footerIdeal > minimumResizableFooterHeight {
            let maxFooter = maxResizableFooterHeight(totalHeight: totalHeight, footerIdeal: footerIdeal)
            footerHeight = min(max(custom, minimumResizableFooterHeight), maxFooter)
        } else {
            let autoCap = max(totalHeight * footerMaxFraction, min(footerIdeal, compactFooterBarMaxHeight))
            footerHeight = min(footerIdeal, max(0, autoCap))
        }
        let clampedFooter = min(max(0, footerHeight), totalHeight)
        let remaining = totalHeight - clampedFooter
        guard middleIdeal > 0 else {
            return Heights(list: remaining, middle: 0, footer: clampedFooter)
        }
        let middleHalf = remaining / 2
        let middleHeight: CGFloat
        if middleIdeal > middleHalf {
            middleHeight = min(middleIdeal, remaining - min(listIdeal, middleHalf))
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

/// The To Do view's Running section, anchored to the bottom right above Done.
struct PCodeRunningFooter<Content: View>: View {
    let count: Int
    let hasSelectedRow: Bool
    @ViewBuilder var content: () -> Content
    @AppStorage("PCodeSidebarRunningCollapsed") private var collapsed = false
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Button { collapsed.toggle() } label: {
                HStack(spacing: 6) {
                    if collapsed {
                        PCodeRunningDot()
                            .frame(width: 11, height: 11)
                    }
                    Text("Running")
                    Text(count, format: .number).monospacedDigit()
                    Spacer(minLength: 0)
                    Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(collapsed ? "Show running sessions" : "Hide running sessions")
            .accessibilityLabel("Running, \(count) sessions")
            .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
            if !collapsed {
                ScrollView(.vertical) { content() }
            }
        }
        .onAppear {
            if hasSelectedRow { collapsed = false }
        }
        .onChange(of: hasSelectedRow) { _, selected in
            if selected { collapsed = false }
        }
    }
}

/// The To Do view's Done section, pinned below the list so finished sessions leave it.
/// Opened, it takes up to half the sidebar by default and its top edge can be dragged to resize.
struct PCodeDoneFooter<Content: View>: View {
    private var headerHeight: CGFloat { 31 }

    let count: Int
    @Binding var collapsed: Bool
    @Binding var customHeight: Double
    let containerHeight: CGFloat
    let onResizeStateChange: (Bool) -> Void
    @ViewBuilder var content: () -> Content
    @State private var hovering = false
    @State private var resizeHovered = false
    @State private var dragStartHeight: CGFloat?
    @State private var renderedHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    private var footerIdealHeight: CGFloat { headerHeight + contentHeight }

    private var maxAllowedHeight: CGFloat {
        guard containerHeight > 0 else { return footerIdealHeight }
        return PCodeSidebarFooterLayout.maxResizableFooterHeight(
            totalHeight: containerHeight,
            footerIdeal: footerIdealHeight
        )
    }

    private var canResize: Bool {
        !collapsed && footerIdealHeight > PCodeSidebarFooterLayout.minimumResizableFooterHeight + 1
            && maxAllowedHeight > PCodeSidebarFooterLayout.minimumResizableFooterHeight + 1
    }

    private var resizeCursorDirection: PCodeSidebarLayout.FolderResizeCursorDirection {
        let minHeight = PCodeSidebarFooterLayout.minimumResizableFooterHeight
        let atBottom = renderedHeight <= minHeight + 1
        let atTop = renderedHeight >= maxAllowedHeight - 1
        if atTop && !atBottom { return .downOnly }
        if atBottom && !atTop { return .upOnly }
        return .both
    }

    private func applyResize(_ proposed: CGFloat) {
        let minHeight = PCodeSidebarFooterLayout.minimumResizableFooterHeight
        let clamped = min(max(proposed, minHeight), maxAllowedHeight)
        customHeight = Double(clamped)
    }

    var body: some View {
        let resizeActive = canResize && (resizeHovered || dragStartHeight != nil)
        let badgeOpacity = hovering ? 0.95 : (colorScheme == .dark ? 0.78 : 0.85)
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(resizeActive ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor))
                        .frame(height: resizeActive ? 2 : 1)
                    Button { collapsed.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(Color.green.opacity(badgeOpacity))
                            Text("Done")
                            Text(count, format: .number).monospacedDigit()
                            Spacer(minLength: 0)
                            Image(systemName: collapsed ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(hovering ? Color.primary.opacity(0.9) : Color.secondary)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering = $0 }
                    .help(collapsed ? "Show done sessions" : "Hide done sessions")
                    .accessibilityLabel("Done, \(count) sessions")
                    .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
                }

                if canResize {
                    PCodeResizeHandle(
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
                    .frame(height: 7)
                    .modifier(PCodeDividerControls(
                        label: "Done section height",
                        size: renderedHeight,
                        growth: .up,
                        actionTitle: "Reset Done height",
                        action: { customHeight = 0 },
                        resize: applyResize
                    ))
                    .help(customHeight > 0 ? "Drag to resize Done · Double-click to reset" : "Drag to resize Done")
                }
            }
            if !collapsed {
                ScrollView(.vertical) {
                    content()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if abs(height - contentHeight) > 0.5 { contentHeight = height }
                        }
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
