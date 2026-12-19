import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// One project folder section in the sidebar: auto-fits its sessions until the user drags its bottom divider.
struct PCodeFolderSectionView<FolderMenu: View, RowMenu: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var folderDrag: PCodeSidebarFolderDragState
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let group: PCodeProjectGroup
    let displayItems: [PCodeSidebarFolderItem]
    let orderKeys: [String]
    let sectionPaths: [String]
    let now: Date
    /// In the Inactive list: a tighter header without the profile chip (its tag group
    /// names the profile once).
    var inactiveStyle = false
    let sidebarBackground: Color
    @ViewBuilder var folderMenu: () -> FolderMenu
    @ViewBuilder var rowMenu: (PCodeSidebarRow) -> RowMenu

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredHeight: CGFloat = 0
    @State private var dragStartHeight: CGFloat?
    @State private var dragLastProposedHeight: CGFloat?
    @State private var dragDidResize = false
    @State private var handleHovered = false
    /// Which edges of a custom-height section have rows scrolled past them.
    @State private var scrollFades = PCodeSidebarLayout.EdgeFades()
    /// The rows' last frame in the scroll view, kept out of view state so scrolling
    /// doesn't redraw the section; read again when the section is resized.
    @State private var scrollContent = PCodeScrollContentFrame()
    // Generic types can't hold static stored properties.
    private static var scrollSpace: String { "PCodeFolderScroll" }

    var body: some View {
        let collapsed = workspace.collapsedFolders.contains(group.path)
        let customHeight = workspace.folderHeights[group.path]
        let effectiveHeight = customHeight.map {
            PCodeSidebarLayout.effectiveFolderHeight(customHeight: $0, contentHeight: measuredHeight)
        }
        let visibleHeight = effectiveHeight ?? measuredHeight
        let isOverflowing: Bool = {
            guard let effectiveHeight, measuredHeight > 0 else { return false }
            return measuredHeight > effectiveHeight + 0.5
        }()
        let canResize = PCodeSidebarLayout.canResizeFolder(contentHeight: measuredHeight)

        VStack(alignment: .leading, spacing: 0) {
            PCodeFolderHeader(
                group: group,
                isCollapsed: collapsed,
                compact: inactiveStyle,
                unreadCount: group.unreadCount(workspace.unseenIDs),
                onToggle: { workspace.toggleCollapsed(group.path) },
                onOpenConductor: { workspace.openConductor(forProject: group.path) },
                onNewSession: { workspace.newSession(directory: group.path) },
                onNewSchedule: { workspace.presentNewSchedule(projectPath: group.path) },
                onSearch: { workspace.beginSessionSearch(projectPath: group.path) },
                onHide: group.hideState == .available ? { workspace.removeFolder(group.path) } : nil,
                folderMenu: folderMenu
            )
            .padding(.horizontal, 4)
            .opacity(folderDrag.dragging?.path == group.path ? 0.45 : 1)
            .onDrag {
                workspace.peek.clearHoverAndUnpinned()
                folderDrag.begin(path: group.path, isActive: group.isActive)
                return NSItemProvider(
                    item: Data(group.path.utf8) as NSData,
                    typeIdentifier: PCodeFolderOrdering.dragType.identifier
                )
            }
            .contextMenu { folderMenu() }

            let profileID = profileStore.profile(forProject: group.path).id
            PCodeCoordinationView(workspace: workspace, path: group.path, profileID: profileID, detail: false)
                .id("\(profileID):\(group.path)")

            if !collapsed {
                if let effectiveHeight {
                    ScrollView(.vertical) {
                        PCodeFolderRowsView(
                            workspace: workspace,
                            peekTarget: workspace.peekTargetMirror,
                            pendingSelection: workspace.pendingSelection,
                            paneTitles: workspace.paneTitles,
                            group: group,
                            displayItems: displayItems,
                            orderKeys: orderKeys,
                            now: now,
                            rowMenu: rowMenu
                        )
                        .animation(
                            reduceMotion ? nil : PCodeSidebarMotion.reorder,
                            value: orderKeys
                        )
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                            updateMeasuredHeight(newHeight, customHeight: customHeight)
                        }
                        .background(GeometryReader { proxy in
                            Color.clear.preference(
                                key: PCodeFolderScrollFrameKey.self,
                                value: proxy.frame(in: .named(Self.scrollSpace)))
                        })
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(isOverflowing ? .automatic : .never)
                    .coordinateSpace(name: Self.scrollSpace)
                    .onPreferenceChange(PCodeFolderScrollFrameKey.self) { frame in
                        scrollContent.frame = frame
                        updateScrollFades(viewportHeight: effectiveHeight)
                    }
                    .onAppear { updateScrollFades(viewportHeight: effectiveHeight) }
                    .onChange(of: effectiveHeight) { updateScrollFades(viewportHeight: $0) }
                    .onChange(of: measuredHeight) { _ in updateScrollFades(viewportHeight: effectiveHeight) }
                    .frame(height: effectiveHeight)
                    // Rows cut by the section's edges fade out into the solid sidebar background
                    // via non-interactive gradient overlays (avoids offscreen `.mask` passes over
                    // spinning sidebar dots).
                    .overlay(
                        PCodeSidebarEdgeFade(color: sidebarBackground, top: scrollFades.top, bottom: scrollFades.bottom)
                            .allowsHitTesting(false)
                    )
                } else {
                    PCodeFolderRowsView(
                        workspace: workspace,
                        peekTarget: workspace.peekTargetMirror,
                        pendingSelection: workspace.pendingSelection,
                        paneTitles: workspace.paneTitles,
                        group: group,
                        displayItems: displayItems,
                        orderKeys: orderKeys,
                        now: now,
                        rowMenu: rowMenu
                    )
                    .clipped()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                        updateMeasuredHeight(newHeight, customHeight: nil)
                    }
                }

                folderResizeDivider(
                    visibleHeight: visibleHeight,
                    contentHeight: measuredHeight,
                    canResize: canResize,
                    isCapped: isOverflowing,
                    hasStoredHeight: customHeight != nil
                )
            }
        }
        .onChange(of: collapsed) { isCollapsed in
            if isCollapsed {
                measuredHeight = 0
                scrollFades = .init()
                scrollContent.frame = .zero
                endFolderDragState()
                handleHovered = false
            }
        }
        .onChange(of: canResize) { resizable in
            if !resizable {
                endFolderDragState()
                handleHovered = false
            }
        }
        .onChange(of: customHeight == nil) { isAutoFit in
            if isAutoFit {
                scrollFades = .init()
                scrollContent.frame = .zero
            }
        }
        .overlay(alignment: .top) {
            if folderDrag.target == .init(path: group.path, edge: .before) {
                PCodeFolderDropIndicator()
                    .offset(y: -3)
            }
        }
        .overlay(alignment: .bottom) {
            if folderDrag.target == .init(path: group.path, edge: .after) {
                PCodeFolderDropIndicator()
                    .offset(y: 3)
            }
        }
        .zIndex(folderDrag.target?.path == group.path ? 1 : 0)
        .onDrop(
            of: [PCodeFolderOrdering.dragType],
            delegate: PCodeFolderDropDelegate(
                targetPath: group.path,
                targetIsActive: group.isActive,
                sectionPaths: sectionPaths,
                dragState: folderDrag,
                onMove: { moving, target, edge, isActive in
                    withAnimation(PCodeMotion.listReorder(reduceMotion: reduceMotion)) {
                        workspace.moveFolder(moving, relativeTo: target, edge: edge, isActive: isActive)
                    }
                }
            )
        )
    }

    private func updateMeasuredHeight(_ newHeight: CGFloat, customHeight: CGFloat?) {
        guard newHeight.isFinite, newHeight >= 0, abs(newHeight - measuredHeight) > 0.5 else { return }
        let hadMeasurement = measuredHeight > 0
        let oldEffective = customHeight.map {
            PCodeSidebarLayout.effectiveFolderHeight(customHeight: $0, contentHeight: measuredHeight)
        }
        let newEffective = customHeight.map {
            PCodeSidebarLayout.effectiveFolderHeight(customHeight: $0, contentHeight: newHeight)
        }
        // Smoothly glide when collapsing/expanding subsections auto-shrinks or re-grows a capped folder,
        // while keeping initial expand/mount and active drags instant.
        let shouldAnimate = hadMeasurement
            && !reduceMotion
            && dragStartHeight == nil
            && customHeight != nil
            && oldEffective != newEffective
        if shouldAnimate {
            withAnimation(PCodeSidebarMotion.reorder) {
                measuredHeight = newHeight
            }
        } else {
            measuredHeight = newHeight
        }
    }

    private func updateScrollFades(viewportHeight: CGFloat) {
        let fades = PCodeSidebarLayout.edgeFades(
            contentFrame: scrollContent.frame,
            contentHeight: measuredHeight,
            viewportHeight: viewportHeight
        )
        if fades != scrollFades { scrollFades = fades }
    }

    private func endFolderDragState() {
        guard dragStartHeight != nil || dragLastProposedHeight != nil || dragDidResize else { return }
        dragStartHeight = nil
        dragLastProposedHeight = nil
        dragDidResize = false
        workspace.sidebar.isResizing = false
    }

    private func folderResizeDivider(
        visibleHeight: CGFloat,
        contentHeight: CGFloat,
        canResize: Bool,
        isCapped: Bool,
        hasStoredHeight: Bool
    ) -> some View {
        let active = canResize && (handleHovered || dragStartHeight != nil)
        let cursorDirection = PCodeSidebarLayout.folderResizeCursorDirection(
            visibleHeight: visibleHeight,
            contentHeight: contentHeight
        )
        return ZStack {
            // Space, not a rule, separates folders at rest; the line shows only on the
            // resize handle's hover or drag.
            Rectangle()
                .fill(active ? Color.accentColor.opacity(0.6) : Color.clear)
                .frame(height: active ? 2 : 1)
                .padding(.horizontal, 4)

            if canResize {
                PCodeResizeHandle(
                    orientation: .vertical,
                    verticalConstraint: cursorDirection,
                    onHover: { handleHovered = $0 },
                    onDoubleClick: { workspace.resetFolderHeight(for: group.path) },
                    onDragStart: {
                        dragStartHeight = visibleHeight
                        dragLastProposedHeight = nil
                        dragDidResize = isCapped
                        workspace.sidebar.isResizing = true
                    },
                    onDragChanged: { delta in
                        let currentContent = measuredHeight
                        let start = dragStartHeight ?? visibleHeight
                        let proposed = start + delta
                        dragLastProposedHeight = proposed
                        switch PCodeSidebarLayout.resolvedFolderResize(
                            proposedHeight: proposed,
                            contentHeight: currentContent
                        ) {
                        case .custom(let clamped):
                            dragDidResize = true
                            workspace.setFolderHeight(clamped, maxHeight: currentContent, for: group.path)
                        case .autoFit:
                            // Keep the ScrollView mounted at full content height until release so dragging
                            // back up never remounts mid-drag, while still showing zero empty space.
                            // Ignore downward nudges when already at full height so a remembered cap isn't lost.
                            if dragDidResize, workspace.folderHeights[group.path] != nil {
                                workspace.setFolderHeight(currentContent, maxHeight: currentContent, for: group.path)
                            }
                        }
                    },
                    onDragEnded: {
                        if dragDidResize,
                           let proposed = dragLastProposedHeight,
                           PCodeSidebarLayout.resolvedFolderResize(
                               proposedHeight: proposed,
                               contentHeight: measuredHeight
                           ) == .autoFit {
                            workspace.resetFolderHeight(for: group.path)
                        }
                        endFolderDragState()
                    }
                )
                .modifier(PCodeDividerControls(
                    label: "\(group.name) folder height", size: visibleHeight, growth: .down,
                    actionTitle: "Fit folder", action: { workspace.resetFolderHeight(for: group.path) },
                    resize: { height in
                        switch PCodeSidebarLayout.resolvedFolderResize(proposedHeight: height, contentHeight: contentHeight) {
                        case .custom(let clamped): workspace.setFolderHeight(clamped, maxHeight: contentHeight, for: group.path)
                        case .autoFit: workspace.resetFolderHeight(for: group.path)
                        }
                    }
                ))
                .transition(.identity)
            }
        }
        .frame(height: 9)
        .help(
            !canResize
                ? ""
                : (isCapped
                    ? "Drag to resize section · Double-click to auto-fit"
                    : (hasStoredHeight
                        ? "Drag up to shrink · Double-click to clear height limit"
                        : "Drag up to limit section height"))
        )
    }
}

/// Mounted only while a project folder is expanded so `PCodeSidebarFolderTransitionState`
/// resets cleanly when the folder collapses or switches between auto-fit and custom-height scroll.
private struct PCodeFolderRowsView<RowMenu: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    /// Observed here, not by each row: a Peek change re-resolves this folder's row props
    /// and redraws only the rows whose `isPeeked` flipped.
    @ObservedObject var peekTarget: PCodePeekTargetMirror
    /// Likewise: a click's highlight redraws the row it lands on and the one it leaves.
    @ObservedObject var pendingSelection: PCodePendingSelection
    /// Re-resolves the short-id map when a pane is retitled (`PCodeSidebarTitleDetail`).
    @ObservedObject var paneTitles: PCodePaneTitleSignal
    let group: PCodeProjectGroup
    let displayItems: [PCodeSidebarFolderItem]
    let orderKeys: [String]
    let now: Date
    @ViewBuilder var rowMenu: (PCodeSidebarRow) -> RowMenu

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var transitionState = PCodeSidebarFolderTransitionState()
    /// Shared with the Backlog rows so a started task's row glides into its session row.
    @Namespace private var taskLaunchNamespace

    /// Indexes of each session row's first copy (a fork can list a row twice).
    private static func firstRowIndexes(
        _ items: [PCodeSidebarFolderTransitionState.RenderItem]
    ) -> Set<Int> {
        var seen = Set<String>()
        var first = Set<Int>()
        for (index, item) in items.enumerated() {
            if case .row(let entry, _) = item.item, seen.insert(entry.row.key).inserted {
                first.insert(index)
            }
        }
        return first
    }

    var body: some View {
        let renderItems = transitionState.resolve(displayItems, reduceMotion: reduceMotion)
        let selected = workspace.selected
        let titleDetails = PCodeSidebarTitleDetail.details(
            renderItems.compactMap { renderItem -> PCodeSidebarRow? in
                if case .row(let entry, _) = renderItem.item { return entry.row }
                return nil
            },
            workspace: workspace, row: { $0 }, project: { _ in group.abbreviatedPath })
        let scrollAnchors = Self.firstRowIndexes(renderItems)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(renderItems.enumerated()), id: \.element.id) { index, renderItem in
                let prevEndsFamily: Bool = {
                    guard index > 0 else { return false }
                    switch renderItems[index - 1].item {
                    case .row(let prevEntry, _): return prevEntry.endsFamily
                    case .quietForksToggle(let prevToggle, _): return prevToggle.endsFamily
                    }
                }()
                let topSpacing: CGFloat = {
                    guard index > 0 else { return 0 }
                    switch renderItem.item {
                    case .row(let entry, _) where entry.isNested:
                        return 0
                    case .quietForksToggle:
                        return 0
                    case .row:
                        return prevEndsFamily ? PCodeSidebarForkTree.familyBottomSpacing : 2
                    }
                }()
                switch renderItem.item {
                case .row(let entry, let section):
                    let toggleAction: (() -> Void)? = {
                        guard let sid = entry.row.sessionID else { return nil }
                        switch entry.collapseControl {
                        case .none:
                            return nil
                        case .manual:
                            return { workspace.toggleForkCollapsed(sid) }
                        case .activeQuiet:
                            return { workspace.toggleActiveForksExpanded(sid) }
                        }
                    }()
                    PCodeSidebarRowView(
                        workspace: workspace,
                        props: .make(
                            row: entry.row,
                            source: workspace,
                            isPeeked: { peekTarget.isPeeked(paneID: $0, sessionID: $1, selectedPaneID: selected) },
                            pendingRowKey: pendingSelection.rowKey,
                            now: now,
                            folderPath: group.abbreviatedPath,
                            forkEntry: entry,
                            titleDetail: entry.row.sessionID.flatMap { titleDetails[$0] }
                        ),
                        onToggleForkCollapse: toggleAction,
                        // Only the first copy of a duplicated row carries the scroll marker.
                        isScrollAnchor: scrollAnchors.contains(index),
                        menu: rowMenu
                    )
                    .equatable()
                    .padding(.top, topSpacing)
                    .matchedGeometryEffect(
                        id: PCodeSidebarBacklogSection.launchGeometryID(
                            // A duplicated row (`#dup`) must not share the id with its twin.
                            taskID: renderItem.id.contains("#dup") ? nil : entry.row.launchGlideTaskID,
                            fallback: renderItem.id
                        ),
                        in: taskLaunchNamespace
                    )
                    .transition(
                        PCodeSidebarMotion.rowTransition(
                            section: section,
                            arrivalDirection: renderItem.arrivalDirection,
                            reduceMotion: reduceMotion
                        )
                    )
                case .quietForksToggle(let toggle, let section):
                    PCodeSidebarQuietForksRow(
                        toggle: toggle,
                        onExpand: { workspace.toggleActiveForksExpanded(toggle.parentSessionID) }
                    )
                    .transition(
                        PCodeSidebarMotion.rowTransition(
                            section: section,
                            arrivalDirection: renderItem.arrivalDirection,
                            reduceMotion: reduceMotion
                        )
                    )
                }
            }

            if group.remainingRecentCount > 0 {
                let remaining = group.remainingRecentCount
                let next = min(remaining, PCodeWorkspace.recentPageSize)
                Button {
                    workspace.showMoreRecent(group.path)
                } label: {
                    Text(next == remaining ? "Show \(remaining) more…" : "Show \(next) more of \(remaining)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, PCodeSidebarLayout.rowTitleInset)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .padding(.top, renderItems.isEmpty ? 0 : 2)
            }

            if group.openRows.isEmpty && group.hostedSessions.isEmpty && group.recentSessions.isEmpty {
                Button {
                    workspace.newSession(directory: group.path)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.caption2)
                        Text("New session")
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.leading, PCodeSidebarLayout.rowTitleInset)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }

            // Quiet footers under the folder's sessions, out of the status flow.
            PCodeSidebarScheduleSection(workspace: workspace, projectPath: group.path, now: now)
            PCodeSidebarBacklogSection(
                workspace: workspace,
                peekTarget: workspace.peekTargetMirror,
                projectPath: group.path,
                launchNamespace: taskLaunchNamespace
            )
        }
        // Stay leading-aligned once a dragged section switches into a ScrollView.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .onChange(of: orderKeys) { _ in
            workspace.peek.clearHoverAndUnpinned()
        }
    }
}

/// The inactive folders under the active ones: a quiet `Inactive · N ›` line that
/// unfolds them, grouped by profile tag (untagged first, then each tag named once).
/// With no active folders there's no line; the folders show directly.
struct PCodeInactiveFolderList<Folder: View>: View {
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let groups: [PCodeProjectGroup]
    let collapsible: Bool
    let expanded: Bool
    let onToggle: () -> Void
    /// A folder section, given the paths it may be reordered among (its tag group).
    @ViewBuilder var folder: (PCodeProjectGroup, [String]) -> Folder

    var body: some View {
        let visible = Set(PCodeInactiveFolders.visiblePaths(
            groups.map(\.path), collapsible: collapsible, expanded: expanded))
        let byPath = Dictionary(groups.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let tagGroups = PCodeInactiveFolders.grouped(groups.map(\.path)) { profileStore.tag(forProject: $0) }

        VStack(alignment: .leading, spacing: 2) {
            if collapsible {
                PCodeInactiveFoldersLine(count: groups.count, expanded: expanded, onToggle: onToggle)
            }
            ForEach(tagGroups, id: \.tag) { tagGroup in
                let shown = tagGroup.paths.filter(visible.contains)
                if !shown.isEmpty {
                    if let tag = tagGroup.tag {
                        Text(tag)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, 10)
                            .padding(.top, 5)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ForEach(shown, id: \.self) { path in
                        if let group = byPath[path] {
                            folder(group, tagGroup.paths)
                        }
                    }
                }
            }
        }
    }
}

/// `Inactive · 14 ›`: folds and unfolds the inactive folders.
private struct PCodeInactiveFoldersLine: View {
    let count: Int
    let expanded: Bool
    let onToggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 4) {
                Text("Inactive")
                Text("·")
                Text("\(count)")
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                Spacer(minLength: 0)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            .lineLimit(1)
            .padding(.leading, 10)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
        .onHover { hovering = $0 }
        .help(expanded ? "Hide inactive folders" : "Show inactive folders")
        .accessibilityLabel("Inactive folders, \(count)")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// A project folder header in the sidebar: disclosure chevron, name, live status dots,
/// unread count, and hover search / Conductor / + / … buttons.
private struct PCodeFolderHeader<FolderMenu: View>: View {
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let group: PCodeProjectGroup
    let isCollapsed: Bool
    /// Tighter rows and no profile chip (the Inactive list groups folders by profile).
    var compact = false
    let unreadCount: Int
    let onToggle: () -> Void
    let onOpenConductor: () -> Void
    let onNewSession: () -> Void
    let onNewSchedule: () -> Void
    let onSearch: () -> Void
    /// Nil when hiding would do nothing (the folder has live or starred sessions).
    let onHide: (() -> Void)?
    @ViewBuilder var folderMenu: () -> FolderMenu
    @State private var hovering = false
    /// Kept mounted until both the pointer leaves and any open … menu closes, so
    /// opening the menu never tears down its own SwiftUI `Menu` anchor.
    @State private var hoverControlsMounted = false
    @State private var hoverControlsWidth: CGFloat = 0
    @State private var trailingSlotWidth: CGFloat = 18
    /// The SF Symbol of the hover button under the pointer.
    @State private var hoveredButton: String?
    @Environment(\.colorScheme) private var colorScheme

    private var nonDefaultProfileName: String? {
        guard !compact else { return nil }
        return profileStore.tag(forProject: group.path)
    }

    private func hoverChanged(_ inside: Bool) {
        PCodeHangWatchdog.shared.record(inside ? .folderEnter : .folderExit)
        hovering = inside
        if inside {
            _ = PCodeMenuTracking.shared
            hoverControlsMounted = true
            return
        }
        hoveredButton = nil
        // An open … menu takes hover from the header; tear down only once it closes.
        PCodeMenuTracking.shared.whenNoMenuOpen { [$hovering, $hoverControlsMounted, $hoverControlsWidth] in
            if !$hovering.wrappedValue {
                $hoverControlsMounted.wrappedValue = false
                $hoverControlsWidth.wrappedValue = 0
            }
        }
    }

    private var effectiveHoverControlsWidth: CGFloat {
        // Before the first measurement: 18pt buttons with 2pt gaps (4, or 5 with Hide).
        hoverControlsWidth > 0 ? hoverControlsWidth : (onHide == nil ? 78 : 98)
    }

    @ViewBuilder private func hoverFadeGradient(contentWidth: CGFloat) -> some View {
        // The trailing status/unread slots sit outside the masked label; only fade the
        // portion of the hover overlay that actually reaches over `labelContent`.
        let overlapWidth = max(0, effectiveHoverControlsWidth - trailingSlotWidth - 5)
        if let stops = PCodeSidebarRowLayout.hoverFadeStops(
            contentWidth: contentWidth,
            overlayWidth: overlapWidth,
            fadeWidth: PCodeSidebarRowLayout.rootHoverFadeWidth
        ) {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: stops.fadeStart),
                    .init(color: .clear, location: stops.fadeEnd),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            Color.black
        }
    }

    @ViewBuilder private func collapsedCount(_ count: Int) -> some View {
        if isCollapsed, let label = PCodeUnread.badgeLabel(count) {
            Text(label)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    var body: some View {
        let counts = group.activityCounts
        let summary = counts.description(unread: unreadCount, collapsed: isCollapsed)
        let labelContent = HStack(spacing: 7) {
            // A quiet folder at rest; on hover it turns into the disclosure chevron so the
            // header still says it collapses.
            Group {
                if hovering {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                } else {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 15)
            Text(group.name)
                .font(.system(size: 13))
                .foregroundStyle(hovering ? Color.primary.opacity(0.85) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if let profileName = nonDefaultProfileName {
                Text(profileName)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .help("Profile: \(profileName)")
            }
            Spacer(minLength: 4)
        }

        HStack(spacing: 5) {
            // Use `onTapGesture` rather than a plain `Button` so dragging anywhere on the
            // folder header immediately begins `.onDrag` instead of being swallowed by a
            // button press-tracking gesture. Keep the tap/accessibility wrapper and the
            // trailing `PCodeRunningDot` outside the hover `.mask` branch so hovering never
            // recreates `NSViewRepresentable` or masks a 30fps `CABasicAnimation`.
            Group {
                if hovering {
                    labelContent.mask {
                        GeometryReader { proxy in
                            hoverFadeGradient(contentWidth: proxy.size.width)
                        }
                    }
                } else {
                    labelContent
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onToggle)
            .help("\(group.abbreviatedPath)\n\(summary)\nDrag to reorder within this section")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(group.name)
            .accessibilityValue(summary)
            .accessibilityAction { onToggle() }
            .accessibilityAction(named: Text("Search sessions in \(group.name)"), onSearch)
            .accessibilityAction(named: Text("Open Conductor for \(group.name)"), onOpenConductor)
            .accessibilityAction(named: Text("New session in \(group.name)"), onNewSession)
            .accessibilityAction(named: Text("New schedule in \(group.name)"), onNewSchedule)
            .accessibilityActions {
                if let onHide { Button("Hide \(group.name)", action: onHide) }
            }

            HStack(spacing: 5) {
                if counts.waiting > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                        collapsedCount(counts.waiting)
                    }
                    .help("\(counts.waiting) waiting for your input")
                }
                if counts.failed > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(Color.red).frame(width: 6, height: 6)
                        collapsedCount(counts.failed)
                    }
                    .help("\(counts.failed) failed or incomplete")
                }
                if counts.running > 0 {
                    HStack(spacing: 2) {
                        PCodeRunningDot().frame(width: 12, height: 12)
                        collapsedCount(counts.running)
                    }
                    .help("\(counts.running) running")
                }

                // Unread pill stays in flow so the folder name keeps full width when unhovered.
                PCodeUnreadCountPill(count: unreadCount)
                    .help(PCodeUnread.countDescription(unreadCount))
                    .frame(minWidth: 18, alignment: .trailing)
            }
            .accessibilityHidden(true) // The disclosure announces all counts, even while hovered.
            .opacity(hovering ? 0 : 1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if abs(width - trailingSlotWidth) > 0.5 {
                    trailingSlotWidth = width
                }
            }
        }
        // Mount hover controls only while hovered (and while their … menu is open) so each
        // folder doesn't add focusable AppKit button/menu views at rest. Because they live
        // in a trailing overlay, hovering never shifts the header layout; VoiceOver still
        // sees the key actions via `.accessibilityAction(named:)` above.
        .overlay(alignment: .trailing) {
            if hoverControlsMounted {
                HStack(spacing: 2) {
                    hoverButton("magnifyingglass", size: 10.5, help: "Search sessions in \(group.name)", action: onSearch)
                    hoverButton(
                        PCodeConductor.systemImage, size: 10.5,
                        help: "Open Conductor for \(group.name)", action: onOpenConductor)
                    hoverButton("plus", size: 11, help: "New session in \(group.name)", action: onNewSession)
                    if let onHide {
                        hoverButton(
                            "eye.slash", size: 10,
                            help: "Hide \(group.name) until you open a session in it", action: onHide)
                    }
                    hoverMenuButton
                }
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: PCodeHoverOverlayWidthKey.self, value: proxy.size.width)
                    }
                )
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
            }
        }
        .onPreferenceChange(PCodeHoverOverlayWidthKey.self) { width in
            if abs(width - hoverControlsWidth) > 0.5 {
                hoverControlsWidth = width
            }
        }
        .textCase(nil)
        .padding(.vertical, compact ? 2.5 : 5)
        // The header sits 4pt in from the section edge; widen the hover pill (and the area
        // that responds to the pointer) by that much so it lines up with the row pills.
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering ? PCodeSidebarStyle.hoverFill(colorScheme: colorScheme) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover(perform: hoverChanged)
        .padding(.horizontal, -4)
    }

    private var hoverMenuButton: some View {
        let hovered = hoveredButton == "ellipsis"
        return Menu {
            folderMenu()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(hovered ? Color.primary.opacity(0.95) : Color.secondary)
                .frame(width: 18, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.12 : 0))
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { inside in
            if inside { hoveredButton = "ellipsis" } else if hoveredButton == "ellipsis" { hoveredButton = nil }
        }
        .help("More actions for \(group.name)")
        .accessibilityLabel("More actions for \(group.name)")
    }

    private func hoverButton(
        _ symbol: String, size: CGFloat, help: String, action: @escaping () -> Void
    ) -> some View {
        let hovered = hoveredButton == symbol
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(hovered ? Color.primary.opacity(0.95) : Color.secondary)
                .frame(width: 18, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.12 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredButton = symbol } else if hoveredButton == symbol { hoveredButton = nil }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Optional per-project settings sheet (currently unified Profile override).
struct PCodeProjectSettingsSheet: View {
    @State private var showingReviewSettings = false
    @ObservedObject private var profileStore = PCodeProfileStore.shared
    let projectName: String
    let projectPath: String
    let onDismiss: () -> Void

    private var inherited: PCodeResolvedProfile {
        profileStore.inheritedProfile(forProject: projectPath)
    }

    private var inheritLabel: String {
        switch inherited.source {
        case .directory(let dir):
            return "Inherit (\(inherited.profile.name) — \(dir))"
        case .default, .override:
            return "Inherit (\(inherited.profile.name))"
        }
    }

    private var selectionBinding: Binding<UUID?> {
        Binding(
            get: { profileStore.overrideID(forProject: projectPath) },
            set: { profileStore.setProjectOverride($0, forProject: projectPath) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(projectName)
                    .font(.headline)
                Text(PCodeProfilesConfig.abbreviatedPath(projectPath))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Profile")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .trailing)

                    Picker("", selection: selectionBinding) {
                        Text(inheritLabel).tag(UUID?.none)
                        Divider()
                        ForEach(profileStore.profiles) { profile in
                            Text(profile.name).tag(Optional(profile.id))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("Sets the AI logins (/login, model turns, /usage) and default browser profile for new sessions and tabs in this project. Running sessions adopt changes on restart.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 70)
            }

            Divider()

            HStack {
                Button("Review & Completion…") { showingReviewSettings = true }
                    .controlSize(.small)
                    .popover(isPresented: $showingReviewSettings) { PCodeCompletionSettings(project: projectPath) }
                Button("Manage Profiles…") {
                    onDismiss()
                    PCodeSettingsController.shared.show(tab: "profiles")
                }
                .controlSize(.small)
                Spacer()
                Button("Done") {
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            profileStore.reload()
        }
    }
}

/// Overlay gradients for a scrolled sidebar section: fades partly visible rows smoothly
/// into the solid `sidebarBackground` without forcing an offscreen `.mask` pass in WindowServer.
private struct PCodeSidebarEdgeFade: View {
    static let fadeHeight: CGFloat = 14
    var color: Color
    var top: Bool
    var bottom: Bool

    var body: some View {
        if top || bottom {
            VStack(spacing: 0) {
                if top {
                    LinearGradient(colors: [color, color.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                }
                Spacer(minLength: 0)
                if bottom {
                    LinearGradient(colors: [color.opacity(0), color], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fadeHeight)
                }
            }
        }
    }
}

/// A folder section's last scrolled content frame; a class so writing it redraws nothing.
private final class PCodeScrollContentFrame {
    var frame: CGRect = .zero
}

/// The scrolled folder content's frame in its ScrollView's coordinate space.
private struct PCodeFolderScrollFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}
