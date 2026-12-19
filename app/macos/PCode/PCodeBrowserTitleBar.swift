import AppKit
import SwiftUI

/// Which optional controls the Browser's title bar shows inline at a given width. Anything
/// left out moves into the ⋯ menu, so the bar stays one line instead of wrapping.
enum PCodeBrowserTitleBarLayout {
    enum Item: CaseIterable, Hashable {
        // Listed by priority: earlier items keep their inline slot longest.
        case forward
        case connection
        case profile
        case split
        case viewport
        case assistantLabel
    }

    static let spacing: CGFloat = 4
    static let profileMaxWidth: CGFloat = 112
    static let connectionMaxWidth: CGFloat = 132
    static let assistantLabelExtraWidth: CGFloat = 66
    static let downloadsExtraWidth: CGFloat = PCodeChromeStyle.titleBarIconWidth + spacing

    /// Actual rendered fixed floor when all optional controls are folded into `⋯`:
    /// Back (`28`) + address margins and spacing (budget `24`) + compact `[⌖ | ✨]` (`55`)
    /// + `spacing(4)` + `⋯` (`28`) + border margin (`1`) = `140pt`.
    /// Address horizontal padding lives inside the address field's frame so it does not add to this.
    static let fixedWidth: CGFloat = 140
    static let restingAddressWidth: CGFloat = 216
    static let controlReserve = PCodeChromeStyle.titleBarIconWidth + spacing
    static let minimumAddressWidth: CGFloat = 100

    static func needsCompactBar(width: CGFloat) -> Bool {
        width < fixedWidth + minimumAddressWidth + downloadsExtraWidth
    }

    /// Use the resting budget even while editing so focus never moves the field.
    static func fitsAddress(width: CGFloat) -> Bool {
        width >= fixedWidth + controlReserve + restingAddressWidth
    }

    /// Focus widens the address floor, folding more controls away to make room to edit.
    static let focusedAddressWidth: CGFloat = 380

    /// Non-default profiles earn an inline badge; Default stays in ⋯ to keep resting chrome quiet.
    static func showsProfileInline(profileID: UUID) -> Bool {
        profileID != PCodeBrowserProfile.defaultID
    }

    /// Standard budgeted widths for available optional items, shared by the view and its tests.
    static func itemWidths(
        isConnectedOrBusy: Bool,
        showsProfile: Bool,
        viewportActive: Bool = false
    ) -> [Item: CGFloat] {
        var widths: [Item: CGFloat] = [
            .forward: PCodeChromeStyle.titleBarIconWidth + 2,
            .split: PCodeChromeStyle.titleBarIconWidth,
            .viewport: viewportActive ? PCodeBrowserViewportMenu.activeWidth : PCodeBrowserViewportMenu.inactiveWidth,
            .assistantLabel: assistantLabelExtraWidth,
        ]
        if isConnectedOrBusy {
            widths[.connection] = connectionMaxWidth
        }
        if showsProfile {
            widths[.profile] = profileMaxWidth
        }
        return widths
    }

    /// Align browser navigation with the browser viewport's leading edge:
    /// - Pinned or revealed workspace sidebar: `sidebarWidth`
    /// - Auto-hidden (unrevealed) workspace sidebar: `panelOuterInset + inlineSidebarWidth + 1`
    /// Never moves left of `baseLeading` (traffic lights + sidebar toggle).
    static func browserLeadingClearance(
        baseLeading: CGFloat,
        sidebarVisible: Bool,
        sidebarWidth: CGFloat,
        inlineSidebarWidth: CGFloat = PCodeGlobalBrowserView.inlineSidebarWidth,
        panelOuterInset: CGFloat = PCodeChromeStyle.panelOuterInset
    ) -> CGFloat {
        let viewportLeading = sidebarVisible
            ? sidebarWidth
            : panelOuterInset + inlineSidebarWidth + 1
        return max(baseLeading, viewportLeading)
    }

    /// `widths` holds each available item's width; items missing from it are unavailable.
    static func inlineItems(
        width: CGFloat,
        widths: [Item: CGFloat],
        addressFocused: Bool,
        hasDownloads: Bool = false,
        addressInSidebar: Bool = false
    ) -> Set<Item> {
        layout(width: width, widths: widths, addressFocused: addressFocused,
               hasDownloads: hasDownloads, addressInSidebar: addressInSidebar).inline
    }

    /// Extension pins consume only spare room; all actions remain available in ⋯.
    static func layout(
        width: CGFloat, widths: [Item: CGFloat], addressFocused: Bool,
        hasDownloads: Bool, addressInSidebar: Bool
    ) -> (inline: Set<Item>, extensionSlots: Int) {
        let downloadsReserve = hasDownloads ? downloadsExtraWidth : 0
        let addressWidth = addressFocused ? focusedAddressWidth : restingAddressWidth
        var remaining = width - fixedWidth - downloadsReserve - (addressInSidebar ? 0 : addressWidth)
        var shown: Set<Item> = []
        for item in Item.allCases {
            guard let itemWidth = widths[item] else { continue }
            let needed = itemWidth + spacing
            if needed <= remaining {
                shown.insert(item)
                remaining -= needed
            }
        }
        let slotWidth = PCodeChromeStyle.titleBarIconWidth + spacing
        return (shown, Int(max(0, remaining) / slotWidth))
    }
}

/// The docked Browser's toolbar, drawn inside the main window's title bar: navigation aligned
/// to the browser viewport, a focus-expanding address field with inline page accessories, and
/// a focused trailing cluster separated from window-level controls. Empty stretches stay draggable.
struct PCodeBrowserTitleBarChrome: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat
    var sidebarVisible = false
    var pane: Pane? = nil

    /// Both sides can share a store. Keep the source tab even when the vault replaces its page.
    struct Pane {
        let tab: PCodeBrowserTab
        let newTab: () -> Void
    }

    var body: some View {
        let source = pane?.tab ?? store.activeTab
        PCodeBrowserProfileSurface(source: source) {
            chrome(store, tab: source)
        } vault: { protectedStore in
            chrome(protectedStore, tab: protectedStore.activeTab)
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chrome(_ target: PCodeInspectorBrowserStore, tab: PCodeBrowserTab) -> some View {
        PCodeBrowserTitleBarTabChrome(
            workspace: workspace, store: target, tab: tab, settings: store.settings,
            sidebarVisible: sidebarVisible, pane: pane)
    }
}

private struct PCodeBrowserTitleBarTabChrome: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore
    let sidebarVisible: Bool
    let pane: PCodeBrowserTitleBarChrome.Pane?
    @ObservedObject private var downloads = PCodeBrowserDownloadList.shared
    @State private var width: CGFloat = 0
    @State private var addressFocused = false
    @State private var addressHovered = false

    private var addressInSidebar: Bool {
        pane == nil && workspace.usesBrowserSidebarAddress(settings, sidebarVisible: sidebarVisible)
    }

    private var compactBar: Bool {
        !addressInSidebar && !store.settings.isBitwardenIsolated
            && PCodeBrowserTitleBarLayout.needsCompactBar(width: width)
    }

    private var ownerPane: PCodeSessionPane? {
        workspace.panes.first { $0.browserStore === store }
    }

    private var isConnectedOrBusy: Bool {
        ownerPane != nil || tab.isWaitingForHuman || tab.isPausedByUser || tab.isAgentDriving
    }

    private var layout: (inline: Set<PCodeBrowserTitleBarLayout.Item>, extensionSlots: Int) {
        var widths = PCodeBrowserTitleBarLayout.itemWidths(
            isConnectedOrBusy: isConnectedOrBusy,
            showsProfile: PCodeBrowserTitleBarLayout.showsProfileInline(profileID: store.profile(for: tab).id),
            viewportActive: tab.viewport != nil
        )
        if pane != nil { widths[.split] = nil }
        return PCodeBrowserTitleBarLayout.layout(
            width: width - PCodeBrowserTitleBarLayout.controlReserve,
            widths: widths,
            addressFocused: addressFocused,
            hasDownloads: !downloads.items.isEmpty,
            addressInSidebar: addressInSidebar
        )
    }

    var body: some View {
        let (inline, extensionSlots) = layout
        HStack(spacing: PCodeBrowserTitleBarLayout.spacing) {
            if !compactBar {
                HStack(spacing: 2) {
                    navButton("chevron.left", help: "Back", action: tab.goBack)
                        .disabled(!tab.canGoBack)
                    if inline.contains(.forward) {
                        navButton("chevron.right", help: "Forward", action: tab.goForward)
                            .disabled(!tab.canGoForward)
                    }
                }
            }

            if addressInSidebar {
                Spacer(minLength: 4)
            } else {
                addressField.padding(.horizontal, 4)
            }

            if #available(macOS 15.4, *), store.settings.isBitwardenIsolated {
                PCodeBitwardenToolbar(tab: tab, titleBarSized: true)
                PCodeBitwardenSessionControls(store: store)
            } else if compactBar {
                overflowMenu([])
            } else {
                if #available(macOS 15.4, *), extensionSlots > 0 {
                    PCodeBrowserExtensionToolbar(tab: tab, slots: extensionSlots, titleBarSized: true)
                }
                ordinaryControls(inline)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { next in
            guard next.isFinite, abs(next - width) >= 1 else { return }
            width = next
        }
        .animation(.easeOut(duration: 0.15), value: addressFocused)
        .background {
            // New Tab lives in the browser sidebar; keep ⌘T opening the palette here.
            if pane == nil || workspace.displayedBrowserStore.activeTab === pane?.tab {
                Button("") { workspace.showBrowserPalette() }
                    .keyboardShortcut("t", modifiers: .command)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private func ordinaryControls(_ inline: Set<PCodeBrowserTitleBarLayout.Item>) -> some View {
        if inline.contains(.profile) {
            profileMenu
        }
        if inline.contains(.connection) {
            connectionMenu
        }
        if inline.contains(.split) {
            PCodeBrowserSplitMenu(
                registry: workspace.browserRegistry,
                excluding: tab.id,
                titleBarSized: true
            ) { id in
                PCodeBrowserSplitRequest.post(workspace: workspace, tabID: id)
            }
        }
        if inline.contains(.viewport) {
            PCodeBrowserViewportMenu(tab: tab, titleBarSized: true)
        }
        agentSplitControl(compact: !inline.contains(.assistantLabel))
        // Appears only once something has downloaded this run.
        PCodeBrowserDownloadsButton(titleBarSized: true)
        overflowMenu(inline)
    }

    private var addressField: some View {
        HStack(spacing: 3) {
            PCodeBrowserAddressField(
                tab: tab, workspace: store.settings.isBitwardenIsolated ? nil : workspace,
                askAgent: store.settings.isBitwardenIsolated ? nil : { tab, prompt in workspace.askBrowserAgent(tabIDs: [tab.id], prompt: prompt) },
                onFocusChange: { addressFocused = $0 },
                commandLEnabled: { [weak workspace = workspace, sourceID = pane?.tab.id] in
                    guard let workspace, workspace.browserAddressShortcutEnabled else { return false }
                    return sourceID == nil || workspace.displayedBrowserStore.activeTabID == sourceID
                }
            )
            if !addressFocused && !compactBar {
                PCodeBrowserPictureInPictureButton(tab: tab)
                if store.activeTab === tab && PCodeBrowserFill.showsInline(store) {
                    PCodeBrowserFillButton(store: store, embedded: true)
                }
                Button(action: tab.reloadOrStop) {
                    Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .regular))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PCodeAddressAccessoryButtonStyle())
                .disabled(!tab.canReloadOrStop)
                .help(tab.isLoading ? "Stop loading" : "Reload")
                .accessibilityLabel(tab.isLoading ? "Stop loading" : "Reload")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, addressFocused ? 9 : 4)
        // Padding stays inside the frame so the pill never exceeds its layout budget.
        .frame(minWidth: compactBar ? 0 : PCodeBrowserTitleBarLayout.minimumAddressWidth, maxWidth: .infinity)
        .frame(height: PCodeChromeStyle.titleBarControlHeight)
        .layoutPriority(1)
        .background(
            RoundedRectangle(cornerRadius: PCodeChromeStyle.titleBarCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(addressFocused ? 0.1 : (addressHovered ? 0.085 : 0.06)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: PCodeChromeStyle.titleBarCornerRadius, style: .continuous)
                .stroke(Color.accentColor.opacity(addressFocused ? 0.6 : 0), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .onHover { addressHovered = $0 }
        .floatingCard(
            isPresented: Binding(
                get: { store.activeTab === tab && !store.credentialChoices.isEmpty },
                set: { if !$0 { store.dismissCredentialChoices() } }
            ),
            edge: .below,
            alignment: .trailing
        ) {
            PCodeBrowserCredentialPicker(store: store)
        }
    }

    private func agentSplitControl(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: PCodeChromeStyle.titleBarCornerRadius, style: .continuous)
        return HStack(spacing: 0) {
            BrowserPointButton(workspace: workspace, tab: tab, grouped: true)
            Rectangle()
                .fill(Color.accentColor.opacity(0.22))
                .frame(width: 1, height: 13)
                .accessibilityHidden(true)
            PCodeBrowserAssistantToggle(workspace: workspace, compact: compact, grouped: true)
        }
        .fixedSize()
        .background(Color.accentColor.opacity(0.12))
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 1)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .topTrailing) {
            PCodeObserved(workspace.browserAssistant) { assistant in
                if let status = assistant.activityStatus, !assistant.isPresented {
                    Circle()
                        .fill(assistant.pendingApproval != nil ? Color.orange : status == "Paused" ? Color.yellow : Color.green)
                        .frame(width: 7, height: 7)
                        .offset(x: 2, y: -2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private var profileMenu: some View {
        let profile = store.profile(for: tab)
        let profileColor = PCodeBrowserProfileBadge.color(for: profile.id)
        return pillMenu(
            symbol: "person.circle", text: profile.name,
            maxWidth: PCodeBrowserTitleBarLayout.profileMaxWidth
        ) {
            PCodeBrowserProfileActions(workspace: workspace, store: store, tab: tab)
        }
        .pcodeTitleBarMenuChrome(
            dimAtRest: false,
            baseFill: profileColor.opacity(0.14),
            cornerRadius: PCodeChromeStyle.titleBarCornerRadius
        )
        .help("Profile: \(profile.name). Reopen in another profile or choose a profile for new tabs.")
    }

    private var connectionMenu: some View {
        let ownerTitle = ownerPane.map { workspace.displayTitle(for: $0) }
        let paused = tab.isWaitingForHuman || tab.isPausedByUser
        let driving = tab.isAgentDriving
        let fg: Color = paused ? .orange : (driving ? .accentColor : .primary)
        let pillLabel = paused ? "Paused" : (driving ? "Driving" : (ownerTitle ?? "Connect"))
        let accessibilityText: String = {
            if let ownerTitle { return "Connected to \(ownerTitle)" }
            if paused { return "Browser agent paused" }
            if driving { return "Browser agent driving" }
            return "Connect to session"
        }()
        let helpText: String = {
            if let ownerTitle { return "Connected to \(ownerTitle). Manage agent access or disconnect." }
            if paused { return "Browser agent is paused on this tab. Resume or manage agent access." }
            if driving { return "Browser agent is driving this tab. Pause or manage agent access." }
            return "Connect this tab to a session"
        }()
        return pillMenu(
            symbol: "link", text: pillLabel, foreground: fg,
            maxWidth: PCodeBrowserTitleBarLayout.connectionMaxWidth
        ) {
            if paused {
                if store.settings.loginBoundary?.source === tab {
                    Button("Cancel Sign-In") { store.cancelHumanHandoff(tabID: tab.id) }
                } else {
                    Button("Resume Agent") { store.resumeAgent(tabID: tab.id) }
                        .disabled(tab.handoff?.kind == .approval)
                }
            } else if driving {
                Button("Pause on This Tab") { store.takeControl(tabID: tab.id) }
            }
            PCodeBrowserConnectionActions(workspace: workspace, store: store, tab: tab)
        }
        .pcodeTitleBarMenuChrome(
            accented: paused || driving,
            dimAtRest: false,
            // A plain connection rests as quietly as the address field; only agent states tint.
            baseFill: paused ? Color.orange.opacity(0.12)
                : driving ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.07),
            cornerRadius: PCodeChromeStyle.titleBarCornerRadius
        )
        .accessibilityLabel(accessibilityText)
        .help(helpText)
    }

    /// A labelled pill that opens a menu. It hugs its glyph and text, truncating at `maxWidth`.
    private func pillMenu<Items: View>(
        symbol: String,
        text: String,
        foreground: Color = .primary,
        maxWidth: CGFloat,
        @ViewBuilder items: () -> Items
    ) -> some View {
        Menu(content: items) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(PCodeChromeStyle.titleBarPillIconFont)
                Text(text).lineLimit(1)
            }
            .font(PCodeChromeStyle.titleBarPillFont)
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .frame(
                maxWidth: maxWidth,
                minHeight: PCodeChromeStyle.titleBarControlHeight,
                maxHeight: PCodeChromeStyle.titleBarControlHeight
            )
            .contentShape(Rectangle())
        }
        .pcodeTitleBarLabelMenuStyle()
        .fixedSize()
    }

    private func overflowMenu(_ inline: Set<PCodeBrowserTitleBarLayout.Item>) -> some View {
        Menu {
            if compactBar {
                Button(action: tab.goBack) { Label("Back", systemImage: "chevron.left") }
                    .disabled(!tab.canGoBack)
                Button { workspace.browserAssistant.isPresented.toggle() } label: {
                    Label("Toggle Browser Assistant", systemImage: "sparkles")
                }
            }
            if !inline.contains(.forward) {
                PCodeBrowserNavigationMenuItems(tab: tab)
                Divider()
            }
            Button {
                if let pane { pane.newTab() }
                else { workspace.newContextualBrowserTab(beside: nil) }
            } label: {
                Label("New Tab", systemImage: "plus")
            }
            Menu("Profile: \(store.profile(for: tab).name)") {
                PCodeBrowserProfileActions(workspace: workspace, store: store, tab: tab)
            }
            Menu(isConnectedOrBusy ? "Connection" : "Connect to Session") {
                if tab.isWaitingForHuman || tab.isPausedByUser {
                    if store.settings.loginBoundary?.source === tab {
                        Button("Cancel Sign-In") { store.cancelHumanHandoff(tabID: tab.id) }
                    } else {
                        Button("Resume Agent") { store.resumeAgent(tabID: tab.id) }
                            .disabled(tab.handoff?.kind == .approval)
                    }
                } else if tab.isAgentDriving {
                    Button("Pause on This Tab") { store.takeControl(tabID: tab.id) }
                }
                PCodeBrowserConnectionActions(workspace: workspace, store: store, tab: tab)
            }
            if pane == nil && !inline.contains(.split) {
                Menu("Split View") {
                    PCodeBrowserSplitTabChoices(registry: workspace.browserRegistry, excluding: [tab.id]) { id in
                        PCodeBrowserSplitRequest.post(workspace: workspace, tabID: id)
                    }
                }
            }
            Divider()
            PCodeBrowserPageMenuItems(store: store, tab: tab, asksAgent: true, includeFill: store.activeTab === tab)
            Divider()
            Menu("Workspace History") {
                Button(PCodeShortcutAction.navigateBack.help("Back")) { workspace.navigateBack() }.disabled(!workspace.canNavigateBack)
                Button(PCodeShortcutAction.navigateForward.help("Forward")) { workspace.navigateForward() }.disabled(!workspace.canNavigateForward)
            }
            if pane == nil {
                Button { workspace.popOutGlobalBrowser() } label: {
                    Label("Pop Out into Separate Window", systemImage: "macwindow")
                }
            }
            if workspace.canMoveBrowserTabToNewWindow(tab.id) {
                Button { workspace.openBrowserWindow(movingTab: tab.id) } label: {
                    Label("Move Tab to New Window", systemImage: "macwindow.badge.plus")
                }
            }
            if pane == nil {
                Button { workspace.dismissGlobalBrowser() } label: {
                    Label("Close Browser", systemImage: "xmark")
                }
            }
        } label: {
            PCodeBrowserOverflowLabel(tab: tab, titleBarSized: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: PCodeChromeStyle.titleBarIconWidth, height: PCodeChromeStyle.titleBarControlHeight)
        .pcodeTitleBarMenuChrome(
            active: tab.isConsoleOpen,
            cornerRadius: PCodeChromeStyle.titleBarCornerRadius
        )
        .fixedSize()
        .help("More browser controls")
        .accessibilityLabel("More browser controls")
    }

    private func navButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(PCodeChromeStyle.titleBarIconFont)
                .frame(width: PCodeChromeStyle.titleBarIconWidth, height: PCodeChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeTitleBarButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}
