import AppKit
import SwiftUI

/// Re-renders `content` whenever `object` changes, for objects whose concrete type the caller
/// doesn't need to name.
struct PCodeObserved<Object: ObservableObject, Content: View>: View {
    @ObservedObject var object: Object
    @ViewBuilder let content: (Object) -> Content

    init(_ object: Object, @ViewBuilder content: @escaping (Object) -> Content) {
        self.object = object
        self.content = content
    }

    var body: some View { content(object) }
}

/// Browser pane, optional split, and the Browser agent panel. The docked view and the pop-out
/// window both use this; only their window controls differ.
struct PCodeGlobalBrowserContent<WindowControls: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var registry: PCodeBrowserRegistry
    @ViewBuilder let windowControls: () -> WindowControls
    /// The main window's title bar carries the unsplit toolbar (`PCodeBrowserTitleBarChrome`).
    let toolbarInTitleBar: Bool
    @StateObject private var split = PCodeBrowserSplit()
    @State private var splitOwner = UUID()
    @AppStorage(PCodeBrowserAssistantLayout.storageKey) private var savedAssistantWidth = Double(PCodeBrowserAssistantLayout.defaultWidth)
    @State private var assistantDragWidth: CGFloat?
    @State private var assistantDragStart: CGFloat?

    init(
        workspace: PCodeWorkspace,
        store: PCodeInspectorBrowserStore,
        toolbarInTitleBar: Bool = false,
        @ViewBuilder windowControls: @escaping () -> WindowControls
    ) {
        self.workspace = workspace
        self.store = store
        self.registry = workspace.browserRegistry
        self.toolbarInTitleBar = toolbarInTitleBar
        self.windowControls = windowControls
    }

    private var scope: PCodeBrowserScopeMode { PCodeBrowserScopeMode(workspace: workspace, pane: nil) }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                browser
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                PCodeObserved(workspace.browserAssistant) { assistant in
                    if assistant.isPresented {
                        let assistantWidth = PCodeBrowserAssistantLayout.clampedWidth(
                            assistantDragWidth ?? CGFloat(savedAssistantWidth),
                            totalWidth: geometry.size.width
                        )
                        assistantDivider(totalWidth: geometry.size.width, currentWidth: assistantWidth)
                        BrowserAssistantPanel(workspace: workspace)
                            .frame(width: assistantWidth)
                            .frame(maxHeight: .infinity)
                            .clipped()
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .overlay(alignment: .top) { PCodeBrowserToastView() }
        .onAppear(perform: registerEdgeDrop)
        .onChange(of: store.storeID) { _, _ in registerEdgeDrop() }
        .onChange(of: ActivationKey(store: store.storeID, tab: store.activeTabID)) { _, key in
            split.activated(key.tab)
            syncSplitToWorkspace()
        }
        .onReceive(NotificationCenter.default.publisher(for: PCodeBrowserSplitRequest.notification)) { note in
            guard !workspace.isGlobalBrowserPoppedOut, !split.isActive,
                  note.object as AnyObject? === workspace else { return }
            beginSplit(with: note.userInfo?[PCodeBrowserSplitRequest.tabIDKey] as? UUID)
        }
        .onReceive(registry.$entries) { _ in reconcileSoon() }
        .onReceive(store.$tabs) { _ in reconcileSoon() }
        .onDisappear {
            // Unmounting (dismiss, pop-out, dock) ends the split; the focused tab stays active.
            split.end()
            workspace.clearGlobalBrowserSplit(owner: splitOwner)
            PCodeBrowserEdgeDrop.unregister(owner: splitOwner)
        }
    }

    /// A sidebar tab dropped on the page's left or right edge opens beside it on that side;
    /// dropped on a split pane, it replaces that pane.
    private func registerEdgeDrop() {
        PCodeBrowserEdgeDrop.register(owner: splitOwner, PCodeBrowserEdgeDrop.Handler(
            preview: { page, side in
                if split.isActive { return split.side(of: page) == nil ? nil : .whole }
                return page == store.activeTabID ? .half(side) : nil
            },
            perform: { id, page, side in dropOnEdge(id, page: page, side: side) }))
    }

    private func dropOnEdge(_ id: UUID, page: UUID, side: PCodeBrowserSplit.Side) -> Bool {
        guard workspace.browserSplitTab(id) != nil else { return false }
        if split.isActive {
            guard let paneSide = split.side(of: page) else { return false }
            show(id, on: paneSide)
            return true
        }
        guard id != page else { return false }
        switch side {
        case .trailing:
            beginSplit(with: id)
        case .leading:
            split.begin(primary: id, secondary: page)
            split.focus(.leading)
            syncSplitToWorkspace()
            workspace.focusBrowserSplitTab(id)
        }
        return true
    }

    private func assistantDivider(totalWidth: CGFloat, currentWidth: CGFloat) -> some View {
        PCodeResizeStrip(dragging: assistantDragWidth != nil)
        .frame(width: PCodeBrowserAssistantLayout.dividerWidth)
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { gesture in
                    let start = assistantDragStart ?? currentWidth
                    assistantDragStart = start
                    assistantDragWidth = PCodeBrowserAssistantLayout.clampedWidth(
                        start - gesture.translation.width,
                        totalWidth: totalWidth
                    )
                }
                .onEnded { _ in
                    if let assistantDragWidth {
                        savedAssistantWidth = Double(assistantDragWidth)
                    }
                    assistantDragWidth = nil
                    assistantDragStart = nil
                }
        )
        .onTapGesture(count: 2) {
            savedAssistantWidth = Double(PCodeBrowserAssistantLayout.defaultWidth)
        }
        .modifier(PCodeDividerControls(
            label: "Browser assistant divider", size: currentWidth, growth: .left,
            action: { savedAssistantWidth = Double(PCodeBrowserAssistantLayout.defaultWidth) },
            resize: { savedAssistantWidth = Double(PCodeBrowserAssistantLayout.clampedWidth($0, totalWidth: totalWidth)) }
        ))
    }

    @ViewBuilder
    private var browser: some View {
        if split.isActive,
           let leading = workspace.browserSplitTab(split.leadingID),
           let trailing = workspace.browserSplitTab(split.trailingID),
           leading.tab !== trailing.tab
        {
            VStack(spacing: 0) {
                PCodeBrowserSplitBar(
                    workspace: workspace, registry: registry, split: split,
                    leading: leading, trailing: trailing,
                    show: show, end: endSplit, windowControls: windowControls)
                Divider()
                PCodeBrowserSplitPanes(split: split) { side in
                    pane(side == .leading ? leading : trailing, side: side)
                }
            }
        } else if !workspace.isGlobalBrowserPoppedOut {
            // In a split workspace the title bar is shared. Move the controls above the page
            // without remounting the page as the layout changes.
            VStack(spacing: 0) {
                if !toolbarInTitleBar { inlineChrome(store: store) }
                PCodeInspectorBrowserView(store: store, scopeMode: scope, toolbarInTitleBar: true) { EmptyView() }
                    .id(store.storeID)
            }
        } else {
            PCodeInspectorBrowserView(store: store, scopeMode: scope) {
                HStack(spacing: 4) {
                    PCodeBrowserDownloadsButton()
                    PCodeBrowserSplitMenu(registry: registry, excluding: store.activeTabID, begin: beginSplit)
                    assistantToggle
                    windowControls()
                }
            }
            .id(store.storeID)
        }
    }

    @ViewBuilder
    private func inlineChrome(
        store: PCodeInspectorBrowserStore, pane: PCodeBrowserTitleBarChrome.Pane? = nil
    ) -> some View {
        PCodeBrowserToolbarWidthBox {
            PCodeBrowserTitleBarChrome(
                workspace: workspace, store: store, leadingClearance: 8, trailingClearance: 8, pane: pane)
                .frame(height: PCodeChromeStyle.titleBarControlHeight + 12)
        }
        Divider()
    }

    private func pane(_ located: PCodeBrowserSplitTab, side: PCodeBrowserSplit.Side) -> some View {
        VStack(spacing: 0) {
            inlineChrome(store: located.store, pane: .init(tab: located.tab) { show(nil, on: side) })
            PCodeInspectorBrowserView(
                store: located.store, tab: located.tab, scopeMode: scope, toolbarInTitleBar: true
            ) { EmptyView() }
        }
        .id(located.tab.id)
        .overlay(alignment: .top) {
            // A thin accent line says which side the navigator and keyboard act on.
            Rectangle()
                .fill(Color.accentColor.opacity(split.focused == side ? 0.85 : 0))
                .frame(height: 2)
                .allowsHitTesting(false)
        }
        .background(PCodeBrowserSplitFocusTracker {
            guard split.id(on: side) == located.tab.id else { return }
            focus(side)
        })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(side == .leading ? "Left browser pane" : "Right browser pane")
    }

    private var assistantToggle: some View {
        PCodeBrowserAssistantToggle(workspace: workspace)
    }

    private func beginSplit(with secondary: UUID?) {
        let primary = store.activeTabID
        let other = secondary ?? workspace.newBrowserSplitTab(beside: primary)
        guard other != primary, workspace.browserSplitTab(other) != nil else { return }
        split.begin(primary: primary, secondary: other)
        syncSplitToWorkspace()
        workspace.focusBrowserSplitTab(other)
    }

    private func show(_ id: UUID?, on side: PCodeBrowserSplit.Side) {
        guard let current = split.id(on: side) else { return }
        let next = id ?? workspace.newBrowserSplitTab(beside: current)
        guard workspace.browserSplitTab(next) != nil else { return }
        split.show(next, on: side)
        syncSplitToWorkspace()
        workspace.focusBrowserSplitTab(next)
    }

    private func focus(_ side: PCodeBrowserSplit.Side) {
        guard split.isActive, split.focused != side || split.id(on: side) != store.activeTabID,
              let id = split.id(on: side) else { return }
        split.focus(side)
        workspace.focusBrowserSplitTab(id)
    }

    private func endSplit() {
        guard let kept = split.end() else { return }
        keep(kept)
        workspace.clearGlobalBrowserSplit(owner: splitOwner)
    }

    private func keep(_ id: UUID) {
        workspace.focusBrowserSplitTab(id)
        DispatchQueue.main.async { [weak workspace] in
            guard let webView = workspace?.browserSplitTab(id)?.tab.webView,
                  let window = webView.window else { return }
            window.makeFirstResponder(webView)
        }
    }

    private func syncSplitToWorkspace() {
        let ids: Set<UUID>
        if split.isActive, let leading = split.leadingID, let trailing = split.trailingID, leading != trailing {
            ids = [leading, trailing]
        } else {
            ids = []
        }
        workspace.updateGlobalBrowserSplit(tabIDs: ids, owner: splitOwner)
    }

    /// Publishers fire before the change lands, so look at the stores on the next turn.
    private func reconcileSoon() {
        guard split.isActive else { return }
        let owner = splitOwner
        DispatchQueue.main.async { [weak workspace, weak split] in
            guard let workspace, let split else { return }
            if let survivor = split.reconcile(isLive: { workspace.browserSplitTab($0) != nil }) {
                keep(survivor)
                workspace.clearGlobalBrowserSplit(owner: owner)
            } else {
                let ids: Set<UUID>
                if split.isActive, let leading = split.leadingID, let trailing = split.trailingID, leading != trailing {
                    ids = [leading, trailing]
                } else {
                    ids = []
                }
                workspace.updateGlobalBrowserSplit(tabIDs: ids, owner: owner)
            }
        }
    }

    private struct ActivationKey: Equatable {
        let store: UUID
        let tab: UUID
    }
}

/// The title bar lives outside `PCodeGlobalBrowserContent`, which owns the split, so its split
/// menu asks by notification.
@MainActor
enum PCodeBrowserSplitRequest {
    static let notification = Notification.Name("PCodeBrowserSplitRequest")
    static let tabIDKey = "tabID"

    static func post(workspace: PCodeWorkspace, tabID: UUID?) {
        NotificationCenter.default.post(
            name: notification, object: workspace,
            userInfo: tabID.map { [tabIDKey: $0] } ?? [:])
    }
}

/// Toolbar toggle for the Browser agent panel.
struct PCodeBrowserAssistantToggle: View {
    @ObservedObject var workspace: PCodeWorkspace
    var compact = false
    /// When true, renders as the trailing segment of the unified browser-agent split control.
    var grouped = false

    var body: some View {
        PCodeObserved(workspace.browserAssistant) { assistant in
            let status = assistant.activityStatus
            let height = grouped ? PCodeChromeStyle.titleBarControlHeight : 22
            Button {
                assistant.isPresented.toggle()
            } label: {
                ViewThatFits(in: .horizontal) {
                    if !compact {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                            Text("Ask agent")
                        }
                        .padding(.horizontal, grouped ? 8 : 9)
                        .fixedSize()
                    }
                    Image(systemName: "sparkles")
                        .frame(width: grouped ? PCodeChromeStyle.titleBarIconWidth : 24)
                }
                .font(.system(size: grouped ? 11.5 : 11, weight: .semibold))
                .frame(height: height)
                .overlay(alignment: .topTrailing) {
                    if let status, !assistant.isPresented, !grouped {
                        Circle().fill(assistant.pendingApproval != nil ? Color.orange : status == "Paused" ? Color.yellow : Color.green)
                            .frame(width: 7, height: 7)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(AssistantButtonStyle(grouped: grouped, active: assistant.isPresented))
            .help(label(assistant))
            .accessibilityLabel(label(assistant))
        }
    }

    /// Spoken and hover text; names the hidden panel's state since the dot alone isn't accessible.
    private func label(_ assistant: PCodeBrowserAssistant) -> String {
        if assistant.isPresented { return "Hide Browser agent" }
        return assistant.activityStatus.map { "Show Browser agent (\($0))" } ?? "Show Browser agent"
    }

    private struct AssistantButtonStyle: ButtonStyle {
        @State private var hovering = false
        let grouped: Bool
        let active: Bool

        func makeBody(configuration: Configuration) -> some View {
            let pressed = configuration.isPressed
            return configuration.label
                .foregroundStyle(active ? Color.white : Color.accentColor)
                .background {
                    if grouped {
                        active
                            ? Color.accentColor.opacity(pressed ? 0.85 : 1)
                            : ((hovering || pressed) ? Color.accentColor.opacity(pressed ? 0.24 : 0.14) : Color.clear)
                    } else {
                        RoundedRectangle(cornerRadius: PCodeChromeStyle.titleBarCornerRadius, style: .continuous)
                            .fill(Color.accentColor.opacity(active ? (pressed ? 0.85 : 1) : (pressed ? 0.28 : (hovering ? 0.22 : 0.14))))
                    }
                }
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }
}

/// Picks the tab to open beside the current one. Recent tabs come first, as in the navigator.
struct PCodeBrowserSplitMenu: View {
    @ObservedObject var registry: PCodeBrowserRegistry
    let excluding: UUID
    /// Use full window title-bar metrics (`28×26`, `13pt`) when hosted in the main title bar.
    var titleBarSized = false
    let begin: (UUID?) -> Void

    var body: some View {
        let width: CGFloat = titleBarSized ? PCodeChromeStyle.titleBarIconWidth : 24
        let height: CGFloat = titleBarSized ? PCodeChromeStyle.titleBarControlHeight : 22
        Menu {
            PCodeBrowserSplitTabChoices(registry: registry, excluding: [excluding], choose: begin)
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(titleBarSized ? PCodeChromeStyle.titleBarIconFont : .system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: width, height: height)
        .pcodeTitleBarMenuChrome(
            cornerRadius: titleBarSized ? PCodeChromeStyle.titleBarCornerRadius : 5
        )
        .fixedSize()
        .help("Split view: show another tab beside this one")
        .accessibilityLabel("Split view")
    }
}

/// Menu items shared by the split picker and each side's tab menu. `nil` means a new tab.
struct PCodeBrowserSplitTabChoices: View {
    @ObservedObject var registry: PCodeBrowserRegistry
    let excluding: Set<UUID>
    let choose: (UUID?) -> Void

    private static let limit = 20

    var body: some View {
        Button("New Tab") { choose(nil) }
        let choices = registry.entries.filter { !excluding.contains($0.id) }.prefix(Self.limit)
        if !choices.isEmpty {
            Divider()
            ForEach(Array(choices), id: \.id) { entry in
                Button {
                    choose(entry.id)
                } label: {
                    Text(Self.label(entry))
                }
            }
        }
    }

    private static func label(_ entry: PCodeBrowserEntry) -> String {
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.isEmpty ? (URL(string: entry.url)?.host ?? "New Tab") : title
        let trimmed = name.count > 60 ? String(name.prefix(59)) + "…" : name
        return entry.sessionName.map { "\(trimmed) — \($0)" } ?? trimmed
    }
}

/// Header across both panes: which tab is on each side, swap, compare, and leave split.
private struct PCodeBrowserSplitBar<WindowControls: View>: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    @ObservedObject var split: PCodeBrowserSplit
    let leading: PCodeBrowserSplitTab
    let trailing: PCodeBrowserSplitTab
    let show: (UUID?, PCodeBrowserSplit.Side) -> Void
    let end: () -> Void
    let windowControls: () -> WindowControls
    @State private var barWidth: CGFloat?

    private var isCompact: Bool {
        guard let barWidth else { return false }
        return barWidth < 520
    }

    var body: some View {
        PCodeBrowserToolbarWidthBox {
            HStack(spacing: isCompact ? 4 : 6) {
                sideMenu(leading, side: .leading)
                iconButton("arrow.left.arrow.right", help: "Swap sides", action: split.swap)
                sideMenu(trailing, side: .trailing)
                Spacer(minLength: isCompact ? 4 : 8)
                compareButton
                iconButton("rectangle", help: "Exit split view (keeps the focused tab)", action: end)
                windowControls()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            guard width.isFinite, width > 0 else { return }
            if abs((barWidth ?? -1) - width) >= 1 {
                barWidth = width
            }
        }
    }

    private var compareButton: some View {
        let width = barWidth ?? .infinity
        return Button {
            workspace.askBrowserAgent(tabIDs: [leading.tab.id, trailing.tab.id])
        } label: {
            if width >= 520 {
                Label("Compare both", systemImage: "sparkles")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            } else if width >= 420 {
                Label("Compare", systemImage: "sparkles")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .medium))
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help("Ask the Browser agent to compare the two tabs")
        .accessibilityLabel("Compare both tabs")
    }

    private func sideMenu(_ located: PCodeBrowserSplitTab, side: PCodeBrowserSplit.Side) -> some View {
        Menu {
            PCodeBrowserSplitTabChoices(registry: registry, excluding: [located.tab.id]) { show($0, side) }
        } label: {
            PCodeBrowserSplitSideLabel(tab: located.tab, focused: split.focused == side)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .frame(minWidth: 44, maxWidth: 220, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .help(side == .leading ? "Choose the left tab" : "Choose the right tab")
        .accessibilityLabel(side == .leading ? "Left tab" : "Right tab")
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct PCodeBrowserSplitSideLabel: View {
    @ObservedObject var tab: PCodeBrowserTab
    let focused: Bool

    private var title: String {
        let title = tab.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        if let host = URL(string: tab.currentURLString)?.host, !host.isEmpty { return host }
        return "New Tab"
    }

    var body: some View {
        Text(title)
            .font(.system(size: 11.5, weight: focused ? .semibold : .regular))
            .foregroundStyle(focused ? .primary : .secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// Two panes and a draggable divider. Double-click the divider to split evenly again.
private struct PCodeBrowserSplitPanes<Pane: View>: View {
    @ObservedObject var split: PCodeBrowserSplit
    @ViewBuilder let pane: (PCodeBrowserSplit.Side) -> Pane
    @AppStorage("browser.splitFraction") private var savedFraction = Double(PCodeBrowserSplit.defaultFraction)
    @State private var dragFraction: CGFloat?
    @State private var dragStart: CGFloat?

    private static var dividerWidth: CGFloat { PCodeChromeStyle.panelChannelWidth }

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - Self.dividerWidth)
            let fraction = PCodeBrowserSplit.clampedFraction(dragFraction ?? CGFloat(savedFraction), width: width)
            HStack(spacing: 0) {
                pane(.leading)
                    .frame(width: (width * fraction).rounded())
                    .clipped()
                divider(width: width, fraction: fraction)
                pane(.trailing)
                    .frame(maxWidth: .infinity)
                    .clipped()
            }
        }
    }

    private func divider(width: CGFloat, fraction: CGFloat) -> some View {
        PCodeResizeStrip(dragging: dragFraction != nil)
        .frame(width: Self.dividerWidth)
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { gesture in
                    let start = dragStart ?? fraction
                    dragStart = start
                    dragFraction = PCodeBrowserSplit.clampedFraction(
                        start + gesture.translation.width / width, width: width)
                }
                .onEnded { _ in
                    if let dragFraction { savedFraction = Double(dragFraction) }
                    dragFraction = nil
                    dragStart = nil
                }
        )
        .onTapGesture(count: 2) {
            savedFraction = Double(PCodeBrowserSplit.defaultFraction)
        }
        .modifier(PCodeDividerControls(
            label: "Browser divider, left pane", size: fraction * width, actionTitle: "Equal widths",
            action: { savedFraction = Double(PCodeBrowserSplit.defaultFraction) },
            resize: { savedFraction = Double(PCodeBrowserSplit.clampedFraction($0 / max(1, width), width: width)) }
        ))
    }
}

/// Reports clicks inside its bounds without taking them. `WKWebView` consumes mouse events,
/// so a SwiftUI tap gesture over a page never fires; a passive local monitor does.
private struct PCodeBrowserSplitFocusTracker: NSViewRepresentable {
    let onClick: () -> Void

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: TrackerView, context: Context) {
        view.onClick = onClick
    }

    static func dismantleNSView(_ view: TrackerView, coordinator: ()) {
        view.stopMonitoring()
        view.onClick = nil
    }

    final class TrackerView: NSView {
        var onClick: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stopMonitoring() } else { startMonitoring() }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
                [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) }
                return event
            }
        }

        private func handle(_ event: NSEvent) {
            guard let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return }
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            // Defer so the click lands on the page before SwiftUI state changes re-render it.
            // Keep the clicked page's callback, not a replacement mounted on the same side.
            DispatchQueue.main.async { [weak self, onClick] in
                guard self?.window != nil else { return }
                onClick?()
            }
        }
    }
}
