import AppKit
import Combine
import SwiftUI

private struct PCodeOverviewHidesComposerKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True while the docked sub-agents tray is open and the main composer is tucked away
    /// so the conversation transcript above keeps more room.
    var pcodeOverviewHidesComposer: Bool {
        get { self[PCodeOverviewHidesComposerKey.self] }
        set { self[PCodeOverviewHidesComposerKey.self] = newValue }
    }
}

/// Per session, not per window: switching sessions should not zoom or dismiss another team.
@MainActor
final class PCodeAgentOverviewState: ObservableObject {
    enum Mode { case hidden, collapsed, docked, expanded }
    @Published private(set) var mode: Mode = .hidden
    @Published var focusedID: String?
    @Published var threadID: String?
    /// When false (the default), docking the tray hides the main composer card so more of
    /// the transcript stays visible above; the toolbar button toggles it back in place.
    @Published var composerVisibleWhileDocked = false
    /// Set when the user explicitly clicks "Hide composer" while docked, so a saved draft
    /// does not immediately fight the toggle and pop the composer back open.
    private(set) var userHidComposer = false
    /// Per-card override when the user clicks to open or fold a finished card while others run.
    @Published private var folds: [String: Bool] = [:]
    var readThrough: [String: String] = [:]
    private var prefersCollapsed = false
    // Alongside and Peek have no split. Resolve an explicit request made there
    // against the promoted pane's first measurement, not the previous window size.
    private var pendingOpen = false
    var canDock: Bool? {
        didSet {
            guard let canDock, pendingOpen else { return }
            pendingOpen = false
            if !canDock, mode == .docked { mode = .expanded }
        }
    }
    var inspectorOverlays = false
    private var inputs: [String: PCodeAgentOverviewSteering] = [:]

    /// True while the docked tray has tucked the main composer away.
    var hidesComposerWhenDocked: Bool {
        mode == .docked && canDock != false && !composerVisibleWhileDocked
    }

    func toggleComposerWhileDocked() {
        setComposerVisibleWhileDocked(!composerVisibleWhileDocked, explicit: true)
    }

    func setComposerVisibleWhileDocked(_ visible: Bool, explicit: Bool = false) {
        if explicit {
            userHidComposer = !visible
        } else if visible {
            userHidComposer = false
        }
        if composerVisibleWhileDocked != visible {
            composerVisibleWhileDocked = visible
        }
    }

    /// Auto-reveal the composer when a pre-existing draft or popover is active on dock,
    /// unless the user explicitly tucked it away for this docked stretch.
    func syncComposerForDocked(hasDraft: Bool, hasPopover: Bool) {
        guard mode == .docked, !composerVisibleWhileDocked, !userHidComposer else { return }
        if hasDraft || hasPopover {
            composerVisibleWhileDocked = true
        }
    }

    /// Keep unsent text and in-flight replies through a collapse or a session switch.
    func input(for id: String) -> PCodeAgentOverviewSteering {
        if let input = inputs[id] { return input }
        let input = PCodeAgentOverviewSteering()
        inputs[id] = input
        return input
    }

    func workersChanged(_ agents: [PCodeInspectorAgentItem]) {
        if !inputs.isEmpty {
            let active = Set(agents.lazy.filter(\.isActive).map(\.id))
            inputs = inputs.filter { active.contains($0.key) }
        }
        if !folds.isEmpty {
            let finished = Set(agents.lazy.filter { !$0.isActive }.map(\.id))
            let kept = folds.filter { finished.contains($0.key) }
            if kept.count != folds.count { folds = kept }
        }
        if let focusedID, !agents.contains(where: { $0.id == focusedID }) { self.focusedID = nil }
        // A live delegation shows only the bar. Opening the tray is an explicit action.
        if mode == .hidden, agents.contains(where: \.isActive) {
            collapse()
        }
    }

    func open(callID: String? = nil) {
        if threadID != nil, let callID { threadID = callID }
        focusedID = callID
        prefersCollapsed = false
        if mode != .expanded {
            pendingOpen = canDock == nil
            mode = canDock == false ? .expanded : .docked
        }
    }

    func collapse() {
        pendingOpen = false
        prefersCollapsed = true
        composerVisibleWhileDocked = false
        userHidComposer = false
        mode = .collapsed
    }

    func toggleExpanded() {
        pendingOpen = false
        if mode == .expanded {
            mode = prefersCollapsed ? .collapsed : .docked
        } else {
            mode = .expanded
        }
    }

    func dismiss() {
        pendingOpen = false
        if mode != .hidden { mode = .hidden }
        if focusedID != nil { focusedID = nil }
        if threadID != nil { threadID = nil }
        if composerVisibleWhileDocked { composerVisibleWhileDocked = false }
        userHidComposer = false
        if !folds.isEmpty { folds.removeAll() }
        inputs.removeAll()
    }

    /// Activity owns the full history. Here, keep just the latest team and any still-running
    /// workers, plus an older card explicitly opened from the transcript. Live workers come
    /// ahead of finished ones (creation order within each group).
    func cards(in agents: [PCodeInspectorAgentItem]) -> [PCodeInspectorAgentItem] {
        let latest = agents.compactMap(\.turnIndex).max()
        return agents.filter { $0.isActive || $0.turnIndex == latest || $0.id == focusedID }
            .sorted { ($0.isActive ? 0 : 1, $0.createdSequence) < ($1.isActive ? 0 : 1, $1.createdSequence) }
    }

    /// Whether a finished card collapses to its single-line header while other workers are
    /// still running. Returns `nil` when folding does not apply (live, focused, or all done).
    func folded(_ agent: PCodeInspectorAgentItem, in cards: [PCodeInspectorAgentItem]) -> Bool? {
        guard !agent.isActive, agent.id != focusedID, cards.contains(where: \.isActive) else { return nil }
        return folds[agent.id] ?? true
    }

    func setFolded(_ id: String, _ folded: Bool) { folds[id] = folded }
}

struct PCodeAgentOverviewSize {
    static let bar: CGFloat = 30
    static let minimum: CGFloat = bar + PCodeOverviewLayout.minimumHeight + PCodeOverviewLayout.gap
    let height: CGFloat
    let maximum: CGFloat
    let docked: CGFloat
    /// Whether the pane is tall enough to dock the tray alongside the conversation and composer.
    /// Evaluated against the full reserve so toggling the composer never collapses the tray.
    let fits: Bool

    init(height: CGFloat, shell: Bool, fraction: Double, composerHidden: Bool = false) {
        self.height = height
        let baseReserve: CGFloat = shell ? 300 : 212
        let topReserve: CGFloat = shell ? 300 : (composerHidden ? 140 : 212)
        fits = max(0, height - baseReserve) >= Self.minimum
        maximum = max(0, height - topReserve)
        docked = min(maximum, max(Self.minimum, (height * fraction).rounded()))
    }

    func resultsHeight(half: Bool, barHeight: CGFloat) -> CGFloat {
        min(max(0, maximum - barHeight), (height / (half ? 2 : 3)).rounded())
    }

    /// The grid's available height when the tray ceiling is `ceiling`.
    static func gridLimit(_ ceiling: CGFloat) -> CGFloat {
        max(0, ceiling - bar - PCodeOverviewLayout.gap)
    }

    /// A docked tray shrinks to what its cards need (`content`), capped at `docked`.
    func fitted(_ content: CGFloat) -> CGFloat {
        guard content.isFinite else { return docked }
        let needed = Self.bar + max(PCodeOverviewLayout.floor, content.rounded(.up)) + PCodeOverviewLayout.gap
        return min(docked, needed)
    }

    /// Divider follows the pointer from the tray's current fitted edge (which may be below
    /// `minimum`) without snapping away on drag start.
    func dragged(from start: CGFloat, by translation: CGFloat) -> CGFloat {
        min(maximum, max(min(Self.minimum, start), start - translation))
    }

    /// Ceiling persisted after a drag: dragging a short tray up slightly does not lower an
    /// existing higher ceiling, while dragging down or past the old ceiling updates it.
    func ceiling(afterDragFrom start: CGFloat, to end: CGFloat) -> CGFloat {
        min(maximum, end < start ? max(Self.minimum, end) : max(docked, end))
    }

    func visibleHeight(_ mode: PCodeAgentOverviewState.Mode) -> CGFloat {
        switch mode {
        case .hidden: return 0
        case .collapsed: return min(height, Self.bar)
        case .docked: return fits ? docked : min(height, Self.bar)
        case .expanded: return height
        }
    }
}

/// The conversation stays mounted at a single structural position even when the grid covers it.
struct PCodeAgentOverviewSplit<Conversation: View>: View {
    let pane: PCodeSessionPane
    @ObservedObject var viewMode: PCodeSessionViewModeState
    @ObservedObject var state: PCodeAgentOverviewState
    @ObservedObject var store: PCodeInspectorAgentsStore
    @AppStorage("PCodeResultsSplitHalf") private var halfHeight = false
    @Environment(\.pcodeWorkspace) private var workspace
    let actions: PCodeInspectorActions
    let background: Color
    let foreground: Color
    let inspectorOverlays: Bool
    let covered: Bool
    @ViewBuilder let conversation: () -> Conversation

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("PCodeAgentOverviewFraction") private var fraction = 0.50
    @State private var dragStart: CGFloat?
    @State private var dragHeight: CGFloat?
    /// Natural height reported by `PCodeOverviewGrid`; nil when no cards are mounted.
    @State private var fittedContent: CGFloat?
    /// Latest finite measurement buffered while a pull gesture holds `fittedContent` steady.
    @State private var latestFittedContent: CGFloat?
    /// How much of the collapsed tray a scroll-down pull has revealed above the bar.
    @State private var pullHeight: CGFloat?
    @State private var composerHasDraft = false
    @State private var draftObservedPane: UUID?
    @State private var hovering = false
    @State private var previousPane: UUID?

    var body: some View {
        GeometryReader { geometry in
            let cards = state.cards(in: store.agents)
            let wantsHideComposer = state.mode == .docked && !state.composerVisibleWhileDocked
            let size = PCodeAgentOverviewSize(
                height: geometry.size.height, shell: pane.shellVisible,
                fraction: fraction, composerHidden: wantsHideComposer)
            let expanded = state.mode == .expanded
            let docked = state.mode == .docked && size.fits
            let hidesComposer = docked && !state.composerVisibleWhileDocked
            let pulling = state.mode == .collapsed && size.fits ? pullHeight : nil
            let collapsed = !(expanded || docked) && pulling == nil
            let fullCeiling = state.threadID != nil || state.focusedID != nil || cards.isEmpty
            let dockedHeight: CGFloat = {
                guard !fullCeiling, let fittedContent else { return size.docked }
                return size.fitted(fittedContent)
            }()
            let height = docked ? (dragHeight ?? dockedHeight)
                : pulling.map { PCodeAgentOverviewSize.bar + $0 } ?? size.visibleHeight(state.mode)
            let gridCeiling = expanded
                ? PCodeAgentOverviewSize.gridLimit(size.height)
                : PCodeAgentOverviewSize.gridLimit(dragHeight ?? size.docked)
            // Share the lower slot. An open worker grid takes precedence over the preview.
            let previewHeight = viewMode.mode == .split && collapsed && pane.composer != nil && !pane.isBlank
                ? size.resultsHeight(half: halfHeight, barHeight: height) : 0
            ZStack(alignment: .bottom) {
                conversation()
                    .environment(\.pcodeTranscriptPausePolicy, .coverage(covered: covered || expanded))
                    .environment(\.pcodeOverviewHidesComposer, hidesComposer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, expanded ? dockedHeight : height + previewHeight)
                    .allowsHitTesting(!expanded)
                    .accessibilityHidden(expanded)
                if previewHeight > 0, let session = pane.composer {
                    PCodeResultsTray(pane: pane, session: session, workspace: workspace,
                        theme: .make(background: NSColor(background), foreground: NSColor(foreground)),
                        width: geometry.size.width, halfHeight: $halfHeight)
                        .id(pane.id)
                        .frame(height: previewHeight)
                        .clipped()
                        .padding(.bottom, height)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if state.mode != .hidden {
                    tray(cards, collapsed: collapsed, expanded: expanded, docked: docked, gridLimit: gridCeiling)
                        .id(pane.id)
                        // A pull reveals the tray's docked layout rather than relaying it out
                        // per event (the conversation above still follows the height).
                        .frame(height: pulling == nil ? height : dockedHeight, alignment: .top)
                        .frame(height: height, alignment: .top)
                        .clipped()
                        .background(background)
                        .overlay(alignment: .top) { divider(size, currentHeight: dockedHeight, draggable: docked) }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
            .background {
                PCodeAgentOverviewPullRouter(
                    enabled: state.mode == .collapsed && size.fits && !covered && !cards.isEmpty,
                    distance: max(0, dockedHeight - PCodeAgentOverviewSize.bar),
                    onTrack: { pullHeight = $0 },
                    onRelease: { open in
                        let motion = PCodeMotion.panel(reduceMotion: reduceMotion)
                        if open {
                            withAnimation(motion) {
                                pullHeight = nil
                                state.open(callID: state.focusedID)
                            }
                        } else if #available(macOS 14, *) {
                            // Keep the cards mounted until the tray is back down to its bar.
                            withAnimation(motion) { pullHeight = 0 } completion: {
                                if pullHeight == 0 { pullHeight = nil }
                            }
                        } else {
                            withAnimation(motion) { pullHeight = nil }
                        }
                    })
                    .id(pane.id)
            }
            .background {
                // Reset geometry and focus on a pane switch, even between two expanded
                // grids of equal size, without remounting the conversation.
                Color.clear
                    .onChange(of: size.fits, initial: true) { _, fits in state.canDock = fits }
                    .onChange(of: inspectorOverlays, initial: true) { _, overlays in state.inspectorOverlays = overlays }
                    .onChange(of: expanded, initial: true) { _, _ in pane.setAgentOverviewMounted(true) }
                    .onChange(of: hidesComposer) { _, _ in pane.setAgentOverviewMounted(true) }
                    .onReceive(pane.composer?.$hasDraft.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { draft in
                        let samePane = draftObservedPane == pane.id
                        draftObservedPane = pane.id
                        let becameDraft = samePane && draft && !composerHasDraft
                        composerHasDraft = draft
                        guard state.mode == .docked, !state.composerVisibleWhileDocked else { return }
                        if becameDraft {
                            state.setComposerVisibleWhileDocked(true)
                        } else if draft {
                            state.syncComposerForDocked(hasDraft: true, hasPopover: false)
                        }
                    }
                    .onDisappear {
                        state.canDock = nil
                        pane.setAgentOverviewMounted(false)
                    }
                    .id(pane.id)
            }
            .animation(previousPane == pane.id ? PCodeMotion.panel(reduceMotion: reduceMotion) : nil,
                       value: state.mode)
            .animation(previousPane == pane.id && dragStart == nil
                       ? PCodeMotion.panel(reduceMotion: reduceMotion) : nil,
                       value: state.composerVisibleWhileDocked)
            .background(PCodeInspectorEscapeMonitor(enabled: expanded && !covered) {
                if state.threadID != nil { state.threadID = nil }
                else if state.focusedID != nil { state.focusedID = nil }
                else { state.toggleExpanded(); pane.focusInput() }
            })
        }
        .onAppear { previousPane = pane.id }
        .onChange(of: pane.id) { _, id in
            previousPane = id
            dragStart = nil
            dragHeight = nil
            fittedContent = nil
            latestFittedContent = nil
            pullHeight = nil
            composerHasDraft = pane.composer?.hasDraft ?? false
            draftObservedPane = nil
            if state.mode == .docked {
                state.syncComposerForDocked(
                    hasDraft: pane.composer?.hasDraft ?? false,
                    hasPopover: pane.composer?.hasActivePopoverOrMenu ?? false)
            }
        }
        .onChange(of: viewMode.mode) { _, mode in
            if mode == .split, state.mode == .docked { state.collapse() }
        }
        .onChange(of: state.mode, initial: true) { _, newMode in
            if newMode == .docked, viewMode.mode == .split {
                viewMode.select(.activity, sessionID: pane.sessionID)
            }
            pullHeight = nil
            if newMode == .hidden {
                fittedContent = nil
                latestFittedContent = nil
            } else if newMode == .docked {
                state.syncComposerForDocked(
                    hasDraft: pane.composer?.hasDraft ?? false,
                    hasPopover: pane.composer?.hasActivePopoverOrMenu ?? false)
            }
        }
        .onChange(of: pullHeight == nil) { _, idle in
            if idle, let latest = latestFittedContent,
               fittedContent == nil || abs((fittedContent ?? 0) - latest) > 0.5
            {
                fittedContent = latest
            }
        }
    }

    private func tray(_ cards: [PCodeInspectorAgentItem],
                      collapsed: Bool, expanded: Bool, docked: Bool,
                      gridLimit: CGFloat) -> some View {
        let base = NSColor(background)
        let surface = base.blended(withFraction: base.isLightColor ? 0.92 : 0.07, of: .white) ?? base
        let theme = PCodeTranscriptTheme.make(background: surface, foreground: NSColor(foreground))
        let foldedIDs = Set(cards.compactMap { state.folded($0, in: cards) == true ? $0.id : nil })
        return VStack(spacing: 0) {
            toolbar(cards, collapsed: collapsed, expanded: expanded, docked: docked)
            if !collapsed {
                if cards.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "rectangle.grid.2x2").font(.title).foregroundStyle(.tertiary)
                        Text("No sub-agents yet").font(.headline)
                        Text("When this session delegates work, follow it here.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { fittedContent = nil }
                } else {
                    PCodeOverviewGrid(
                        items: cards,
                        focusedID: state.focusedID,
                        foldedIDs: foldedIDs,
                        heightLimit: gridLimit,
                        onFittedHeight: { newHeight in
                            guard newHeight.isFinite, newHeight > 0 else { return }
                            latestFittedContent = newHeight
                            guard pullHeight == nil else { return }
                            if fittedContent == nil || abs((fittedContent ?? 0) - newHeight) > 0.5 {
                                fittedContent = newHeight
                            }
                        }
                    ) { agent in
                        let fold = state.folded(agent, in: cards)
                        PCodeAgentOverviewCard(
                            agent: agent, agentsStore: store, actions: actions,
                            focused: state.focusedID == agent.id, canFocus: cards.count > 1,
                            folded: fold,
                            toggleFold: fold.map { current in { state.setFolded(agent.id, !current) } },
                            theme: theme, sessionDirectory: pane.filesStore.sessionDirectory
                        ) {
                            withAnimation(PCodeMotion.panel(reduceMotion: reduceMotion)) {
                                state.focusedID = state.focusedID == agent.id ? nil : agent.id
                            }
                        }
                    }
                    // Keep the grid's native scroll hosts mounted while comparing views.
                    .opacity(state.threadID == nil ? 1 : 0)
                    .disabled(state.threadID != nil)
                    .allowsHitTesting(state.threadID == nil)
                    .accessibilityHidden(state.threadID != nil)
                    .overlay {
                        if let selected = state.threadID {
                            PCodeAgentThreads(store: store, selected: selected, actions: actions,
                                              theme: theme, sessionDirectory: pane.filesStore.sessionDirectory)
                        }
                    }
                    .padding([.horizontal, .bottom], 10)
                }
            }
        }
        .background(Color.primary.opacity(theme.isDark ? 0.026 : 0.035))
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sub-agent-overview")
    }

    private func toolbar(_ cards: [PCodeInspectorAgentItem],
                         collapsed: Bool, expanded: Bool, docked: Bool) -> some View {
        let waiting = cards.filter(PCodeSessionAgents.isWaiting)
        let running = cards.filter(\.isActive).count - waiting.count
        let failed = cards.filter { $0.status == .failed }.count
        let summary: String = {
            if running > 0 {
                return failed > 0 ? "\(running) running · \(failed) failed" : "\(running) running"
            }
            if failed > 0 { return "\(failed) failed" }
            return "\(cards.count) finished"
        }()
        let disclosure = collapsed ? "Show sub-agents" : "Collapse sub-agents"
        return HStack(spacing: 6) {
            Button { togglePane(collapsed: collapsed, empty: cards.isEmpty) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.grid.2x2").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text("Sub-agents").fontWeight(.semibold)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(disclosure)
            if !cards.isEmpty && (running > 0 || waiting.isEmpty || failed > 0) {
                ViewThatFits(in: .horizontal) {
                    Text(summary).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    Color.clear.frame(width: 0, height: 1)
                }
            }
            if let first = waiting.first {
                Button {
                    state.open(callID: first.id)
                } label: {
                    Label("\(waiting.count) waiting", systemImage: "questionmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(NSColor(background).isLightColor ? Color(red: 0.66, green: 0.31, blue: 0.02) : .orange)
                        .padding(.horizontal, 6).padding(.vertical, 1.5)
                        .background(Color.orange.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Go to the waiting sub-agent")
                .layoutPriority(1)
            }
            Spacer(minLength: 0)
            if docked {
                Button {
                    state.toggleComposerWhileDocked()
                    if state.composerVisibleWhileDocked { pane.focusInput() }
                } label: {
                    let showing = state.composerVisibleWhileDocked
                    let title = showing ? "Hide composer" : (composerHasDraft ? "Composer (draft)" : "Composer")
                    Label(title,
                          systemImage: showing ? "keyboard.chevron.compact.down" : "square.and.pencil")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle((showing || composerHasDraft) ? Color.accentColor : .primary)
                }
                .buttonStyle(.borderless)
                .padding(.trailing, 4)
                .help(state.composerVisibleWhileDocked
                      ? "Hide main composer to show more of the conversation"
                      : (composerHasDraft
                         ? "Show main composer (your unsent draft is saved)"
                         : "Show main composer to message the lead session"))
            }
            if !cards.isEmpty {
                if !collapsed {
                    Button {
                        state.threadID = state.threadID == nil ? state.focusedID ?? waiting.first?.id ?? cards.last?.id : nil
                    } label: {
                        Label(state.threadID == nil ? "Threads" : "Cards",
                              systemImage: state.threadID == nil ? "bubble.left.and.bubble.right" : "rectangle.grid.2x2")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .padding(.trailing, 2)
                    .help(state.threadID == nil ? "Show worker conversations" : "Return to worker cards")
                }
                PCodeInspectorIconButton(systemImage: "list.bullet.rectangle", label: "Inspect in Activity") {
                    if expanded { state.toggleExpanded() }
                    pane.inspectorState.activityFilter = .agents
                    let target = state.threadID.flatMap { store.currentConversationAgent($0)?.id }
                    pane.inspectorState.openAgent(callID: target ?? state.focusedID)
                }
            }
            PCodeInspectorIconButton(
                systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: expanded ? "Restore conversation" : "Expand sub-agents"
            ) {
                state.toggleExpanded()
                if expanded { pane.focusInput() }
            }
            PCodeInspectorIconButton(systemImage: cards.isEmpty ? "xmark" : (collapsed ? "chevron.up" : "chevron.down"),
                                     label: cards.isEmpty ? "Close sub-agents" : disclosure) {
                togglePane(collapsed: collapsed, empty: cards.isEmpty)
            }
        }
        .font(.system(size: 11.5))
        .lineLimit(1)
        .padding(.leading, 12).padding(.trailing, 8)
        .frame(height: PCodeAgentOverviewSize.bar)
    }

    private func togglePane(collapsed: Bool, empty: Bool) {
        if empty { state.dismiss() }
        else if collapsed {
            state.open(callID: state.focusedID)
            return
        } else { state.collapse() }
        pane.focusInput()
    }

    private func divider(_ size: PCodeAgentOverviewSize, currentHeight: CGFloat, draggable: Bool) -> some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(height: 1)
            .overlay {
                if draggable {
                    Capsule()
                        .fill(hovering || dragStart != nil ? Color.accentColor : Color.secondary.opacity(0.35))
                        .frame(width: 32, height: 3)
                        .frame(maxWidth: .infinity).frame(height: 10)
                        .contentShape(Rectangle())
                        .backport.pointerStyle(.resizeUpDown)
                        .onHover { hovering = $0 }
                        .gesture(DragGesture(coordinateSpace: .global)
                            .onChanged { drag in
                                let start = dragStart ?? currentHeight
                                dragStart = start
                                dragHeight = size.dragged(from: start, by: drag.translation.height)
                            }
                            .onEnded { _ in
                                if let start = dragStart, let dragHeight {
                                    let next = size.ceiling(afterDragFrom: start, to: dragHeight)
                                    fraction = next / max(1, size.height)
                                }
                                dragStart = nil
                                dragHeight = nil
                            })
                }
            }
    }
}
