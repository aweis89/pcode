import AppKit
import SwiftUI

extension PCodeSessionPane {
    /// A navigation reply still belongs to this editor after a window switch,
    /// but must not focus it (or queue focus for its next mount).
    @MainActor func insertTreeDraft(_ draft: String) {
        if let surface {
            surface.surfaceModel?.sendText(draft)
        } else if let textView = composer?.editor.textView {
            textView.insertText(draft, replacementRange: textView.selectedRange())
        }
        refocusAfterTreeNavigation()
    }

    @MainActor func refocusAfterTreeNavigation() {
        DispatchQueue.main.async { [weak self] in
            guard let self, (self.surface?.window ?? self.composer?.textView?.window)?.isKeyWindow == true else { return }
            self.focusInput()
        }
    }
}

/// The conversation tree as a popup over the window (`/tree`, ⌥⌘T). It navigates the
/// conversation rather than showing what the session touched, so it is a sheet like the
/// app's other command popups and not a Session Inspector tab.
enum PCodeConversationTreePopup {
    static let title = "Conversation Tree"

    @MainActor
    static func present(
        for pane: PCodeSessionPane,
        in window: NSWindow?,
        ghostty: Ghostty.App?,
        initialSelectedNodeID: String? = nil
    ) {
        PCodeNativeSheetPresenter.present(
            .sheet(title: title) { dismiss in
                AnyView(
                    PCodeConversationTreeView(
                        store: pane.treeStore,
                        actions: actions(for: pane, dismiss: dismiss),
                        initialSelectedNodeID: initialSelectedNodeID
                    )
                    .frame(minWidth: 460, minHeight: 360)
                )
            },
            in: window, ghostty: ghostty)
    }

    /// The tree's actions for `pane`. Navigating to a turn, jumping to it, or taking a
    /// branch's prompt into the composer closes the popup: the transcript or composer is where it leads.
    @MainActor
    static func actions(for pane: PCodeSessionPane, dismiss: @escaping () -> Void) -> PCodeInspectorActions {
        return PCodeInspectorActions(
            insertIntoComposer: { [weak pane] text in
                guard !text.isEmpty else { return }
                dismiss()
                pane?.insertTreeDraft(text)
            },
            scrollToTurn: { [weak pane] turnID in
                dismiss()
                pane?.showActivityForReveal()
                _ = pane?.onScrollToTurn?(turnID)
                pane?.refocusAfterTreeNavigation()
            },
            navigateTree: { [weak pane] nodeID, edit, completion in
                PCodeHostControlRPC.navigateTree(
                    nodeID: nodeID,
                    edit: edit,
                    sessionID: pane?.sessionID,
                    hostID: pane?.controlHostID
                ) { [weak pane] result in
                    completion(result)
                    if case .success(let draft) = result, !edit || draft.isEmpty {
                        dismiss()
                        pane?.refocusAfterTreeNavigation()
                    }
                }
            },
            forkFromTurn: { [weak pane] nodeID, turnNumber, promptExcerpt in
                guard let pane,
                      let workspace = pane.commandWorkspace,
                      let target = workspace.forkTarget(
                          for: pane,
                          turnID: nodeID,
                          turnNumber: turnNumber,
                          turnPromptExcerpt: promptExcerpt.isEmpty ? nil : promptExcerpt
                      )
                else { return }
                dismiss()
                // Present after the tree sheet dismisses so the Fork sheet attaches cleanly.
                DispatchQueue.main.async { [weak pane] in
                    pane?.commandWorkspace?.presentForkSheet(target)
                }
            }
        )
    }
}

/// The default (Enter / primary button) action for a selected row in `PCodeConversationTreeView`.
enum PCodeConversationTreePrimaryAction: Equatable, Sendable {
    case editAndFork(nodeID: String)
    case continueFromHere(nodeID: String)
    case jump(nodeID: String)
    case none

    /// Decide the default action for `row`:
    /// - Active-path user turn with prompt: **Edit prompt** (rewind before it and edit).
    /// - Inactive branch row: **Continue from here** (switch to that branch).
    /// - Active-path non-prompt / continuation before HEAD: **Continue from here**.
    /// - Active-path non-prompt at HEAD: **Jump**.
    static func forRow(_ row: PCodeConversationTreeRow) -> PCodeConversationTreePrimaryAction {
        guard !row.node.isSyntheticLive else { return .none }
        if !row.isOnActivePath {
            return .continueFromHere(nodeID: row.id)
        }
        if row.node.kind == .turn && !row.node.continuation && !row.node.prompt.isEmpty {
            return .editAndFork(nodeID: row.id)
        }
        if !row.isActiveHead {
            return .continueFromHere(nodeID: row.id)
        }
        return .jump(nodeID: row.id)
    }
}

extension PCodeSessionPane {
    /// The host to send control RPCs for this pane's session to.
    var controlHostID: String? {
        surface?.pcodeHost ?? hostID ?? hostStatus?.hostID ?? lastHostID ?? launchHostID
    }
}

/// Native Conversation Tree & Branch Browser.
///
/// - Clicking any row (active or inactive) selects it and reveals its inline action strip
///   without dismissing the sheet; pressing Return runs the row's primary action
///   (**Edit prompt** on an active prompt turn, **Continue from here** on an inactive branch).
/// - While a turn is running, branching actions show a disabled state with an explanatory
///   tooltip rather than failing silently.
struct PCodeConversationTreeView: View {
    private static let busyNavigationTooltip = "Wait for or cancel the current turn before switching branches"

    @ObservedObject var store: PCodeConversationTreeStore
    let actions: PCodeInspectorActions
    let initialSelectedNodeID: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchText: String = ""
    @State private var activeBranchOnly: Bool = false
    @State private var includeAsides: Bool = true
    @State private var includeCompactions: Bool = true
    @State private var collapsedBranchRoots: Set<String> = []
    @State private var selectedNodeID: String?
    @State private var scrollToSelectedRequest: Int = 0
    @State private var hoveredRowID: String?
    @State private var isNavigating: Bool = false
    @State private var statusBanner: String?

    init(
        store: PCodeConversationTreeStore,
        actions: PCodeInspectorActions,
        initialSelectedNodeID: String? = nil
    ) {
        self.store = store
        self.actions = actions
        self.initialSelectedNodeID = initialSelectedNodeID
        _selectedNodeID = State(initialValue: initialSelectedNodeID)
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasAsides: Bool {
        store.tree.nodesByID.values.contains { $0.kind == .aside }
    }

    private var hasCompactions: Bool {
        store.tree.nodesByID.values.contains { $0.kind == .compaction }
    }

    private var rows: [PCodeConversationTreeRow] {
        store.tree.flattenedRows(
            collapsedBranchRoots: collapsedBranchRoots,
            includeAsides: includeAsides,
            includeCompactions: includeCompactions,
            activeBranchOnly: activeBranchOnly,
            searchQuery: searchText
        )
    }

    private var selectedInactiveNode: PCodeConversationTurnNode? {
        guard let selectedNodeID,
              let node = store.tree.nodesByID[selectedNodeID],
              !store.tree.activePathSet().contains(selectedNodeID)
        else { return nil }
        return node
    }

    var body: some View {
        VStack(spacing: 0) {
            if store.tree.isEmpty {
                emptyState
            } else {
                toolbar
                Divider().opacity(0.5)

                if let statusBanner, !statusBanner.isEmpty {
                    bannerBar(statusBanner)
                    Divider().opacity(0.4)
                }

                treeList

                if let previewNode = selectedInactiveNode {
                    Divider().opacity(0.6)
                    inactivePreviewCard(previewNode)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focusEffectDisabled()
        .onChange(of: store.sessionID) { _, _ in
            searchText = ""
            selectedNodeID = nil
            collapsedBranchRoots.removeAll()
            statusBanner = nil
        }
        .onKeyPress(.downArrow) {
            moveSelection(delta: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            moveSelection(delta: -1)
            return .handled
        }
        .onKeyPress(.return) {
            return triggerSelectedPrimaryAction() ? .handled : .ignored
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    ZStack(alignment: .leading) {
                        if searchText.isEmpty {
                            Text("Filter turns…")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary.opacity(0.75))
                                .allowsHitTesting(false)
                        }
                        PCodeTreeSearchField(
                            text: $searchText,
                            onMove: { delta in moveSelection(delta: delta) },
                            onSubmit: { triggerSelectedPrimaryAction() }
                        )
                        .frame(height: 15)
                    }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05))
                )

                if store.tree.hasBranches || store.tree.inactiveNodeCount > 0 {
                    branchScopeToggle
                }
            }

            HStack(spacing: 8) {
                let turns = store.tree.turnCount
                let tips = store.tree.branchTipCount
                Text(
                    tips > 1
                        ? "\(turns) turn\(turns == 1 ? "" : "s") · \(tips) branches"
                        : "\(turns) turn\(turns == 1 ? "" : "s")"
                )
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)

                if store.isBusy {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 5, height: 5)
                        Text("Working · scroll-only")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if hasAsides {
                    filterTogglePill(
                        label: "/btw",
                        isOn: $includeAsides,
                        help: "Show or hide /btw side questions"
                    )
                }
                if hasCompactions {
                    filterTogglePill(
                        label: "Compactions",
                        isOn: $includeCompactions,
                        help: "Show or hide context compaction checkpoints"
                    )
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var branchScopeToggle: some View {
        HStack(spacing: 1) {
            scopeButton("All", selected: !activeBranchOnly) {
                activeBranchOnly = false
            }
            scopeButton("Active", selected: activeBranchOnly) {
                activeBranchOnly = true
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
    }

    private func scopeButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(selected ? Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.10) : .clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func filterTogglePill(label: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isOn.wrappedValue ? Color.primary : Color.secondary.opacity(0.65))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(isOn.wrappedValue ? 0.10 : 0.04))
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func bannerBar(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                statusBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.12 : 0.08))
    }

    // MARK: - Graph Layout Constants

    private let graphDotY: CGFloat = 15
    private let scrollBarWidth: CGFloat = 2.5
    private let scrollBarSpacing: CGFloat = 3.5

    private func laneWidth(for rows: [PCodeConversationTreeRow]) -> CGFloat {
        let maxIndent = rows.reduce(0) { max($0, $1.indentLevel) }
        if maxIndent >= 6 { return 12 }
        if maxIndent >= 4 { return 14 }
        return 16
    }

    // MARK: - Tree List

    private var treeList: some View {
        let currentRows = rows
        let laneW = laneWidth(for: currentRows)
        let startOutgoingTone = conversationStartOutgoingTone(for: currentRows)
        let isSearching = !trimmedSearchText.isEmpty
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !isSearching {
                        conversationStartRow(outgoingTone: startOutgoingTone, laneW: laneW)
                    }

                    ForEach(currentRows) { row in
                        treeRowView(row, laneW: laneW, isSearching: isSearching)
                            .id(row.id)
                    }

                    if currentRows.isEmpty && isSearching {
                        Text("No turns matching \"\(trimmedSearchText)\"")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .onAppear {
                if let targetID = initialSelectedNodeID {
                    DispatchQueue.main.async {
                        proxy.scrollTo(targetID, anchor: .center)
                    }
                }
            }
            .onChange(of: store.visibleTurnID) { _, newID in
                guard let newID,
                      trimmedSearchText.isEmpty,
                      hoveredRowID == nil,
                      selectedNodeID == nil
                else { return }
                withAnimation(PCodeMotion.scroll(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
            .onChange(of: scrollToSelectedRequest) { _, _ in
                guard let newID = selectedNodeID else { return }
                withAnimation(PCodeMotion.scroll(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    private func conversationStartOutgoingTone(
        for rows: [PCodeConversationTreeRow]
    ) -> PCodeConversationTreeRow.RailTone? {
        guard let first = rows.first else { return nil }
        if first.indentLevel == 0 {
            return first.incomingLaneTone
        }
        if let seg = first.railColumns.first, case .branch(let trunkAbove, _, _) = seg {
            return trunkAbove
        }
        return nil
    }

    private func conversationStartRow(
        outgoingTone: PCodeConversationTreeRow.RailTone?,
        laneW: CGFloat
    ) -> some View {
        let isActive = store.tree.activeID == nil
        let isHovered = hoveredRowID == "__start__"
        return HStack(spacing: 0) {
            Color.clear.frame(width: scrollBarWidth + scrollBarSpacing + laneW, height: 1)

            HStack(spacing: 6) {
                Text("Conversation start")
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? .primary : .secondary)

                if isActive {
                    headBadge
                }

                Spacer(minLength: 4)

                if isHovered && !isActive && actions.navigateTree != nil {
                    let startFreshDisabled = store.isBusy || isNavigating
                    Group {
                        Button {
                            triggerNavigate(nodeID: nil, edit: false)
                        } label: {
                            Text("Start fresh")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(startFreshDisabled ? Color.secondary.opacity(0.45) : Color.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color.primary.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(startFreshDisabled)
                    }
                    .help(store.isBusy ? Self.busyNavigationTooltip : "Switch to empty context (previous branches are kept)")
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.04) : .clear)
                .padding(.vertical, 1)
        )
        .overlay(alignment: .leading) {
            Canvas { ctx, size in
                let cx = laneW / 2
                let cy = size.height / 2
                let ringRadius: CGFloat = 3.5

                if let outgoingTone {
                    var stem = Path()
                    stem.move(to: CGPoint(x: cx, y: cy + ringRadius + 0.6))
                    stem.addLine(to: CGPoint(x: cx, y: size.height))
                    ctx.stroke(
                        stem,
                        with: .color(railColor(for: outgoingTone)),
                        lineWidth: railLineWidth(for: outgoingTone)
                    )
                }

                let ringRect = CGRect(
                    x: cx - ringRadius,
                    y: cy - ringRadius,
                    width: ringRadius * 2,
                    height: ringRadius * 2
                )
                ctx.stroke(
                    Path(ellipseIn: ringRect),
                    with: .color(isActive ? Color.accentColor : Color.secondary.opacity(0.55)),
                    lineWidth: isActive ? 1.8 : 1.25
                )
            }
            .frame(width: laneW)
            .padding(.leading, scrollBarWidth + scrollBarSpacing)
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredRowID = hovering ? "__start__" : (hoveredRowID == "__start__" ? nil : hoveredRowID)
        }
        .contextMenu {
            if !isActive {
                Button("Start fresh (empty context)") {
                    triggerNavigate(nodeID: nil, edit: false)
                }
                .disabled(store.isBusy || isNavigating || actions.navigateTree == nil)
            }
        }
    }

    private func treeRowView(_ row: PCodeConversationTreeRow, laneW: CGFloat, isSearching: Bool) -> some View {
        let isInViewport = row.isOnActivePath && store.visibleTurnID == row.id
        let isSelected = selectedNodeID == row.id
        let isHovered = hoveredRowID == row.id
        let canMutate = !store.isBusy && !isNavigating && !row.node.isSyntheticLive && actions.navigateTree != nil
        let gutterWidth = CGFloat(row.indentLevel + 1) * laneW

        return HStack(alignment: .top, spacing: 0) {
            // Left scroll-spy bar + reserved space for the continuous git-graph gutter overlay.
            Color.clear
                .frame(width: scrollBarWidth + scrollBarSpacing + gutterWidth, height: 1)

            // Row body.
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if row.node.kind == .turn {
                        Text("#\(row.turnNumber)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(row.isOnActivePath ? Color.secondary : Color.secondary.opacity(0.6))
                            .lineLimit(1)
                            .fixedSize()
                    } else if row.node.kind == .aside {
                        Text("/btw")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.purple.opacity(0.9))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(
                                Capsule().fill(Color.purple.opacity(0.14))
                            )
                            .lineLimit(1)
                            .fixedSize()
                    } else {
                        Text("Compacted")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(
                                Capsule().fill(Color.primary.opacity(0.08))
                            )
                            .lineLimit(1)
                            .fixedSize()
                    }

                    Text(rowTitle(row.node))
                        .font(.system(size: 11.5, weight: row.isActiveHead || isInViewport ? .semibold : .medium))
                        .foregroundStyle(row.isOnActivePath ? .primary : .secondary)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    if let forkFromTurn = actions.forkFromTurn, !row.node.isSyntheticLive, isHovered {
                        Button {
                            forkFromTurn(row.id, row.node.kind == .turn ? row.turnNumber : nil, row.node.promptExcerpt)
                        } label: {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 20, height: 16)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color.primary.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Fork into a new parallel session from this turn…")
                    }

                    if row.isActiveHead {
                        headBadge
                    } else if isInViewport {
                        viewportBadge
                    } else if row.isForkChild && !row.isOnActivePath && row.node.kind != .aside {
                        branchOriginBadge(parentTurnNumber: row.parentTurnNumber, parentKind: row.parentKind)
                    }
                }

                // Second line: assistant excerpt + compact metadata chips.
                HStack(spacing: 6) {
                    let excerpt = row.node.responseExcerpt
                    if !excerpt.isEmpty {
                        Text(excerpt)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary.opacity(row.isOnActivePath ? 0.85 : 0.6))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if row.visibleChildCount > 1 && !activeBranchOnly && !isSearching {
                        metaChip(
                            icon: "arrow.triangle.branch",
                            text: "\(row.visibleChildCount)",
                            tint: row.isOnActivePath ? Color.accentColor : .secondary
                        )
                    }
                    if row.node.toolCount > 0 {
                        metaChip(
                            icon: "wrench",
                            text: "\(row.node.toolCount)",
                            tint: row.node.failedToolCount > 0 ? .orange : .secondary
                        )
                    }
                    if row.node.editCount > 0 {
                        metaChip(
                            icon: "doc.badge.plus",
                            text: "\(row.node.editCount)",
                            tint: .secondary
                        )
                    }
                    if row.node.status == .failed {
                        statusChip("Failed", color: .red)
                    } else if row.node.status == .cancelled {
                        statusChip("Cancelled", color: .orange)
                    } else if row.node.status == .running {
                        statusChip("Live", color: .accentColor)
                    }
                }

                // Collapsed inactive branch toggle pill.
                if row.isCollapsibleBranchRoot {
                    Button {
                        toggleBranchCollapse(row.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: row.isCollapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(
                                row.isCollapsed
                                    ? "Show \(row.collapsedDescendantCount) more turn\(row.collapsedDescendantCount == 1 ? "" : "s")"
                                    : "Collapse branch"
                            )
                            .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 1)
                }

                // Inline quick-action strip when selected (never on hover, preventing vertical jitter).
                if isSelected && !row.node.isSyntheticLive {
                    let primary = PCodeConversationTreePrimaryAction.forRow(row)
                    let busyHelp = store.isBusy ? Self.busyNavigationTooltip : nil
                    HStack(spacing: 6) {
                        if !row.isOnActivePath {
                            rowActionButton(
                                "Continue from here",
                                icon: "play.fill",
                                isPrimary: primary == .continueFromHere(nodeID: row.id),
                                disabled: !canMutate,
                                helpText: busyHelp ?? "Switch to this branch and continue after this turn"
                            ) {
                                triggerNavigate(nodeID: row.id, edit: false)
                            }
                            if row.node.kind == .turn && !row.node.continuation && !row.node.prompt.isEmpty {
                                rowActionButton(
                                    "Edit prompt",
                                    icon: "square.and.pencil",
                                    disabled: !canMutate,
                                    helpText: busyHelp ?? "Rewind before this turn and edit its prompt in the composer"
                                ) {
                                    triggerNavigate(nodeID: row.id, edit: true)
                                }
                            }
                        } else {
                            if row.node.kind == .turn && !row.node.continuation && !row.node.prompt.isEmpty {
                                rowActionButton(
                                    "Edit prompt",
                                    icon: "square.and.pencil",
                                    isPrimary: primary == .editAndFork(nodeID: row.id),
                                    disabled: !canMutate,
                                    helpText: busyHelp ?? "Rewind before this turn and edit its prompt in the composer"
                                ) {
                                    triggerNavigate(nodeID: row.id, edit: true)
                                }
                            }
                            if !row.isActiveHead {
                                rowActionButton(
                                    "Continue",
                                    icon: "play.fill",
                                    isPrimary: primary == .continueFromHere(nodeID: row.id),
                                    disabled: !canMutate,
                                    helpText: busyHelp ?? "Restore context after this turn to branch from here"
                                ) {
                                    triggerNavigate(nodeID: row.id, edit: false)
                                }
                            }
                            rowActionButton(
                                "Jump",
                                icon: "arrow.up.and.down.text.horizontal",
                                isPrimary: primary == .jump(nodeID: row.id),
                                helpText: "Scroll the transcript to this turn"
                            ) {
                                actions.scrollToTurn(row.id)
                            }
                        }
                        if let forkFromTurn = actions.forkFromTurn {
                            rowActionButton(
                                "Fork session",
                                icon: "rectangle.on.rectangle",
                                helpText: "Fork into a new parallel session from this turn…"
                            ) {
                                forkFromTurn(row.id, row.node.kind == .turn ? row.turnNumber : nil, rowTitle(row.node))
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(rowBackground(isInViewport: isInViewport, isSelected: isSelected, isHovered: isHovered))
                .padding(.vertical, 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.45) : .clear,
                    lineWidth: 1
                )
                .padding(.vertical, 1.5)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .leading) {
            HStack(spacing: 0) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isInViewport ? Color.accentColor : .clear)
                    .frame(width: scrollBarWidth)
                    .padding(.vertical, 5)
                Spacer().frame(width: scrollBarSpacing)
                graphGutterView(for: row, laneW: laneW)
                    .frame(width: gutterWidth)
            }
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectedNodeID = row.id
        }
        .onHover { hovering in
            hoveredRowID = hovering ? row.id : (hoveredRowID == row.id ? nil : hoveredRowID)
        }
        .contextMenu {
            if row.isOnActivePath {
                Button("Scroll to turn") {
                    actions.scrollToTurn(row.id)
                }
            }
            if row.node.kind == .turn && !row.node.continuation && !row.node.prompt.isEmpty {
                Button("Edit prompt") {
                    triggerNavigate(nodeID: row.id, edit: true)
                }
                .disabled(!canMutate)
            }
            if !row.isActiveHead {
                Button("Continue from here") {
                    triggerNavigate(nodeID: row.id, edit: false)
                }
                .disabled(!canMutate)
            }
            if let forkFromTurn = actions.forkFromTurn, !row.node.isSyntheticLive {
                Button("Fork into new session from here…") {
                    forkFromTurn(row.id, row.node.kind == .turn ? row.turnNumber : nil, rowTitle(row.node))
                }
            }
            Divider()
            if !row.node.continuation && !row.node.prompt.isEmpty {
                Button("Copy prompt") {
                    actions.copyToClipboard(row.node.prompt)
                }
            }
            if !row.node.response.isEmpty {
                Button("Copy response") {
                    actions.copyToClipboard(row.node.response)
                }
            }
        }
    }

    // MARK: - Inactive Branch Preview Card

    private func inactivePreviewCard(_ node: PCodeConversationTurnNode) -> some View {
        let canMutate = !store.isBusy && !isNavigating && !node.isSyntheticLive && actions.navigateTree != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("Inactive branch preview")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Button {
                    selectedNodeID = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if node.continuation {
                        Label(
                            node.continuationKind?.label ?? "Continued from checkpoint",
                            systemImage: "arrow.clockwise"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    } else if !node.prompt.isEmpty {
                        Text(node.prompt)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                            )
                    }
                    if !node.response.isEmpty {
                        Text(node.response)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(node.responseExcerpt)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .italic()
                    }
                }
            }
            .frame(maxHeight: 160)

            HStack(spacing: 8) {
                Group {
                    Button {
                        triggerNavigate(nodeID: node.id, edit: false)
                    } label: {
                        Label("Continue from here", systemImage: "play.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canMutate)
                }
                .help(store.isBusy ? Self.busyNavigationTooltip : "Switch to this branch and continue after this turn")

                if node.kind == .turn && !node.continuation && !node.prompt.isEmpty {
                    Group {
                        Button {
                            triggerNavigate(nodeID: node.id, edit: true)
                        } label: {
                            Label("Edit prompt", systemImage: "square.and.pencil")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canMutate)
                    }
                    .help(store.isBusy ? Self.busyNavigationTooltip : "Rewind before this turn and edit its prompt in the composer")
                }

                if let forkFromTurn = actions.forkFromTurn, !node.isSyntheticLive {
                    let previewTurnNumber = node.kind == .turn
                        ? rows.first(where: { $0.id == node.id })?.turnNumber
                        : nil
                    Button {
                        forkFromTurn(node.id, previewTurnNumber, rowTitle(node))
                    } label: {
                        Label("Fork session…", systemImage: "rectangle.on.rectangle")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Fork into a new parallel session from this turn…")
                }

                Spacer(minLength: 4)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.025))
    }

    // MARK: - Subviews & Helpers

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary.opacity(0.7))
            Text("No conversation turns yet")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
            Text("Send a message to build the conversation tree. Select any turn to edit a prompt, switch branches, or jump to it.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 240)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private func railColor(for tone: PCodeConversationTreeRow.RailTone) -> Color {
        switch tone {
        case .active:
            return Color.accentColor.opacity(colorScheme == .dark ? 0.85 : 0.78)
        case .inactive:
            return Color.secondary.opacity(colorScheme == .dark ? 0.44 : 0.48)
        case .aside:
            return Color.purple.opacity(colorScheme == .dark ? 0.72 : 0.65)
        }
    }

    private func railLineWidth(for tone: PCodeConversationTreeRow.RailTone) -> CGFloat {
        tone == .active ? 1.75 : 1.35
    }

    private func graphGutterView(for row: PCodeConversationTreeRow, laneW: CGFloat) -> some View {
        Canvas { ctx, size in
            let dotY = min(graphDotY, size.height / 2)
            let ownX = CGFloat(row.indentLevel) * laneW + laneW / 2

            let dotRadius: CGFloat
            let isHollowGlyph: Bool
            switch row.node.kind {
            case .compaction:
                dotRadius = 4.2
                isHollowGlyph = !row.isOnActivePath
            case .aside:
                dotRadius = 3.0
                isHollowGlyph = false
            case .turn:
                dotRadius = row.isActiveHead ? 3.5 : 3.25
                isHollowGlyph = !row.isOnActivePath
            }
            // Inset stroke endpoints to the outer perimeter of hollow glyphs so rails never poke inside.
            let edgeInset: CGFloat = dotRadius + (isHollowGlyph ? 0.7 : 0)

            // 1. Draw ancestor lanes (pass-through verticals and curved branch elbows).
            for (col, segment) in row.railColumns.enumerated() {
                let x = CGFloat(col) * laneW + laneW / 2
                switch segment {
                case .empty:
                    break
                case .vertical(let tone):
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: 0))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(
                        line,
                        with: .color(railColor(for: tone)),
                        lineWidth: railLineWidth(for: tone)
                    )
                case .branch(let trunkAbove, let trunkBelow, let arm):
                    let curveStartY = max(0, dotY - 11)
                    let armEndX = ownX - edgeInset

                    if let trunkBelow {
                        // Curved branch arm peeling smoothly off this lane into the child dot.
                        var curve = Path()
                        curve.move(to: CGPoint(x: x, y: curveStartY))
                        curve.addCurve(
                            to: CGPoint(x: armEndX, y: dotY),
                            control1: CGPoint(x: x, y: dotY),
                            control2: CGPoint(x: x + (armEndX - x) * 0.45, y: dotY)
                        )
                        ctx.stroke(
                            curve,
                            with: .color(railColor(for: arm)),
                            style: StrokeStyle(lineWidth: railLineWidth(for: arm), lineCap: .butt)
                        )

                        // Continuing trunk runs straight from top to bottom.
                        if trunkAbove == trunkBelow {
                            var trunk = Path()
                            trunk.move(to: CGPoint(x: x, y: 0))
                            trunk.addLine(to: CGPoint(x: x, y: size.height))
                            ctx.stroke(
                                trunk,
                                with: .color(railColor(for: trunkBelow)),
                                lineWidth: railLineWidth(for: trunkBelow)
                            )
                        } else {
                            var topTrunk = Path()
                            topTrunk.move(to: CGPoint(x: x, y: 0))
                            topTrunk.addLine(to: CGPoint(x: x, y: dotY))
                            ctx.stroke(
                                topTrunk,
                                with: .color(railColor(for: trunkAbove)),
                                lineWidth: railLineWidth(for: trunkAbove)
                            )
                            var bottomTrunk = Path()
                            bottomTrunk.move(to: CGPoint(x: x, y: dotY))
                            bottomTrunk.addLine(to: CGPoint(x: x, y: size.height))
                            ctx.stroke(
                                bottomTrunk,
                                with: .color(railColor(for: trunkBelow)),
                                lineWidth: railLineWidth(for: trunkBelow)
                            )
                        }
                    } else {
                        // Last sibling: stroke vertical trunk + curved arm as one continuous path
                        // so translucent strokes never double-alpha at the join.
                        var combined = Path()
                        combined.move(to: CGPoint(x: x, y: 0))
                        if curveStartY > 0 {
                            combined.addLine(to: CGPoint(x: x, y: curveStartY))
                        }
                        combined.addCurve(
                            to: CGPoint(x: armEndX, y: dotY),
                            control1: CGPoint(x: x, y: dotY),
                            control2: CGPoint(x: x + (armEndX - x) * 0.45, y: dotY)
                        )
                        ctx.stroke(
                            combined,
                            with: .color(railColor(for: arm)),
                            style: StrokeStyle(lineWidth: railLineWidth(for: arm), lineCap: .butt)
                        )
                    }
                }
            }

            // 2. Incoming vertical segment in this node's own lane (top of row to dot).
            if let incoming = row.incomingLaneTone {
                var line = Path()
                line.move(to: CGPoint(x: ownX, y: 0))
                line.addLine(to: CGPoint(x: ownX, y: max(0, dotY - edgeInset)))
                ctx.stroke(
                    line,
                    with: .color(railColor(for: incoming)),
                    lineWidth: railLineWidth(for: incoming)
                )
            }

            // 3. Outgoing vertical segment in this node's own lane (dot to bottom of row).
            if let outgoing = row.outgoingLaneTone {
                var line = Path()
                line.move(to: CGPoint(x: ownX, y: min(size.height, dotY + edgeInset)))
                line.addLine(to: CGPoint(x: ownX, y: size.height))
                ctx.stroke(
                    line,
                    with: .color(railColor(for: outgoing)),
                    lineWidth: railLineWidth(for: outgoing)
                )
            }

            // 4. Node glyph centered at (ownX, dotY).
            switch row.node.kind {
            case .compaction:
                var diamond = Path()
                diamond.move(to: CGPoint(x: ownX, y: dotY - dotRadius))
                diamond.addLine(to: CGPoint(x: ownX + dotRadius, y: dotY))
                diamond.addLine(to: CGPoint(x: ownX, y: dotY + dotRadius))
                diamond.addLine(to: CGPoint(x: ownX - dotRadius, y: dotY))
                diamond.closeSubpath()
                if row.isOnActivePath {
                    ctx.fill(diamond, with: .color(Color.accentColor))
                } else {
                    ctx.stroke(diamond, with: .color(Color.secondary.opacity(0.65)), lineWidth: 1.35)
                }
            case .aside:
                let haloRect = CGRect(x: ownX - 5.2, y: dotY - 5.2, width: 10.4, height: 10.4)
                ctx.fill(Path(ellipseIn: haloRect), with: .color(Color.purple.opacity(0.16)))
                let dotRect = CGRect(
                    x: ownX - dotRadius,
                    y: dotY - dotRadius,
                    width: dotRadius * 2,
                    height: dotRadius * 2
                )
                ctx.fill(Path(ellipseIn: dotRect), with: .color(Color.purple.opacity(0.88)))
            case .turn:
                if row.isActiveHead {
                    let haloRect = CGRect(x: ownX - 6.5, y: dotY - 6.5, width: 13, height: 13)
                    ctx.fill(Path(ellipseIn: haloRect), with: .color(Color.accentColor.opacity(0.22)))
                    let dotRect = CGRect(
                        x: ownX - dotRadius,
                        y: dotY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(Color.accentColor))
                } else if row.isOnActivePath {
                    let dotRect = CGRect(
                        x: ownX - dotRadius,
                        y: dotY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(Color.accentColor.opacity(0.9)))
                } else {
                    let dotRect = CGRect(
                        x: ownX - dotRadius,
                        y: dotY - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    ctx.stroke(
                        Path(ellipseIn: dotRect),
                        with: .color(Color.secondary.opacity(0.65)),
                        lineWidth: 1.4
                    )
                }
            }
        }
    }

    private func branchOriginBadge(
        parentTurnNumber: Int?,
        parentKind: PCodeConversationTurnNode.Kind?
    ) -> some View {
        let label: String
        switch parentKind {
        case .compaction:
            label = "from compact"
        case .aside:
            label = "from /btw"
        case .turn:
            label = parentTurnNumber.map { "from #\($0)" } ?? "from start"
        case nil:
            label = "from start"
        }
        return HStack(spacing: 2.5) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 7.5, weight: .semibold))
            Text(label)
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
        }
        .foregroundStyle(.secondary.opacity(0.85))
        .padding(.horizontal, 4.5)
        .padding(.vertical, 1)
        .background(
            Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06))
        )
        .lineLimit(1)
        .fixedSize()
    }

    private var headBadge: some View {
        Text("HEAD")
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(
                Capsule().fill(Color.accentColor.opacity(0.16))
            )
            .lineLimit(1)
            .fixedSize()
    }

    private var viewportBadge: some View {
        Text("IN VIEW")
            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1)
            .background(
                Capsule().fill(Color.primary.opacity(0.08))
            )
            .lineLimit(1)
            .fixedSize()
    }

    private func metaChip(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: icon)
                .font(.system(size: 8.5))
            Text(text)
                .font(.system(size: 9.5, design: .monospaced))
        }
        .foregroundStyle(tint.opacity(0.85))
        .lineLimit(1)
        .fixedSize()
    }

    private func statusChip(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 0.5)
            .background(
                Capsule().fill(color.opacity(0.14))
            )
            .lineLimit(1)
            .fixedSize()
    }

    private func rowActionButton(
        _ title: String,
        icon: String,
        isPrimary: Bool = false,
        disabled: Bool = false,
        helpText: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        let fg: Color
        let bg: Color
        if isPrimary {
            fg = disabled ? Color.secondary.opacity(0.50) : Color.white
            bg = disabled
                ? Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06)
                : Color.accentColor
        } else {
            fg = disabled ? Color.secondary.opacity(0.45) : Color.primary.opacity(0.85)
            bg = Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06)
        }
        return Group {
            Button(action: action) {
                HStack(spacing: 3) {
                    Image(systemName: icon)
                        .font(.system(size: 9))
                    Text(title)
                        .font(.system(size: 10, weight: isPrimary ? .semibold : .medium))
                }
                .foregroundStyle(fg)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(bg)
                )
            }
            .buttonStyle(.plain)
            .disabled(disabled)
        }
        .help(helpText ?? "")
    }

    private func moveSelection(delta: Int) {
        let currentRows = rows
        guard !currentRows.isEmpty else { return }
        if let selectedNodeID,
           let idx = currentRows.firstIndex(where: { $0.id == selectedNodeID })
        {
            let nextIdx = max(0, min(currentRows.count - 1, idx + delta))
            self.selectedNodeID = currentRows[nextIdx].id
        } else {
            self.selectedNodeID = delta >= 0 ? currentRows.first?.id : currentRows.last?.id
        }
        scrollToSelectedRequest &+= 1
    }

    private func triggerSelectedPrimaryAction() -> Bool {
        guard let selectedNodeID,
              let row = rows.first(where: { $0.id == selectedNodeID })
        else { return false }
        let primary = PCodeConversationTreePrimaryAction.forRow(row)
        let canMutate = !store.isBusy && !isNavigating && !row.node.isSyntheticLive && actions.navigateTree != nil
        switch primary {
        case .editAndFork(let nodeID):
            guard canMutate else {
                if store.isBusy { statusBanner = Self.busyNavigationTooltip + "." }
                return true
            }
            triggerNavigate(nodeID: nodeID, edit: true)
            return true
        case .continueFromHere(let nodeID):
            guard canMutate else {
                if store.isBusy { statusBanner = Self.busyNavigationTooltip + "." }
                return true
            }
            triggerNavigate(nodeID: nodeID, edit: false)
            return true
        case .jump(let nodeID):
            actions.scrollToTurn(nodeID)
            return true
        case .none:
            return false
        }
    }

    private func rowTitle(_ node: PCodeConversationTurnNode) -> String {
        if node.kind == .compaction {
            return node.prompt.isEmpty ? "Context compaction" : node.promptExcerpt
        }
        if let continuation = node.continuationKind {
            return continuation.label
        }
        let excerpt = node.promptExcerpt
        return excerpt.isEmpty ? "(continuation)" : excerpt
    }

    private func rowBackground(isInViewport: Bool, isSelected: Bool, isHovered: Bool) -> Color {
        if isInViewport {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.13 : 0.09)
        }
        if isSelected {
            return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07)
        }
        if isHovered {
            return Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04)
        }
        return .clear
    }

    private func toggleBranchCollapse(_ nodeID: String) {
        if collapsedBranchRoots.contains(nodeID) {
            collapsedBranchRoots.remove(nodeID)
        } else {
            collapsedBranchRoots.insert(nodeID)
        }
    }

    private func triggerNavigate(nodeID: String?, edit: Bool) {
        guard let navigateTree = actions.navigateTree else { return }
        statusBanner = nil
        isNavigating = true
        navigateTree(nodeID, edit) { result in
            isNavigating = false
            switch result {
            case .success(let draft):
                if edit, !draft.isEmpty {
                    actions.insertIntoComposer(draft)
                }
                selectedNodeID = nil
            case .failure(let error):
                statusBanner = error.localizedDescription
            }
        }
    }
}

/// AppKit-backed filter input for `PCodeConversationTreeView` that forwards ↑/↓ and Return
/// to the tree selection while typing in the search field.
private struct PCodeTreeSearchField: NSViewRepresentable {
    @Binding var text: String
    let onMove: (Int) -> Void
    let onSubmit: () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 11.5)
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PCodeTreeSearchField

        init(_ parent: PCodeTreeSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onMove(-1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onMove(1)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                return parent.onSubmit()
            default:
                return false
            }
        }
    }
}
