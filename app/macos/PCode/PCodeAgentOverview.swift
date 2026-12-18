import AppKit
import SwiftUI

/// Per session, not per window: switching sessions should not zoom or dismiss another team.
@MainActor
final class PCodeAgentOverviewState: ObservableObject {
    enum Mode { case hidden, collapsed, docked, expanded }
    @Published private(set) var mode: Mode = .hidden
    @Published var focusedID: String?
    @Published var threadID: String?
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
        if let focusedID, !agents.contains(where: { $0.id == focusedID }) { self.focusedID = nil }
        // History replay settles its workers before publishing. Only a live delegation opens us.
        if mode == .hidden, agents.contains(where: \.isActive) {
            mode = prefersCollapsed ? .collapsed : .docked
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
        inputs.removeAll()
    }

    /// Activity owns the full history. Here, keep just the latest team and any still-running
    /// workers, plus an older card explicitly opened from the transcript. Never sort by status.
    func cards(in agents: [PCodeInspectorAgentItem]) -> [PCodeInspectorAgentItem] {
        let latest = agents.compactMap(\.turnIndex).max()
        return agents.filter { $0.isActive || $0.turnIndex == latest || $0.id == focusedID }
            .sorted { $0.createdSequence < $1.createdSequence }
    }
}

struct PCodeAgentOverviewSize {
    static let bar: CGFloat = 36
    static let minimum: CGFloat = bar + PCodeOverviewLayout.minimumHeight + PCodeOverviewLayout.gap
    let height: CGFloat
    let maximum: CGFloat
    let docked: CGFloat
    var fits: Bool { maximum >= Self.minimum }

    init(height: CGFloat, shell: Bool, fraction: Double) {
        self.height = height
        maximum = max(0, height - (shell ? 300 : 212))
        docked = min(maximum, max(Self.minimum, (height * fraction).rounded()))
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
    @ObservedObject var state: PCodeAgentOverviewState
    @ObservedObject var store: PCodeInspectorAgentsStore
    let actions: PCodeInspectorActions
    let background: Color
    let foreground: Color
    let inspectorOverlays: Bool
    let covered: Bool
    @ViewBuilder let conversation: () -> Conversation

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("PCodeAgentOverviewFraction") private var fraction = 0.46
    @State private var dragStart: CGFloat?
    @State private var dragHeight: CGFloat?
    /// How much of the collapsed tray a scroll-down pull has revealed above the bar.
    @State private var pullHeight: CGFloat?
    @State private var hovering = false
    @State private var previousPane: UUID?

    var body: some View {
        GeometryReader { geometry in
            let size = PCodeAgentOverviewSize(
                height: geometry.size.height, shell: pane.shellVisible, fraction: fraction)
            let expanded = state.mode == .expanded
            let docked = state.mode == .docked && size.fits
            let pulling = state.mode == .collapsed && size.fits ? pullHeight : nil
            let collapsed = !(expanded || docked) && pulling == nil
            let height = docked ? dragHeight ?? size.docked
                : pulling.map { PCodeAgentOverviewSize.bar + $0 } ?? size.visibleHeight(state.mode)
            ZStack(alignment: .bottom) {
                conversation()
                    .environment(\.pcodeTranscriptPausePolicy, .coverage(covered: covered || expanded))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, expanded ? size.docked : height)
                    .allowsHitTesting(!expanded)
                    .accessibilityHidden(expanded)
                if state.mode != .hidden {
                    tray(collapsed: collapsed, expanded: expanded)
                        .id(pane.id)
                        // A pull reveals the tray's docked layout rather than relaying it out
                        // per event (the conversation above still follows the height).
                        .frame(height: pulling == nil ? height : size.docked, alignment: .top)
                        .frame(height: height, alignment: .top)
                        .clipped()
                        .background(background)
                        .overlay(alignment: .top) { divider(size, draggable: docked) }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .clipped()
            .background {
                PCodeAgentOverviewPullRouter(
                    enabled: state.mode == .collapsed && size.fits && !covered
                        && !state.cards(in: store.agents).isEmpty,
                    distance: size.docked - PCodeAgentOverviewSize.bar,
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
                    .onDisappear {
                        state.canDock = nil
                        pane.setAgentOverviewMounted(false)
                    }
                    .id(pane.id)
            }
            .animation(previousPane == pane.id ? PCodeMotion.panel(reduceMotion: reduceMotion) : nil,
                       value: state.mode)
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
            pullHeight = nil
        }
        .onChange(of: state.mode) { _, _ in pullHeight = nil }
    }

    private func tray(collapsed: Bool, expanded: Bool) -> some View {
        let cards = state.cards(in: store.agents)
        let base = NSColor(background)
        let surface = base.blended(withFraction: base.isLightColor ? 0.92 : 0.07, of: .white) ?? base
        let theme = PCodeTranscriptTheme.make(background: surface, foreground: NSColor(foreground))
        return VStack(spacing: 0) {
            toolbar(cards, collapsed: collapsed, expanded: expanded)
            if !collapsed {
                if cards.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "rectangle.grid.2x2").font(.title).foregroundStyle(.tertiary)
                        Text("No sub-agents yet").font(.headline)
                        Text("When this session delegates work, follow it here.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    PCodeOverviewGrid(items: cards, focusedID: state.focusedID) { agent in
                        PCodeAgentOverviewCard(
                            agent: agent, agentsStore: store, actions: actions,
                            focused: state.focusedID == agent.id, canFocus: cards.count > 1,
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
                         collapsed: Bool, expanded: Bool) -> some View {
        let waiting = cards.filter(PCodeSessionAgents.isWaiting)
        let running = cards.filter(\.isActive).count - waiting.count
        let failed = cards.filter { $0.status == .failed }.count
        let summary = running > 0 ? "\(running) running" : failed > 0 ? "\(failed) failed" : "\(cards.count) finished"
        let disclosure = collapsed ? "Show sub-agents" : "Collapse sub-agents"
        return HStack(spacing: 6) {
            Button { togglePane(collapsed: collapsed, empty: cards.isEmpty) } label: {
                HStack(spacing: 7) {
                    Image(systemName: "rectangle.grid.2x2").foregroundStyle(.secondary)
                    Text("Sub-agents").fontWeight(.semibold)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(disclosure)
            if !cards.isEmpty && (running > 0 || waiting.isEmpty) {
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
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Go to the waiting sub-agent")
                .layoutPriority(1)
            }
            Spacer(minLength: 0)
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
        .font(.system(size: 12))
        .lineLimit(1)
        .padding(.leading, 14).padding(.trailing, 9)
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

    private func divider(_ size: PCodeAgentOverviewSize, draggable: Bool) -> some View {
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
                                let start = dragStart ?? size.docked
                                dragStart = start
                                dragHeight = min(size.maximum, max(PCodeAgentOverviewSize.minimum, start - drag.translation.height))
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
