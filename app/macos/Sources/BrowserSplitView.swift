import AppKit
import SwiftUI

/// Re-renders `content` whenever `object` changes, for objects whose concrete type the caller
/// doesn't need to name.
struct ObservedContent<Object: ObservableObject, Content: View>: View {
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
struct GlobalBrowserContent<WindowControls: View>: View {
    @ObservedObject var browser: WindowBrowser
    @ObservedObject var store: InspectorBrowserStore
    @ObservedObject var registry: BrowserRegistry
    @ViewBuilder let windowControls: () -> WindowControls
    /// The main window's title bar carries the unsplit toolbar (`BrowserTitleBarChrome`).
    let toolbarInTitleBar: Bool
    /// The workspace pane's own controls, at the end of a toolbar that sits inside the pane.
    let paneControls: AnyView?
    @ObservedObject private var split: BrowserSplit
    @AppStorage(BrowserAssistantLayout.storageKey) private var savedAssistantWidth = Double(BrowserAssistantLayout.defaultWidth)
    @State private var assistantDragWidth: CGFloat?
    @State private var assistantDragStart: CGFloat?

    init(
        browser: WindowBrowser,
        store: InspectorBrowserStore,
        toolbarInTitleBar: Bool = false,
        paneControls: AnyView? = nil,
        @ViewBuilder windowControls: @escaping () -> WindowControls
    ) {
        self.browser = browser
        self.store = store
        self.registry = browser.registry
        self.split = browser.presentation.split
        self.toolbarInTitleBar = toolbarInTitleBar
        self.paneControls = paneControls
        self.windowControls = windowControls
    }

    private var scope: BrowserScopeMode { BrowserScopeMode(browser: browser) }

    var body: some View {
        // A direct Browser → Browser switch can keep the same SwiftUI view alive.
        content.id(split.owner)
    }

    private var content: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                pages
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ObservedContent(browser.assistant) { assistant in
                    if assistant.isPresented {
                        let assistantWidth = BrowserAssistantLayout.clampedWidth(
                            assistantDragWidth ?? CGFloat(savedAssistantWidth),
                            totalWidth: geometry.size.width
                        )
                        assistantDivider(totalWidth: geometry.size.width, currentWidth: assistantWidth)
                        BrowserAssistantPanel(browser: browser)
                            .frame(width: assistantWidth)
                            .frame(maxHeight: .infinity)
                            .clipped()
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .overlay(alignment: .top) { BrowserToastView() }
        .onAppear(perform: registerEdgeDrop)
        .onChange(of: store.storeID) { _, _ in registerEdgeDrop() }
        .onChange(of: ActivationKey(store: store.storeID, tab: store.activeTabID)) { _, key in
            guard browser.presentation.split === split, split.isActive else { return }
            browser.reconcileSplit()
            guard split.isActive else { return }
            split.activated(key.tab)
            browser.syncSplit()
        }
        .onReceive(NotificationCenter.default.publisher(for: BrowserSplitRequest.notification)) { note in
            guard browser.presentation.split === split, !browser.presentation.isPoppedOut, !split.isActive,
                  note.object as AnyObject? === browser else { return }
            beginSplit(with: note.userInfo?[BrowserSplitRequest.tabIDKey] as? UUID)
        }
        .onReceive(registry.$entries) { _ in reconcileSoon() }
        .onReceive(store.$tabs) { _ in reconcileSoon() }
        .onDisappear {
            BrowserEdgeDrop.unregister(owner: split.owner)
        }
    }

    /// A sidebar tab dropped on the page's left or right edge opens beside it on that side;
    /// dropped on a split pane, it replaces that pane.
    private func registerEdgeDrop() {
        BrowserEdgeDrop.register(owner: split.owner, BrowserEdgeDrop.Handler(
            preview: { page, side in
                guard browser.presentation.split === split else { return nil }
                if split.isActive { return split.side(of: page) == nil ? nil : .whole }
                return page == store.activeTabID ? .half(side) : nil
            },
            perform: { id, page, side in dropOnEdge(id, page: page, side: side) }))
    }

    private func dropOnEdge(_ id: UUID, page: UUID, side: BrowserSplit.Side) -> Bool {
        guard browser.presentation.split === split, browser.splitTab(id) != nil else { return false }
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
            browser.focusSplitTab(id)
            browser.syncSplit()
        }
        return true
    }

    private func assistantDivider(totalWidth: CGFloat, currentWidth: CGFloat) -> some View {
        ResizeStrip(dragging: assistantDragWidth != nil)
        .frame(width: BrowserAssistantLayout.dividerWidth)
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { gesture in
                    let start = assistantDragStart ?? currentWidth
                    assistantDragStart = start
                    assistantDragWidth = BrowserAssistantLayout.clampedWidth(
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
            savedAssistantWidth = Double(BrowserAssistantLayout.defaultWidth)
        }
        .modifier(DividerControls(
            label: "Browser assistant divider", size: currentWidth, growth: .left,
            action: { savedAssistantWidth = Double(BrowserAssistantLayout.defaultWidth) },
            resize: { savedAssistantWidth = Double(BrowserAssistantLayout.clampedWidth($0, totalWidth: totalWidth)) }
        ))
    }

    @ViewBuilder
    private var pages: some View {
        if split.isActive,
           let leading = browser.splitTab(split.leadingID),
           let trailing = browser.splitTab(split.trailingID),
           leading.tab !== trailing.tab
        {
            VStack(spacing: 0) {
                BrowserSplitBar(
                    browser: browser, registry: registry, split: split,
                    leading: leading, trailing: trailing,
                    show: show, end: endSplit, windowControls: windowControls)
                Divider()
                BrowserSplitPanes(split: split) { side in
                    pane(side == .leading ? leading : trailing, side: side)
                }
            }
        } else if !browser.presentation.isPoppedOut {
            // In a split workspace the title bar is shared. Move the controls above the page
            // without remounting the page as the layout changes.
            VStack(spacing: 0) {
                if !toolbarInTitleBar { inlineChrome(store: store) { paneControls } }
                InspectorBrowserView(store: store, scopeMode: scope, toolbarInTitleBar: true) { EmptyView() }
                    .id(store.storeID)
            }
        } else {
            InspectorBrowserView(store: store, scopeMode: scope) {
                HStack(spacing: 4) {
                    BrowserDownloadsButton()
                    BrowserSplitMenu(registry: registry, excluding: store.activeTabID, begin: beginSplit)
                    assistantToggle
                    windowControls()
                }
            }
            .id(store.storeID)
        }
    }

    @ViewBuilder
    private func inlineChrome<Controls: View>(
        store: InspectorBrowserStore, pane: BrowserTitleBarChrome.Pane? = nil,
        @ViewBuilder controls: () -> Controls
    ) -> some View {
        HStack(spacing: 0) {
            BrowserToolbarWidthBox {
                BrowserTitleBarChrome(
                    browser: browser, store: store, leadingClearance: 8, trailingClearance: 8, pane: pane)
                    .frame(height: ChromeStyle.titleBarControlHeight + 12)
            }
            controls().padding(.trailing, 8)
        }
        Divider()
    }

    private func pane(_ located: BrowserSplitTab, side: BrowserSplit.Side) -> some View {
        VStack(spacing: 0) {
            inlineChrome(store: located.store, pane: .init(tab: located.tab) { show(nil, on: side) }) {
                PaneControlButton(symbol: "xmark", label: "Close page", help: "Take this page out of the split; its tab stays open") {
                    guard browser.presentation.split === split else { return }
                    browser.closeSplitPage(side)
                }
                .opacity(split.focused == side ? 1 : 0.5)
            }
            InspectorBrowserView(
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
        .background(BrowserSplitFocusTracker {
            guard split.id(on: side) == located.tab.id else { return }
            focus(side)
        })
        .accessibilityElement(children: .contain)
        .accessibilityLabel(side == .leading ? "Left browser pane" : "Right browser pane")
    }

    private var assistantToggle: some View {
        BrowserAssistantToggle(browser: browser)
    }

    private func beginSplit(with secondary: UUID?) {
        guard browser.presentation.split === split else { return }
        let primary = store.activeTabID
        let other = secondary ?? browser.newSplitTab(beside: primary)
        guard other != primary, browser.splitTab(other) != nil else { return }
        split.begin(primary: primary, secondary: other)
        browser.focusSplitTab(other)
        browser.syncSplit()
    }

    private func show(_ id: UUID?, on side: BrowserSplit.Side) {
        guard browser.presentation.split === split, let current = split.id(on: side) else { return }
        let next = id ?? browser.newSplitTab(beside: current)
        guard browser.splitTab(next) != nil else { return }
        split.show(next, on: side)
        browser.focusSplitTab(next)
        browser.syncSplit()
    }

    private func focus(_ side: BrowserSplit.Side) {
        guard browser.presentation.split === split, split.isActive, split.focused != side || split.id(on: side) != store.activeTabID,
              let id = split.id(on: side) else { return }
        split.focus(side)
        browser.focusSplitTab(id)
    }

    private func endSplit() {
        guard browser.presentation.split === split, let kept = split.end() else { return }
        browser.keepSplitTab(kept)
        browser.clearSplit(owner: split.owner)
    }

    /// Publishers fire before the change lands, so look at the stores on the next turn.
    private func reconcileSoon() {
        guard split.isActive else { return }
        DispatchQueue.main.async { [weak browser, weak split] in
            guard let browser, let split, browser.presentation.split === split else { return }
            browser.reconcileSplit()
        }
    }

    private struct ActivationKey: Equatable {
        let store: UUID
        let tab: UUID
    }
}

/// The title bar lives outside `GlobalBrowserContent`, which mounts the split, so its split
/// menu asks by notification.
@MainActor
enum BrowserSplitRequest {
    static let notification = Notification.Name("PCodeBrowserSplitRequest")
    static let tabIDKey = "tabID"

    static func post(browser: WindowBrowser, tabID: UUID?) {
        NotificationCenter.default.post(
            name: notification, object: browser,
            userInfo: tabID.map { [tabIDKey: $0] } ?? [:])
    }
}

/// Toolbar toggle for the Browser agent panel.
struct BrowserAssistantToggle: View {
    @ObservedObject var browser: WindowBrowser
    var compact = false
    /// When true, renders as the trailing segment of the unified browser-agent split control.
    var grouped = false

    var body: some View {
        ObservedContent(browser.assistant) { assistant in
            let status = assistant.activityStatus
            let height = grouped ? ChromeStyle.titleBarControlHeight : 22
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
                        .frame(width: grouped ? ChromeStyle.titleBarIconWidth : 24)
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
    private func label(_ assistant: BrowserAssistant) -> String {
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
                .foregroundStyle(active ? Color.pcodeOnAccent : Color.accentColor)
                .background {
                    if grouped {
                        active
                            ? Color.accentColor.opacity(pressed ? 0.85 : 1)
                            : ((hovering || pressed) ? Color.accentColor.opacity(pressed ? 0.24 : 0.14) : Color.clear)
                    } else {
                        RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                            .fill(Color.accentColor.opacity(active ? (pressed ? 0.85 : 1) : (pressed ? 0.28 : (hovering ? 0.22 : 0.14))))
                    }
                }
                .onHover { hovering = $0 }
                .onDisappear { hovering = false }
        }
    }
}

/// Picks the tab to open beside the current one. Recent tabs come first, as in the navigator.
struct BrowserSplitMenu: View {
    @ObservedObject var registry: BrowserRegistry
    let excluding: UUID
    /// Use full window title-bar metrics (`28×26`, `13pt`) when hosted in the main title bar.
    var titleBarSized = false
    let begin: (UUID?) -> Void

    var body: some View {
        let width: CGFloat = titleBarSized ? ChromeStyle.titleBarIconWidth : 24
        let height: CGFloat = titleBarSized ? ChromeStyle.titleBarControlHeight : 22
        Menu {
            BrowserSplitTabChoices(registry: registry, excluding: [excluding], choose: begin)
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .font(titleBarSized ? ChromeStyle.titleBarIconFont : .system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: width, height: height)
        .pcodeTitleBarMenuChrome(
            cornerRadius: titleBarSized ? ChromeStyle.titleBarCornerRadius : 5
        )
        .fixedSize()
        .help("Split view: show another tab beside this one")
        .accessibilityLabel("Split view")
    }
}

/// Menu items shared by the split picker and each side's tab menu. `nil` means a new tab.
struct BrowserSplitTabChoices: View {
    @ObservedObject var registry: BrowserRegistry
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

    private static func label(_ entry: BrowserEntry) -> String {
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.isEmpty ? (URL(string: entry.url)?.host ?? "New Tab") : title
        let trimmed = name.count > 60 ? String(name.prefix(59)) + "…" : name
        return entry.sessionName.map { "\(trimmed) — \($0)" } ?? trimmed
    }
}

/// Header across both panes: which tab is on each side, swap, compare, and leave split.
private struct BrowserSplitBar<WindowControls: View>: View {
    @ObservedObject var browser: WindowBrowser
    @ObservedObject var registry: BrowserRegistry
    @ObservedObject var split: BrowserSplit
    let leading: BrowserSplitTab
    let trailing: BrowserSplitTab
    let show: (UUID?, BrowserSplit.Side) -> Void
    let end: () -> Void
    let windowControls: () -> WindowControls
    @State private var barWidth: CGFloat?

    private var isCompact: Bool {
        guard let barWidth else { return false }
        return barWidth < 520
    }

    var body: some View {
        BrowserToolbarWidthBox {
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
            browser.askAgent(tabIDs: [leading.tab.id, trailing.tab.id])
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

    private func sideMenu(_ located: BrowserSplitTab, side: BrowserSplit.Side) -> some View {
        Menu {
            BrowserSplitTabChoices(registry: registry, excluding: [located.tab.id]) { show($0, side) }
        } label: {
            BrowserSplitSideLabel(tab: located.tab, focused: split.focused == side)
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

private struct BrowserSplitSideLabel: View {
    @ObservedObject var tab: BrowserTab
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
private struct BrowserSplitPanes<Pane: View>: View {
    @ObservedObject var split: BrowserSplit
    @ViewBuilder let pane: (BrowserSplit.Side) -> Pane
    private var savedFraction: Double {
        get { split.fraction }
        nonmutating set {
            split.fraction = newValue
            UserDefaults.standard.set(newValue, forKey: BrowserSplit.fractionKey)
        }
    }
    @State private var dragFraction: CGFloat?
    @State private var dragStart: CGFloat?

    private static var dividerWidth: CGFloat { ChromeStyle.panelChannelWidth }

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - Self.dividerWidth)
            let fraction = BrowserSplit.clampedFraction(dragFraction ?? CGFloat(savedFraction), width: width)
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
        ResizeStrip(dragging: dragFraction != nil)
        .frame(width: Self.dividerWidth)
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { gesture in
                    let start = dragStart ?? fraction
                    dragStart = start
                    dragFraction = BrowserSplit.clampedFraction(
                        start + gesture.translation.width / width, width: width)
                }
                .onEnded { _ in
                    if let dragFraction { savedFraction = Double(dragFraction) }
                    dragFraction = nil
                    dragStart = nil
                }
        )
        .onTapGesture(count: 2) {
            savedFraction = Double(BrowserSplit.defaultFraction)
        }
        .modifier(DividerControls(
            label: "Browser divider, left pane", size: fraction * width, actionTitle: "Equal widths",
            action: { savedFraction = Double(BrowserSplit.defaultFraction) },
            resize: { savedFraction = Double(BrowserSplit.clampedFraction($0 / max(1, width), width: width)) }
        ))
    }
}

/// Reports clicks inside its bounds without taking them. `WKWebView` consumes mouse events,
/// so a SwiftUI tap gesture over a page never fires; a passive local monitor does.
private struct BrowserSplitFocusTracker: NSViewRepresentable {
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
