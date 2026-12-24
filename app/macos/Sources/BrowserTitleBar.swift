import AppKit
import SwiftUI

/// Which optional controls the Browser's title bar shows inline at a given width. Anything
/// left out moves into the ⋯ menu, so the bar stays one line instead of wrapping.
enum BrowserTitleBarLayout {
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
    static let downloadsExtraWidth: CGFloat = ChromeStyle.titleBarIconWidth + spacing

    /// Actual rendered fixed floor when all optional controls are folded into `⋯`:
    /// Back (`28`) + address margins and spacing (budget `24`) + compact `[⌖ | ✨]` (`55`)
    /// + `spacing(4)` + `⋯` (`28`) + border margin (`1`) = `140pt`.
    /// Address horizontal padding lives inside the address field's frame so it does not add to this.
    static let fixedWidth: CGFloat = 140
    static let restingAddressWidth: CGFloat = 216
    static let controlReserve = ChromeStyle.titleBarIconWidth + spacing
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
        profileID != BrowserProfile.defaultID
    }

    /// Standard budgeted widths for available optional items, shared by the view and its tests.
    static func itemWidths(
        isConnectedOrBusy: Bool,
        showsProfile: Bool,
        viewportActive: Bool = false
    ) -> [Item: CGFloat] {
        var widths: [Item: CGFloat] = [
            .forward: ChromeStyle.titleBarIconWidth + 2,
            .split: ChromeStyle.titleBarIconWidth,
            .viewport: viewportActive ? BrowserViewportMenu.activeWidth : BrowserViewportMenu.inactiveWidth,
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
        inlineSidebarWidth: CGFloat = GlobalBrowserView.inlineSidebarWidth,
        panelOuterInset: CGFloat = ChromeStyle.panelOuterInset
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
        let slotWidth = ChromeStyle.titleBarIconWidth + spacing
        return (shown, Int(max(0, remaining) / slotWidth))
    }
}

/// The docked Browser's toolbar, drawn inside the main window's title bar: navigation aligned
/// to the browser viewport, a focus-expanding address field with inline page accessories, and
/// a focused trailing cluster separated from window-level controls. Empty stretches stay draggable.
struct BrowserTitleBarChrome: View {
    @ObservedObject var browser: WindowBrowser
    @ObservedObject var store: InspectorBrowserStore
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat
    var sidebarVisible = false
    var pane: Pane? = nil

    /// Both sides can share a store. Keep the source tab even when the vault replaces its page.
    struct Pane {
        let tab: BrowserTab
        let newTab: () -> Void
    }

    var body: some View {
        let source = pane?.tab ?? store.activeTab
        BrowserProfileSurface(source: source) {
            chrome(store, tab: source)
        } vault: { protectedStore in
            chrome(protectedStore, tab: protectedStore.activeTab)
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, trailingClearance)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chrome(_ target: InspectorBrowserStore, tab: BrowserTab) -> some View {
        BrowserTitleBarTabChrome(
            browser: browser, store: target, tab: tab, settings: store.settings,
            sidebarVisible: sidebarVisible, pane: pane)
    }
}

private struct BrowserTitleBarTabChrome: View {
    @ObservedObject var browser: WindowBrowser
    @ObservedObject var store: InspectorBrowserStore
    @ObservedObject var tab: BrowserTab
    @ObservedObject var settings: BrowserSettingsStore
    let sidebarVisible: Bool
    let pane: BrowserTitleBarChrome.Pane?
    @ObservedObject private var downloads = BrowserDownloadList.shared
    @State private var width: CGFloat = 0
    @State private var addressFocused = false
    @State private var addressHovered = false

    private var addressInSidebar: Bool {
        pane == nil && browser.usesSidebarAddress(settings, sidebarVisible: sidebarVisible)
    }

    private var compactBar: Bool {
        !addressInSidebar && !store.settings.isBitwardenIsolated
            && BrowserTitleBarLayout.needsCompactBar(width: width)
    }

    private var ownerPane: SessionPane? {
        browser.panes.first { $0.browserStore === store }
    }

    private var isConnectedOrBusy: Bool {
        ownerPane != nil || tab.isWaitingForHuman || tab.isPausedByUser || tab.isAgentDriving
    }

    private var layout: (inline: Set<BrowserTitleBarLayout.Item>, extensionSlots: Int) {
        var widths = BrowserTitleBarLayout.itemWidths(
            isConnectedOrBusy: isConnectedOrBusy,
            showsProfile: BrowserTitleBarLayout.showsProfileInline(profileID: store.profile(for: tab).id),
            viewportActive: tab.viewport != nil
        )
        if pane != nil { widths[.split] = nil }
        return BrowserTitleBarLayout.layout(
            width: width - BrowserTitleBarLayout.controlReserve,
            widths: widths,
            addressFocused: addressFocused,
            hasDownloads: !downloads.items.isEmpty,
            addressInSidebar: addressInSidebar
        )
    }

    var body: some View {
        let (inline, extensionSlots) = layout
        HStack(spacing: BrowserTitleBarLayout.spacing) {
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
                BitwardenToolbar(tab: tab, titleBarSized: true)
                BitwardenSessionControls(store: store)
            } else if compactBar {
                overflowMenu([])
            } else {
                if #available(macOS 15.4, *), extensionSlots > 0 {
                    BrowserExtensionToolbar(tab: tab, slots: extensionSlots, titleBarSized: true)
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
            if pane == nil || browser.displayedStore.activeTab === pane?.tab {
                Button("") { browser.showPalette() }
                    .keyboardShortcut("t", modifiers: .command)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private func ordinaryControls(_ inline: Set<BrowserTitleBarLayout.Item>) -> some View {
        if inline.contains(.profile) {
            profileMenu
        }
        if inline.contains(.connection) {
            connectionMenu
        }
        if inline.contains(.split) {
            BrowserSplitMenu(
                registry: browser.registry,
                excluding: tab.id,
                titleBarSized: true
            ) { id in
                BrowserSplitRequest.post(browser: browser, tabID: id)
            }
        }
        if inline.contains(.viewport) {
            BrowserViewportMenu(tab: tab, titleBarSized: true)
        }
        agentSplitControl(compact: !inline.contains(.assistantLabel))
        // Appears only once something has downloaded this run.
        BrowserDownloadsButton(titleBarSized: true)
        overflowMenu(inline)
    }

    private var addressField: some View {
        HStack(spacing: 3) {
            BrowserAddressField(
                tab: tab, browser: store.settings.isBitwardenIsolated ? nil : browser,
                askAgent: store.settings.isBitwardenIsolated ? nil : { tab, prompt in browser.askAgent(tabIDs: [tab.id], prompt: prompt) },
                onFocusChange: { addressFocused = $0 },
                commandLEnabled: { [weak browser = browser, sourceID = pane?.tab.id] in
                    guard let browser, browser.addressShortcutEnabled else { return false }
                    return sourceID == nil || browser.displayedStore.activeTabID == sourceID
                }
            )
            if !addressFocused && !compactBar {
                BrowserPictureInPictureButton(tab: tab)
                // In a bar this narrow the URL needs the room; ⋯ has the same choices.
                if width >= 360 {
                    BrowserAdaptiveDarkButton(dark: tab.adaptiveDark, settings: tab.settings, roomForLabel: width >= 760)
                }
                if store.activeTab === tab && BrowserFill.showsInline(store) {
                    BrowserFillButton(store: store, embedded: true)
                }
                Button(action: tab.reloadOrStop) {
                    Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .regular))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AddressAccessoryButtonStyle())
                .disabled(!tab.canReloadOrStop)
                .help(tab.isLoading ? "Stop loading" : "Reload")
                .accessibilityLabel(tab.isLoading ? "Stop loading" : "Reload")
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, addressFocused ? 9 : 4)
        // Padding stays inside the frame so the pill never exceeds its layout budget.
        .frame(minWidth: compactBar ? 0 : BrowserTitleBarLayout.minimumAddressWidth, maxWidth: .infinity)
        .frame(height: ChromeStyle.titleBarControlHeight)
        .layoutPriority(1)
        .background(
            RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(addressFocused ? 0.1 : (addressHovered ? 0.085 : 0.06)))
        )
        .overlay(
            RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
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
            BrowserCredentialPicker(store: store)
        }
    }

    private func agentSplitControl(compact: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
        return HStack(spacing: 0) {
            BrowserPointButton(browser: browser, tab: tab, grouped: true)
            Rectangle()
                .fill(Color.accentColor.opacity(0.22))
                .frame(width: 1, height: 13)
                .accessibilityHidden(true)
            BrowserAssistantToggle(browser: browser, compact: compact, grouped: true)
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
            ObservedContent(browser.assistant) { assistant in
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
        let profileColor = BrowserProfileBadge.color(for: profile.id)
        return pillMenu(
            symbol: "person.circle", text: profile.name,
            maxWidth: BrowserTitleBarLayout.profileMaxWidth
        ) {
            BrowserProfileActions(browser: browser, store: store, tab: tab)
        }
        .pcodeTitleBarMenuChrome(
            dimAtRest: false,
            baseFill: profileColor.opacity(0.14),
            cornerRadius: ChromeStyle.titleBarCornerRadius
        )
        .help("Profile: \(profile.name). Reopen in another profile or choose a profile for new tabs.")
    }

    private var connectionMenu: some View {
        let ownerTitle = ownerPane.map { browser.host.sessionTitle($0) }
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
            maxWidth: BrowserTitleBarLayout.connectionMaxWidth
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
            BrowserConnectionActions(browser: browser, store: store, tab: tab)
        }
        .pcodeTitleBarMenuChrome(
            accented: paused || driving,
            dimAtRest: false,
            // A plain connection rests as quietly as the address field; only agent states tint.
            baseFill: paused ? Color.orange.opacity(0.12)
                : driving ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.07),
            cornerRadius: ChromeStyle.titleBarCornerRadius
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
                    .font(ChromeStyle.titleBarPillIconFont)
                Text(text).lineLimit(1)
            }
            .font(ChromeStyle.titleBarPillFont)
            .foregroundStyle(foreground)
            .padding(.horizontal, 8)
            .frame(
                maxWidth: maxWidth,
                minHeight: ChromeStyle.titleBarControlHeight,
                maxHeight: ChromeStyle.titleBarControlHeight
            )
            .contentShape(Rectangle())
        }
        .pcodeTitleBarLabelMenuStyle()
        .fixedSize()
    }

    private func overflowMenu(_ inline: Set<BrowserTitleBarLayout.Item>) -> some View {
        Menu {
            if compactBar {
                Button(action: tab.goBack) { Label("Back", systemImage: "chevron.left") }
                    .disabled(!tab.canGoBack)
                Button { browser.assistant.isPresented.toggle() } label: {
                    Label("Toggle Browser Assistant", systemImage: "sparkles")
                }
            }
            if !inline.contains(.forward) {
                BrowserNavigationMenuItems(tab: tab)
                Divider()
            }
            Button {
                if let pane { pane.newTab() }
                else { browser.newContextualTab(beside: nil) }
            } label: {
                Label("New Tab", systemImage: "plus")
            }
            Menu("Profile: \(store.profile(for: tab).name)") {
                BrowserProfileActions(browser: browser, store: store, tab: tab)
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
                BrowserConnectionActions(browser: browser, store: store, tab: tab)
            }
            if pane == nil && !inline.contains(.split) {
                Menu("Split View") {
                    BrowserSplitTabChoices(registry: browser.registry, excluding: [tab.id]) { id in
                        BrowserSplitRequest.post(browser: browser, tabID: id)
                    }
                }
            }
            Divider()
            BrowserPageMenuItems(store: store, tab: tab, asksAgent: true, includeFill: store.activeTab === tab)
            Divider()
            Menu("Workspace History") {
                Button(ShortcutAction.navigateBack.help("Back")) { browser.host.navigate(.back) }.disabled(!browser.host.canNavigate(.back))
                Button(ShortcutAction.navigateForward.help("Forward")) { browser.host.navigate(.forward) }.disabled(!browser.host.canNavigate(.forward))
            }
            if pane == nil {
                Button { browser.popOut() } label: {
                    Label("Pop Out into Separate Window", systemImage: "macwindow")
                }
            }
            if browser.canMoveTabToNewWindow(tab.id) {
                Button { browser.openWindow(movingTab: tab.id) } label: {
                    Label("Move Tab to New Window", systemImage: "macwindow.badge.plus")
                }
            }
            if pane == nil {
                Button { browser.dismiss() } label: {
                    Label("Close Browser", systemImage: "xmark")
                }
            }
        } label: {
            BrowserOverflowLabel(tab: tab, titleBarSized: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: ChromeStyle.titleBarIconWidth, height: ChromeStyle.titleBarControlHeight)
        .pcodeTitleBarMenuChrome(
            active: tab.isConsoleOpen,
            cornerRadius: ChromeStyle.titleBarCornerRadius
        )
        .fixedSize()
        .help("More browser controls")
        .accessibilityLabel("More browser controls")
    }

    private func navButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(ChromeStyle.titleBarIconFont)
                .frame(width: ChromeStyle.titleBarIconWidth, height: ChromeStyle.titleBarControlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}
