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

/// Per session, not per window: switching sessions should not expand or dismiss another team.
@MainActor
final class PCodeAgentOverviewState: ObservableObject {
    enum Mode { case hidden, collapsed, docked, expanded }
    @Published private(set) var mode: Mode = .hidden
    /// Keeps an explicitly inspected worker (including one from an earlier turn) in `cards(in:)`.
    @Published private(set) var pinnedID: String?
    /// One-shot scroll target so opening or unfolding a worker brings its card into view.
    @Published private(set) var scrollRequest: PCodeOverviewScrollTarget<String>?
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
            guard let canDock else { return }
            defer { pendingOpen = false }
            guard !canDock, mode == .docked else { return }
            // Only an explicit open may cover Main. Resizing a docked pane closes it.
            if pendingOpen { mode = .expanded }
            else { collapse() }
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
            let present = Set(agents.map(\.id))
            inputs = inputs.filter { present.contains($0.key) }
        }
        if !folds.isEmpty {
            let finished = Set(agents.lazy.filter { !$0.isActive }.map(\.id))
            let kept = folds.filter { finished.contains($0.key) }
            if kept.count != folds.count { folds = kept }
        }
        if let pinnedID, !agents.contains(where: { $0.id == pinnedID }) { self.pinnedID = nil }
        if let targetID = scrollRequest?.id, !agents.contains(where: { $0.id == targetID }) {
            scrollRequest = nil
        }
    }

    func consumeScrollRequest(_ nonce: UUID) {
        if scrollRequest?.nonce == nonce {
            scrollRequest = nil
        }
    }

    func open(callID: String? = nil, unfoldFinished: Bool = false) {
        if let callID {
            if threadID != nil { threadID = callID }
            pinnedID = callID
            if unfoldFinished { folds[callID] = false }
            scrollRequest = PCodeOverviewScrollTarget(id: callID)
        } else {
            pinnedID = nil
            scrollRequest = nil
        }
        prefersCollapsed = false
        if mode != .expanded {
            pendingOpen = canDock == nil
            mode = canDock == false ? .expanded : .docked
        }
    }

    func collapse() {
        pendingOpen = false
        prefersCollapsed = true
        pinnedID = nil
        scrollRequest = nil
        composerVisibleWhileDocked = false
        userHidComposer = false
        mode = .collapsed
    }

    func toggleExpanded() {
        pendingOpen = false
        if mode == .expanded {
            if prefersCollapsed || canDock == false { collapse() }
            else { mode = .docked }
        } else {
            prefersCollapsed = mode != .docked
            mode = .expanded
        }
    }

    func dismiss() {
        pendingOpen = false
        if mode != .hidden { mode = .hidden }
        if pinnedID != nil { pinnedID = nil }
        if scrollRequest != nil { scrollRequest = nil }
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
        return agents.filter { $0.isActive || $0.turnIndex == latest || $0.id == pinnedID }
            .sorted { ($0.isActive ? 0 : 1, $0.createdSequence) < ($1.isActive ? 0 : 1, $1.createdSequence) }
    }

    /// Finished cards stay compact even when the last worker finishes.
    func folded(_ agent: PCodeInspectorAgentItem) -> Bool? {
        guard !agent.isActive else { return nil }
        return folds[agent.id] ?? true
    }

    func setFolded(_ id: String, _ folded: Bool) {
        folds[id] = folded
        if !folded {
            scrollRequest = PCodeOverviewScrollTarget(id: id)
        }
    }

    /// Initial thread selection when switching from Cards to Threads: waiting workers take
    /// precedence over any pinned card so an unanswered question is never hidden.
    static func defaultThreadID(
        cards: [PCodeInspectorAgentItem],
        waiting: [PCodeInspectorAgentItem],
        pinnedID: String?
    ) -> String? {
        waiting.first?.id ?? pinnedID ?? cards.first?.id
    }
}

struct PCodeAgentOverviewSize {
    static let bar: CGFloat = 30
    static let minimum: CGFloat = bar + PCodeOverviewLayout.minimumRowHeight + PCodeOverviewLayout.gap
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

    func dragged(from start: CGFloat, by translation: CGFloat) -> CGFloat {
        min(maximum, max(Self.minimum, start - translation))
    }

    func visibleHeight(_ mode: PCodeAgentOverviewState.Mode) -> CGFloat {
        switch mode {
        case .hidden, .collapsed: return 0
        case .docked: return fits ? docked : 0
        case .expanded: return height
        }
    }
}

/// The conversation stays mounted at a single structural position even when the grid covers it.
struct PCodeAgentOverviewSplit<Conversation: View>: View {
    let pane: PCodeSessionPane
    @ObservedObject var state: PCodeAgentOverviewState
    @ObservedObject var store: PCodeInspectorAgentsStore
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
    @State private var composerHasDraft = false
    @State private var draftObservedPane: UUID?
    @State private var hovering = false
    @State private var previousPane: UUID?

    var body: some View {
        GeometryReader { geometry in
            let wantsHideComposer = state.mode == .docked && !state.composerVisibleWhileDocked
            let size = PCodeAgentOverviewSize(
                height: geometry.size.height, shell: pane.shellVisible,
                fraction: fraction, composerHidden: wantsHideComposer)
            let expanded = state.mode == .expanded
            let docked = state.mode == .docked && size.fits
            let hidesComposer = docked && !state.composerVisibleWhileDocked
            // Content changes resize cards, never the split or Main above it.
            let height = docked ? (dragHeight ?? size.docked) : size.visibleHeight(state.mode)
            ZStack(alignment: .bottom) {
                conversation()
                    .environment(\.pcodeTranscriptPausePolicy, .coverage(covered: covered || expanded))
                    .environment(\.pcodeOverviewHidesComposer, hidesComposer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, expanded ? size.docked : height)
                    .allowsHitTesting(!expanded)
                    .accessibilityHidden(expanded)
                if expanded || docked {
                    tray(state.cards(in: store.agents), expanded: expanded)
                        .id(pane.id)
                        .frame(height: height, alignment: .top)
                        .clipped()
                        .background(background)
                        .overlay(alignment: .top) { divider(size, currentHeight: size.docked, draggable: docked) }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
            .background {
                // Reset geometry and focus on a pane switch, even between two expanded
                // grids of equal size, without remounting the conversation.
                Color.clear
                    .onChange(of: size.fits, initial: true) { _, fits in state.canDock = fits }
                    .onChange(of: inspectorOverlays, initial: true) { _, overlays in state.inspectorOverlays = overlays }
                    .onChange(of: expanded, initial: true) { _, _ in pane.setAgentOverviewMounted(true) }
                    .onChange(of: hidesComposer) { _, _ in pane.setAgentOverviewMounted(true) }
                    .onReceive(pane.composer.$hasDraft) { draft in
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
            .background(PCodeInspectorEscapeMonitor(enabled: expanded && !covered, paneID: pane.id) {
                if state.threadID != nil { state.threadID = nil }
                else { state.toggleExpanded(); pane.focusInput() }
            })
        }
        .onAppear { previousPane = pane.id }
        .onChange(of: pane.id) { _, id in
            previousPane = id
            dragStart = nil
            dragHeight = nil
            composerHasDraft = pane.composer.hasDraft
            draftObservedPane = nil
            if state.mode == .docked {
                state.syncComposerForDocked(
                    hasDraft: pane.composer.hasDraft,
                    hasPopover: pane.composer.hasActivePopoverOrMenu)
            }
        }
        .onChange(of: state.mode, initial: true) { _, newMode in
            dragStart = nil
            dragHeight = nil
            if newMode == .docked {
                state.syncComposerForDocked(
                    hasDraft: pane.composer.hasDraft,
                    hasPopover: pane.composer.hasActivePopoverOrMenu)
            }
        }
    }

    private func tray(_ cards: [PCodeInspectorAgentItem], expanded: Bool) -> some View {
        let base = NSColor(background)
        let surface = base.blended(withFraction: base.isLightColor ? 0.92 : 0.07, of: .white) ?? base
        let theme = PCodeTranscriptTheme.make(background: surface, foreground: NSColor(foreground))
        let foldedIDs = Set(cards.compactMap { state.folded($0) == true ? $0.id : nil })
        return VStack(spacing: 0) {
            toolbar(cards, expanded: expanded)
            if cards.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "rectangle.grid.2x2").font(.title).foregroundStyle(.tertiary)
                    Text("No sub-agents yet").font(.headline)
                    Text("When this session delegates work, follow it here.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PCodeOverviewGrid(
                    items: cards,
                    foldedIDs: foldedIDs,
                    scrollTarget: state.scrollRequest,
                    onScrollHandled: { state.consumeScrollRequest($0) }
                ) { agent in
                    let fold = state.folded(agent)
                    PCodeAgentOverviewCard(
                        agent: agent, agentsStore: store, actions: actions,
                        folded: fold,
                        toggleFold: fold.map { current in { state.setFolded(agent.id, !current) } },
                        theme: theme, sessionDirectory: pane.filesStore.sessionDirectory,
                        showTranscript: { pane.showActiveAgent(agent.id) }
                    )
                }
                // Keep the grid's native scroll hosts mounted while comparing views.
                .opacity(state.threadID == nil ? 1 : 0)
                .disabled(state.threadID != nil)
                .allowsHitTesting(state.threadID == nil)
                .accessibilityHidden(state.threadID != nil)
                .overlay {
                    if let selected = state.threadID {
                        PCodeAgentThreads(store: store, selected: selected, actions: actions,
                                          theme: theme, sessionDirectory: pane.filesStore.sessionDirectory,
                                          showTranscript: { pane.showActiveAgent($0) })
                    }
                }
                .padding([.horizontal, .bottom], 10)
            }
        }
        .background(Color.primary.opacity(theme.isDark ? 0.026 : 0.035))
        .environment(\.colorScheme, theme.isDark ? .dark : .light)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sub-agent-overview")
    }

    private func toolbar(_ cards: [PCodeInspectorAgentItem], expanded: Bool) -> some View {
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
        let disclosure = "Close sub-agents"
        return HStack(spacing: 6) {
            Button { closePane() } label: {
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
                    pane.showAgentOverview(callID: first.id)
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
            if !expanded {
                let showing = state.composerVisibleWhileDocked
                PCodeOverviewBarButton(
                    title: showing ? "Hide composer" : (composerHasDraft ? "Composer (draft)" : "Composer"),
                    systemImage: showing ? "keyboard.chevron.compact.down" : "square.and.pencil",
                    isOn: showing || composerHasDraft
                ) {
                    state.toggleComposerWhileDocked()
                    if state.composerVisibleWhileDocked { pane.focusInput() }
                }
                .help(state.composerVisibleWhileDocked
                      ? "Hide main composer to show more of the conversation"
                      : (composerHasDraft
                         ? "Show main composer (your unsent draft is saved)"
                         : "Show main composer to message the lead session"))
            }
            if !cards.isEmpty {
                PCodeOverviewBarButton(
                    title: state.threadID == nil ? "Threads" : "Cards",
                    systemImage: state.threadID == nil ? "bubble.left.and.bubble.right" : "rectangle.grid.2x2"
                ) {
                    state.threadID = state.threadID == nil
                        ? PCodeAgentOverviewState.defaultThreadID(
                            cards: cards, waiting: waiting, pinnedID: state.pinnedID)
                        : nil
                }
                .help(state.threadID == nil ? "Show worker conversations" : "Return to worker cards")
                PCodeInspectorIconButton(systemImage: "list.bullet.rectangle", label: "Inspect in Activity") {
                    if expanded { state.toggleExpanded() }
                    pane.inspectorState.activityFilter = .agents
                    let target = state.threadID.flatMap { store.currentConversationAgent($0)?.id }
                    pane.inspectorState.openAgent(callID: target)
                }
            }
            PCodeInspectorIconButton(
                systemImage: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                label: expanded ? "Restore conversation" : "Expand sub-agents"
            ) {
                state.toggleExpanded()
                if expanded { pane.focusInput() }
            }
            PCodeInspectorIconButton(systemImage: "xmark", label: disclosure) { closePane() }
        }
        .font(.system(size: 11.5))
        .lineLimit(1)
        .padding(.leading, 12).padding(.trailing, 8)
        .frame(height: PCodeAgentOverviewSize.bar)
    }

    private func closePane() {
        state.collapse()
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
                                if let dragHeight { fraction = dragHeight / max(1, size.height) }
                                dragStart = nil
                                dragHeight = nil
                            })
                }
            }
    }
}

/// A titled button for the Sub-agents bar, matching the tint, height and hover of the
/// `PCodeInspectorIconButton`s beside it.
private struct PCodeOverviewBarButton: View {
    let title: String
    let systemImage: String
    var isOn = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                Text(title)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(isOn ? Color.accentColor : Color.secondary.opacity(hovered ? 1 : 0.78))
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(
                Color.primary.opacity(hovered ? 0.07 : 0),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(title)
    }
}
