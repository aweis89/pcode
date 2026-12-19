import AppKit
import SwiftUI
import WebKit

/// Shared page surface for the inspector, full browser and standalone window.
struct PCodeInspectorBrowserView<TrailingControls: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    var agentEnabled: Bool
    var canToggleAgent: Bool
    var onSetAgentEnabled: ((Bool) -> Void)?
    var scopeMode: PCodeBrowserScopeMode?
    /// Shows this tab instead of the store's active one (split view's unfocused side).
    var tab: PCodeBrowserTab?
    /// The window's title bar hosts the toolbar (`PCodeBrowserTitleBarChrome`), so the page
    /// starts with its content instead of a toolbar row.
    var toolbarInTitleBar: Bool
    let trailingControls: () -> TrailingControls

    init(
        store: PCodeInspectorBrowserStore,
        tab: PCodeBrowserTab? = nil,
        agentEnabled: Bool = false,
        canToggleAgent: Bool = false,
        onSetAgentEnabled: ((Bool) -> Void)? = nil,
        scopeMode: PCodeBrowserScopeMode? = nil,
        toolbarInTitleBar: Bool = false,
        @ViewBuilder trailingControls: @escaping () -> TrailingControls
    ) {
        self.store = store
        self.tab = tab.flatMap { tab in store.tabs.contains { $0 === tab } ? tab : nil }
        self.agentEnabled = agentEnabled
        self.canToggleAgent = canToggleAgent
        self.onSetAgentEnabled = onSetAgentEnabled
        self.scopeMode = scopeMode
        self.toolbarInTitleBar = toolbarInTitleBar
        self.trailingControls = trailingControls
    }

    var body: some View {
        PCodeBrowserProfileSurface(source: tab ?? store.activeTab) {
            ordinaryPage
        } vault: { protectedStore in
            PCodeBrowserPageView(
                store: protectedStore, tab: protectedStore.activeTab, settings: protectedStore.settings,
                agentEnabled: false, canToggleAgent: false, scopeMode: nil,
                toolbarInTitleBar: toolbarInTitleBar, trailingControls: { EmptyView() }
            )
            .task(id: protectedStore.storeID) {
                if #available(macOS 15.4, *) {
                    await PCodeBitwardenBrowser.shared.presentRequestedPopup(in: protectedStore)
                }
            }
        }
    }

    private var ordinaryPage: some View {
        PCodeBrowserPageView(
            store: store,
            tab: tab ?? store.activeTab,
            settings: store.settings,
            agentEnabled: agentEnabled,
            canToggleAgent: canToggleAgent,
            onSetAgentEnabled: onSetAgentEnabled,
            scopeMode: scopeMode,
            toolbarInTitleBar: toolbarInTitleBar,
            trailingControls: trailingControls
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension PCodeInspectorBrowserView where TrailingControls == EmptyView {
    init(
        store: PCodeInspectorBrowserStore,
        tab: PCodeBrowserTab? = nil,
        agentEnabled: Bool = false,
        canToggleAgent: Bool = false,
        onSetAgentEnabled: ((Bool) -> Void)? = nil,
        scopeMode: PCodeBrowserScopeMode? = nil
    ) {
        self.init(
            store: store,
            tab: tab,
            agentEnabled: agentEnabled,
            canToggleAgent: canToggleAgent,
            onSetAgentEnabled: onSetAgentEnabled,
            scopeMode: scopeMode,
            trailingControls: { EmptyView() }
        )
    }
}

/// Toolbar, auto-hiding horizontal tab strip, per-tab handoff banner, page, and console drawer.
private struct PCodeBrowserPageView<TrailingControls: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore
    var agentEnabled: Bool
    var canToggleAgent: Bool
    var onSetAgentEnabled: ((Bool) -> Void)?
    var scopeMode: PCodeBrowserScopeMode?
    var toolbarInTitleBar: Bool
    let trailingControls: () -> TrailingControls
    @State private var toolbarWidth: CGFloat?
    @State private var addressFocused = false

    private var hasTrailingControls: Bool {
        TrailingControls.self != EmptyView.self
    }

    /// Minimum width to keep nav, address, point, inline tools and trailing controls on one row
    /// (with tab controls on row 2 when scoped).
    private var inlineToolsThreshold: CGFloat {
        var width: CGFloat = 16 // horizontal padding
        width += 48 + 12 // back, forward + spacing
        width += 120 + 16 + 23 // usable address field + internal padding + inline reload
        if let scope = scopeMode, scope.pane == nil { width += 28 } // BrowserPointButton
        width += 28 // overflow
        width += tab.viewport == nil ? 28 : PCodeBrowserViewportMenu.activeWidth + 4 // viewport
        if showInlineFill { width += 28 } // fill
        if hasTrailingControls { width += 176 } // split, labeled assistant, window controls
        return width
    }

    /// Minimum width to keep `PCodeBrowserTabControls` inline on row 1 (global browser only).
    private var inlineTabControlsThreshold: CGFloat {
        // The standalone browser only needs a link icon until the tab has a session or status.
        let hasSession = scopeMode?.workspace.panes.contains { $0.browserStore === store } == true
        let connectionWidth: CGFloat = hasSession || tab.isWaitingForHuman || tab.isPausedByUser || tab.isAgentDriving
            ? 112 : 28
        return inlineToolsThreshold + 96 + connectionWidth + 22 + 16
    }

    /// In the inspector or a narrow global/split pane, profile/connection/new-tab controls
    /// move to their own row so the address bar stays usable.
    private var tabControlsInSecondRow: Bool {
        guard let scope = scopeMode else { return false }
        if scope.pane != nil { return true }
        guard let toolbarWidth else { return false }
        return toolbarWidth < inlineTabControlsThreshold
    }

    private var extensionSlots: Int {
        guard let toolbarWidth else { return 0 }
        let inlineTabs = scopeMode != nil && !tabControlsInSecondRow
        let reserved = inlineTabs ? inlineTabControlsThreshold : inlineToolsThreshold
        return Int(max(0, toolbarWidth - reserved) / 30) // 24pt button + 6pt spacing
    }

    /// Below `inlineToolsThreshold`, secondary tools fold into an overflow menu while keeping
    /// back, address, agent/point and trailing split/window controls directly accessible.
    private var isCompactToolbar: Bool {
        guard let toolbarWidth else { return false }
        return toolbarWidth < inlineToolsThreshold
    }

    var body: some View {
        VStack(spacing: 0) {
            if !toolbarInTitleBar {
                PCodeBrowserToolbarWidthBox {
                    VStack(spacing: 0) {
                        toolbar

                        if let scope = scopeMode, tabControlsInSecondRow {
                            Divider()
                            tabControls(scope, fullRow: true)
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    guard width.isFinite, width > 0 else { return }
                    if abs((toolbarWidth ?? -1) - width) >= 1 {
                        toolbarWidth = width
                    }
                }

                Divider()
            }

            if let scope = scopeMode, scope.pane?.browserStore === store, store.tabs.count > 1 {
                PCodeBrowserTabStrip(store: store, settings: settings, scopeMode: scope)
                Divider()
            }

            if #available(macOS 15.4, *), let boundary = PCodeBitwardenBrowser.shared.login, boundary.destination === store {
                PCodeBrowserLoginReview(boundary: boundary, tab: tab)
                    .onDisappear { if boundary.destination === store { boundary.pauseReview() } }
                Divider()
            } else if #available(macOS 15.4, *), let boundary = settings.loginBoundary, boundary.source === tab {
                PCodeBrowserLoginBanner(boundary: boundary)
                Divider()
            } else if tab.isWaitingForHuman || tab.isPausedByUser {
                humanHandoffBanner
                Divider()
            }
            if let status = store.standaloneFillStatus {
                fillStatusBanner(status)
                Divider()
            }

            if let passkeyPrompt = tab.passkeyFallbackPrompt {
                passkeyFallbackBanner(passkeyPrompt)
                Divider()
            }

            // Everything over the page shares its viewport frame: the agent overlay draws in
            // web-view coordinates, and stays above the PDF viewer and empty state.
            PCodeBrowserViewportFrame(tab: tab) {
                ZStack {
                    PCodeBrowserWebViewContainer(webView: tab.webView)

                    // Both sit over the live page, which keeps history and agent access as is.
                    if let document = tab.pdfDocument {
                        PCodeBrowserPDFView(document: document, tab: tab)
                            .id(ObjectIdentifier(document))
                            .allowsHitTesting(tab.navigationError == nil)
                    }

                    if let error = tab.navigationError {
                        navigationErrorOverlay(error)
                    } else if tab.currentURLString.isEmpty && !tab.isLoading {
                        emptyStateOverlay
                    }

                    PCodeBrowserAgentOverlayView(control: tab.agentControl, mark: tab.agentMark)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                if tab.pdfDocument == nil && tab.navigationError == nil { PCodeBrowserFindBar(model: tab.find) }
            }
            .onAppear(perform: connectAskAgent)
            .onChange(of: tab.id) { _, _ in connectAskAgent() }

            if tab.isConsoleOpen {
                Divider()
                PCodeBrowserConsoleDrawer(
                    tab: tab,
                    errorsOnly: $tab.consoleErrorsOnly,
                    close: { tab.isConsoleOpen = false }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        HStack(spacing: isCompactToolbar ? 4 : 6) {
            Button(action: tab.goBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
            .disabled(!tab.canGoBack)
            .help("Back")

            if !isCompactToolbar {
                Button(action: tab.goForward) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
                .disabled(!tab.canGoForward)
                .help("Forward")
            }

            // One persistent AppKit field (never duplicated across layout modes, so resizing
            // preserves focus and its floating suggestion panel).
            HStack(spacing: 3) {
                PCodeBrowserAddressField(
                    tab: tab, workspace: scopeMode?.workspace,
                    askAgent: scopeMode.map { scope in
                        { tab, prompt in scope.workspace.askBrowserAgent(tabIDs: [tab.id], prompt: prompt) }
                    },
                    onFocusChange: { addressFocused = $0 },
                    commandLEnabled: scopeMode.flatMap { scope -> (() -> Bool)? in
                        guard scope.pane == nil else { return nil }
                        return { [weak workspace = scope.workspace, weak tab] in
                            guard let workspace, let tab else { return false }
                            return workspace.browserAddressShortcutEnabled
                                && workspace.displayedBrowserStore.activeTab === tab
                        }
                    }
                )
                .layoutPriority(1)
                // Like the title bar: accessories step aside while the URL is being edited.
                if !addressFocused {
                    PCodeBrowserPictureInPictureButton(tab: tab)
                        .padding(.vertical, -2) // a 20pt accessory inside the 4pt-padded pill
                    // Inside the pill's trailing edge, matching the main window's title bar.
                    if !isCompactToolbar {
                        Button(action: tab.reloadOrStop) {
                            Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .regular))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PCodeAddressAccessoryButtonStyle())
                        .padding(.vertical, -2)
                        .disabled(!tab.canReloadOrStop)
                        .help(tab.isLoading ? "Stop loading" : "Reload")
                        .accessibilityLabel(tab.isLoading ? "Stop loading" : "Reload")
                    }
                }
            }
                .frame(minWidth: isCompactToolbar ? 44 : 80, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isCompactToolbar ? 6 : 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )

            if let scope = scopeMode, scope.pane == nil {
                BrowserPointButton(workspace: scope.workspace, tab: tab)
                if !tabControlsInSecondRow {
                    tabControls(scope, fullRow: false)
                }
            }

            if #available(macOS 15.4, *), settings.isBitwardenIsolated {
                PCodeBitwardenToolbar(tab: tab)
                PCodeBitwardenSessionControls(store: store)
            } else {
                if #available(macOS 15.4, *), extensionSlots > 0 {
                    PCodeBrowserExtensionToolbar(tab: tab, slots: extensionSlots, offersBitwarden: scopeMode != nil)
                }
                if !isCompactToolbar && showInlineFill { fillButton }
                if !isCompactToolbar { PCodeBrowserViewportMenu(tab: tab) }
                overflowMenu
            }

            trailingControls()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .floatingCard(
            isPresented: Binding(
                get: { !store.credentialChoices.isEmpty },
                set: { if !$0 { store.dismissCredentialChoices() } }
            ),
            edge: .below,
            alignment: .trailing
        ) {
            PCodeBrowserCredentialPicker(store: store)
        }
    }

    private var showInlineFill: Bool { PCodeBrowserFill.showsInline(store) }

    private var overflowMenu: some View {
        Menu {
            if isCompactToolbar {
                PCodeBrowserNavigationMenuItems(tab: tab)
                Divider()
            }
            PCodeBrowserPageMenuItems(
                store: store, tab: tab, asksAgent: scopeMode != nil,
                includeFill: isCompactToolbar || !showInlineFill)
        } label: {
            PCodeBrowserOverflowLabel(tab: tab)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 24, height: 22)
        .pcodeTitleBarMenuChrome(
            active: tab.isConsoleOpen,
            cornerRadius: 5
        )
        .fixedSize()
        .help("More browser controls")
        .accessibilityLabel("More browser controls")
    }

    /// Selected text from this tab (context menus, toolbar) goes to the workspace's agent.
    private func connectAskAgent() {
        guard let workspace = scopeMode?.workspace else { return }
        let tab = self.tab
        tab.onAskAgent = { [weak workspace, weak tab] text in
            guard let workspace, let tab else { return }
            workspace.askBrowserAgent(tabIDs: [tab.id], selection: text)
        }
    }

    private func tabControls(_ scope: PCodeBrowserScopeMode, fullRow: Bool) -> some View {
        PCodeBrowserTabControls(
            workspace: scope.workspace, store: store, tab: tab, settings: settings, pane: scope.pane,
            fullRow: fullRow, agentEnabled: agentEnabled, canToggleAgent: canToggleAgent,
            onSetAgentEnabled: onSetAgentEnabled)
    }

    private var handoffTitle: String {
        switch tab.handoff?.kind {
        case .login: return "Sign in · Agent paused"
        case .approval: return "Review before approving · Agent paused"
        case .manual: return "Waiting for you · Agent paused"
        case nil: return "You have control"
        }
    }

    private var humanHandoffBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(handoffTitle, systemImage: "hand.raised.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(tab.humanHandoffReason ?? "Interact with the page, then click Resume Agent.")
                    .font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
                if tab.handoff?.highlighted == true {
                    Text("Target marked briefly in orange.").font(.caption).foregroundStyle(.secondary)
                }
                if let next = tab.handoff?.nextStep, !next.isEmpty {
                    Text("After resume: \(next)").font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                if let status = store.fillStatus {
                    Text(status)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if tab.canOfferNavigationResume {
                Toggle("Resume after I follow a link or submit to a new path on this site", isOn: $tab.resumeOnNavigation)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .disabled(tab.isLoading)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    if tab.pageHasLoginForm && !store.credentialProviders.isEmpty {
                        handoffFillButton
                    }
                    Spacer(minLength: 0)
                    handoffActionButtons
                }
                VStack(alignment: .leading, spacing: 6) {
                    if tab.pageHasLoginForm && !store.credentialProviders.isEmpty {
                        handoffFillButton
                    }
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        handoffActionButtons
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    private var handoffFillButton: some View {
        PCodeBrowserFillControl(store: store) { Label(fillLabel, systemImage: "key.fill") }
            .buttonStyle(.bordered)
            .fixedSize()
            .disabled(store.isFetchingCredentials)
    }

    @ViewBuilder
    private var handoffActionButtons: some View {
        Button("Cancel") { store.cancelHumanHandoff(tabID: tab.id) }
            .buttonStyle(.bordered)
            .fixedSize()
        Button(tab.handoff?.kind == .approval ? "Approve & Resume" : "Resume Agent") {
            store.resumeAgent(tabID: tab.id)
        }
        .buttonStyle(.borderedProminent)
        .tint(.orange)
        .fixedSize()
    }

    private func fillStatusBanner(_ status: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "key.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                store.clearFillStatus()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss status")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.04))
    }

    private func passkeyFallbackBanner(_ prompt: PCodeBrowserPasskey.Prompt) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "person.badge.key.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text(prompt.message)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Open in Safari") {
                if !tab.openPasskeyPageInSafari() { NSSound.beep() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            Button {
                tab.dismissPasskeyFallback()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
            .accessibilityLabel("Dismiss passkey notice")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05))
    }

    private var fillLabel: String { PCodeBrowserFill.label(store) }

    private var fillButton: some View { PCodeBrowserFillButton(store: store) }

    private func navigationErrorOverlay(_ error: PCodeBrowserTab.NavigationError) -> some View {
        let failedAddress = error.url?.host.flatMap { $0.isEmpty ? nil : $0 } ?? error.url?.absoluteString
        return VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.orange)
                .frame(width: 54, height: 54)
                .background(Color.orange.opacity(0.12), in: Circle())
            Text("Can't open this page")
                .font(.system(size: 20, weight: .semibold, design: .rounded))
            if let failedAddress, !failedAddress.isEmpty {
                Text(failedAddress)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(error.url?.absoluteString ?? failedAddress)
                    .frame(maxWidth: 420)
            }
            Text(error.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            HStack(spacing: 10) {
                if tab.hasPriorCommittedPage || tab.canGoBack {
                    Button("Go Back") {
                        tab.goBack()
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
                Button {
                    _ = tab.retryFailedNavigation()
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .fontWeight(.medium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
            }
            .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var emptyStateOverlay: some View {
        VStack(spacing: 12) {
            Image(systemName: "globe")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Color.accentColor)
                .frame(width: 54, height: 54)
                .background(Color.accentColor.opacity(0.1), in: Circle())
            Text("Where to?")
                .font(.system(size: 22, weight: .semibold, design: .rounded))
            Text("Search or enter a URL in the address bar.")
                .foregroundStyle(.secondary)
            if let scope = scopeMode {
                Button {
                    scope.workspace.askBrowserAgent(tabIDs: [tab.id])
                } label: {
                    Label("Ask agent", systemImage: "sparkles")
                        .fontWeight(.medium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .padding(.top, 6)
                Text("Or press ⇧ Return in the address bar to ask.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(20)
    }
}

/// Lets a responsive bar report a compact minimum width to `NSHostingController(sizingOptions: [.minSize])`
/// even while currently showing its wider layout, so narrowing a window or split pane never jams,
/// while clipping any content that cannot shrink further so it never bleeds across panes.
struct PCodeBrowserToolbarWidthBox<Content: View>: View {
    var fallbackMeasureWidth: CGFloat
    @ViewBuilder var content: () -> Content

    init(fallbackMeasureWidth: CGFloat = 320, @ViewBuilder content: @escaping () -> Content) {
        self.fallbackMeasureWidth = fallbackMeasureWidth
        self.content = content
    }

    var body: some View {
        PCodeBrowserToolbarWidthLayout(fallbackMeasureWidth: fallbackMeasureWidth) {
            content()
        }
        .clipped()
    }
}

struct PCodeBrowserToolbarWidthLayout: Layout {
    var fallbackMeasureWidth: CGFloat = 320

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        if let width = proposal.width, width.isFinite {
            let measureWidth = width > 0 ? width : fallbackMeasureWidth
            let height = child.sizeThatFits(ProposedViewSize(width: measureWidth, height: proposal.height)).height
            return CGSize(width: width, height: height)
        }
        return child.sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

enum PCodeBrowserFill {
    @MainActor static func label(_ store: PCodeInspectorBrowserStore) -> String {
        store.credentialProviders.count == 1
            ? "Fill from \(store.credentialProviders[0].displayName)"
            : "Fill from…"
    }

    /// A fill button earns a toolbar slot only while the page has something to fill.
    @MainActor static func showsInline(_ store: PCodeInspectorBrowserStore) -> Bool {
        !store.credentialProviders.isEmpty && (store.canFill || store.isFetchingCredentials)
    }
}

/// Choose a vault before disclosing the site or triggering an unlock prompt.
private struct PCodeBrowserFillControl<Content: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ViewBuilder let label: () -> Content

    var body: some View {
        if store.credentialProviders.count > 1 {
            Menu {
                PCodeBrowserProviderActions(store: store)
            } label: { label() }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        } else if let provider = store.credentialProviders.first {
            Button { store.beginFill(from: provider) } label: { label() }
        }
    }
}

private struct PCodeBrowserProviderActions: View {
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        ForEach(store.credentialProviders, id: \.self) { provider in
            Button { store.beginFill(from: provider) } label: {
                Label("Fill from \(provider.displayName)", systemImage: "key.fill")
            }
            .disabled(!store.canFill)
        }
    }
}

struct PCodeBrowserFillButton: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    /// Compact variant nestled inside the title bar's address field pill.
    var embedded: Bool = false

    var body: some View {
        let label = PCodeBrowserFill.label(store)
        PCodeBrowserFillControl(store: store) {
            Group {
                if store.isFetchingCredentials {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "key")
                        .font(.system(size: embedded ? 11.5 : 12, weight: .regular))
                }
            }
            .frame(width: embedded ? 20 : 24, height: embedded ? 20 : 22)
            .contentShape(Rectangle())
        }
        .modifier(FillButtonStyle(embedded: embedded))
        .disabled(!store.canFill)
        .help(
            store.supportsAgent
                ? label + " (pauses the agent on this tab; it never sees the filled values)"
                : label
        )
        .accessibilityLabel(label)
    }

    private struct FillButtonStyle: ViewModifier {
        let embedded: Bool

        func body(content: Content) -> some View {
            if embedded {
                content.buttonStyle(PCodeAddressAccessoryButtonStyle())
            } else {
                content.buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
            }
        }
    }
}

/// Forward and Reload, for menus that stand in for the inline buttons in narrow bars.
struct PCodeBrowserNavigationMenuItems: View {
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        Button(action: tab.goForward) {
            Label("Forward", systemImage: "chevron.right")
        }
        .disabled(!tab.canGoForward)

        Button(action: tab.reloadOrStop) {
            Label(
                tab.isLoading ? "Stop Loading" : "Reload",
                systemImage: tab.isLoading ? "xmark" : "arrow.clockwise"
            )
        }
        .disabled(!tab.canReloadOrStop)
    }
}

/// The less common page actions every browser toolbar keeps behind its ⋯ menu.
struct PCodeBrowserPageMenuItems: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    /// Offer "Ask Agent About Selection" (surfaces with a workspace to ask).
    let asksAgent: Bool
    /// Offer Fill here because the toolbar has no inline fill button.
    let includeFill: Bool

    var body: some View {
        if asksAgent {
            Button {
                Task { if !(await tab.askAgentAboutSelection()) { NSSound.beep() } }
            } label: {
                Label("Ask Agent About Selection", systemImage: "text.bubble")
            }
        }

        Button {
            Task { if !(await tab.togglePictureInPicture()) { NSSound.beep() } }
        } label: {
            Label(
                tab.isPictureInPictureActive ? "Exit Picture in Picture" : "Picture in Picture",
                systemImage: tab.isPictureInPictureActive ? "pip.exit" : "pip.enter"
            )
        }
        .disabled(tab.pdfDocument != nil || (!tab.isPictureInPictureActive && tab.currentURLString.isEmpty))

        Button {
            if !tab.printPage() { NSSound.beep() }
        } label: {
            Label("Print…", systemImage: "printer")
        }
        .disabled(!tab.canPrint)

        Button {
            tab.openInDefaultBrowser()
        } label: {
            Label("Open in Default Browser", systemImage: "safari")
        }
        .disabled(tab.defaultBrowserURL == nil)

        Menu(tab.viewport.map { "Viewport: \($0.label)" } ?? "Viewport: Responsive") {
            PCodeBrowserViewportMenuItems(tab: tab)
        }

        PCodeBrowserSitePermissionItems(tab: tab)
        PCodeBrowserClearSiteDataItem(tab: tab)
        PCodeBrowserContentBlockingMenuItem(tab: tab, settings: tab.settings)

        Button {
            if !tab.isConsoleOpen {
                tab.consoleErrorsOnly = false
                tab.drawerShowsNetwork = false
            }
            tab.isConsoleOpen.toggle()
        } label: {
            let title = tab.isConsoleOpen
                ? "Hide Console"
                : (tab.errorCount > 0 ? "Show Console (\(tab.errorCount))" : "Show Console")
            Label(title, systemImage: "terminal")
        }

        if #available(macOS 15.4, *) {
            PCodeBrowserExtensionToolbar(tab: tab, offersBitwarden: asksAgent)
        }

        if includeFill && !store.credentialProviders.isEmpty {
            Divider()
            PCodeBrowserProviderActions(store: store)
        }
    }
}

/// Per-site ad/tracker blocking toggle inside the page ⋯ menu.
private struct PCodeBrowserContentBlockingMenuItem: View {
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore

    var body: some View {
        if settings.contentBlocking.enabled {
            let siteHost = tab.contentBlockingSiteHost
            let disabledOnSite = siteHost != nil && tab.isContentBlockingDisabledForCurrentSite
            Button {
                tab.toggleContentBlockingForCurrentSite()
            } label: {
                Label(
                    disabledOnSite ? "Enable Blocking on This Site" : "Disable Blocking on This Site",
                    systemImage: disabledOnSite ? "shield" : "shield.slash"
                )
            }
            .disabled(siteHost == nil)
        } else {
            Button {
                settings.setContentBlockingEnabled(true)
            } label: {
                Label("Enable Content Blocking", systemImage: "shield")
            }
        }
    }
}

/// The ⋯ glyph; tinted while the console is open.
struct PCodeBrowserOverflowLabel: View {
    @ObservedObject var tab: PCodeBrowserTab
    /// Use full window title-bar metrics (`28×26`, `13pt`) when hosted in the main title bar.
    var titleBarSized = false

    var body: some View {
        Image(systemName: "ellipsis")
            .font(titleBarSized ? PCodeChromeStyle.titleBarIconFont : .system(size: 11.5, weight: .medium))
            .foregroundStyle(tab.isConsoleOpen ? Color.accentColor : Color.primary)
            .frame(
                width: titleBarSized ? PCodeChromeStyle.titleBarIconWidth : 24,
                height: titleBarSized ? PCodeChromeStyle.titleBarControlHeight : 22
            )
            .contentShape(Rectangle())
    }
}

/// In narrow panes these controls get their own row so the address field stays usable.
struct PCodeBrowserTabControls: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore
    let pane: PCodeSessionPane?
    let fullRow: Bool
    let agentEnabled: Bool
    let canToggleAgent: Bool
    let onSetAgentEnabled: ((Bool) -> Void)?
    @State private var showingTabs = false

    var body: some View {
        HStack(spacing: 5) {
            profileMenu
            connectionMenu
            if fullRow { Spacer(minLength: 0) }
            if let pane {
                Button { workspace.newContextualBrowserTab(beside: pane) } label: {
                    Image(systemName: "plus").frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
                .keyboardShortcut("t", modifiers: .command)
                .help("New tab")
                .accessibilityLabel("New tab")

                Button { showingTabs.toggle() } label: {
                    Image(systemName: "square.on.square").frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(active: showingTabs, cornerRadius: 5))
                .help("Show all tabs")
                .accessibilityLabel("Show all tabs")
                .popover(isPresented: $showingTabs) {
                    PCodeBrowserPaletteView(
                        workspace: workspace, registry: workspace.browserRegistry,
                        pane: pane, mode: .tabs, dismiss: { showingTabs = false })
                }
                Button { workspace.promoteInspectorTab(tab.id, from: pane) } label: {
                    Image(systemName: "rectangle.split.2x1").frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
                .help("Open in Browser split beside Sessions")
                .accessibilityLabel("Open in Browser split")
                Button { workspace.showBrowserTab(tab.id, beside: nil) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
                .help("Expand to full browser")
                .accessibilityLabel("Expand to full browser")
                Button { workspace.popOutBrowserTab(tab.id) } label: {
                    Image(systemName: "macwindow").frame(width: 24, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
                .help("Pop out tab into a separate window")
                .accessibilityLabel("Pop out tab")
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .background {
            if pane == nil {
                Button("") { workspace.showBrowserPalette() }
                    .keyboardShortcut("t", modifiers: .command)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, fullRow ? 8 : 0)
        .padding(.vertical, fullRow ? 3 : 0)
    }

    private var profileMenu: some View {
        let profile = store.profile(for: tab)
        return Menu {
            PCodeBrowserProfileActions(workspace: workspace, store: store, tab: tab)
        } label: {
            // AppKit uses the first Text as a menu's title; a badge initial here
            // would hide the account name even with ample toolbar space.
            Label(profile.name, systemImage: "person.circle")
                .lineLimit(1)
                .foregroundStyle(Color.primary)
                .frame(height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 7)
        .frame(maxWidth: 108, minHeight: 22, maxHeight: 22)
        .pcodeTitleBarMenuChrome(
            dimAtRest: false,
            baseFill: PCodeBrowserProfileBadge.color(for: profile.id).opacity(0.14),
            cornerRadius: 5
        )
        .layoutPriority(1)
        .help("Profile: \(profile.name). Reopen in another profile or choose a profile for new tabs.")
    }

    private var connectionMenu: some View {
        let owner = workspace.panes.first { $0.browserStore === store }
        let title = owner.map { workspace.displayTitle(for: $0) } ?? "Connect"
        let paused = tab.isWaitingForHuman || tab.isPausedByUser
        let driving = tab.isAgentDriving
        let ownSession = pane?.browserStore === store
        let isLabeled = owner != nil || paused || driving
        let fg: Color = paused ? .orange : (driving ? .accentColor : .primary)
        return Menu {
            if paused {
                if store.settings.loginBoundary?.source === tab {
                    Button("Cancel Sign-In") { store.cancelHumanHandoff(tabID: tab.id) }
                } else {
                    Button("Resume Agent") { store.resumeAgent(tabID: tab.id) }
                        .disabled(tab.handoff?.kind == .approval)
                }
            } else if driving || (ownSession && agentEnabled && store.isAgentAllowed(tab)) {
                Button("Pause on This Tab") { store.takeControl(tabID: tab.id) }
            }
            if ownSession, let onSetAgentEnabled {
                Toggle("Agent Control for Session", isOn: Binding(get: { agentEnabled }, set: onSetAgentEnabled))
                    .disabled(!canToggleAgent)
            }
            PCodeBrowserConnectionActions(workspace: workspace, store: store, tab: tab)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: owner == nil ? "link" : "link.circle.fill")
                if isLabeled {
                    Text(paused ? "Paused" : driving ? "Driving" : title).lineLimit(1)
                }
            }
            .foregroundStyle(fg)
            .frame(minWidth: isLabeled ? nil : 24, minHeight: 22, maxHeight: 22)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, isLabeled ? 7 : 0)
        .frame(minWidth: isLabeled ? nil : 24, maxWidth: isLabeled ? 132 : 24, minHeight: 22, maxHeight: 22)
        .pcodeTitleBarMenuChrome(
            accented: paused || driving,
            dimAtRest: !isLabeled,
            baseFill: isLabeled ? Color.primary.opacity(0.07) : .clear,
            cornerRadius: 5
        )
        .accessibilityLabel(owner == nil ? "Connect to session" : "Connected to \(title)")
        .help(owner == nil ? "Connect this tab to a session" : "Connected to \(title). Manage agent access or disconnect.")
    }
}

struct PCodeBrowserConnectionActions: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        let owner = workspace.panes.first { $0.browserStore === store }
        if let owner {
            if store.profile(for: tab).allowAgent {
                Toggle("Allow Agent on This Tab", isOn: Binding(
                    get: { store.isAgentAllowed(tab) }, set: { store.setAgentAllowed($0, for: tab) }))
                Text("Session agent control must also be on.")
            } else {
                Text("Agent control is disabled for this profile.")
            }
            Divider()
            Button("Disconnect from \(workspace.displayTitle(for: owner))") {
                workspace.connectBrowserTab(tab.id, to: nil)
            }
            .disabled(!store.canTransferTab(tab.id))
        }
        if workspace.panes.isEmpty {
            Text("Open a session to connect this tab.")
        } else if workspace.panes.count > 1 || owner == nil {
            Menu("Connect to Session") {
                ForEach(workspace.panes.filter { $0.id != owner?.id }) { target in
                    Button("\(workspace.projectName(for: target)) — \(workspace.displayTitle(for: target))") {
                        workspace.connectBrowserTab(tab.id, to: target.id)
                    }
                }
            }
            .disabled(!store.canTransferTab(tab.id))
        }
    }
}

struct PCodeBrowserProfileActions: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        let settings = store.settings
        Section("Reopen Page in Profile") {
            ForEach(settings.profiles) { profile in
                Button(profile.name) {
                    workspace.browserProfileID = profile.id
                    workspace.reopenBrowserTab(tab.id, profileID: profile.id)
                }
                .disabled(profile.id == store.profile(for: tab).id || !store.canTransferTab(tab.id))
            }
        }
        Picker("Default for Empty Spaces", selection: $workspace.browserProfileID) {
            Text("Use Default").tag(nil as UUID?)
            ForEach(settings.profiles) { profile in
                Text(profile.name).tag(Optional(profile.id))
            }
        }
        if let project = workspace.browserRegistry.entries.first(where: { $0.id == tab.id })?.projectPath {
            Picker("Default for This Project", selection: Binding(
                get: { settings.defaultProfile(forProject: project).id },
                set: { settings.setDefaultProfile($0, forProject: project) })) {
                ForEach(settings.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
        }
    }
}

/// Compact 28pt horizontal tab strip shown above the web view whenever `tabs.count > 1`.
private struct PCodeBrowserTabStrip: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var settings: PCodeBrowserSettingsStore
    let scopeMode: PCodeBrowserScopeMode

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(store.tabs) { tab in
                    PCodeBrowserTabPill(
                        tab: tab,
                        profile: store.profile(for: tab),
                        isActive: tab.id == store.activeTabID,
                        store: store,
                        scopeMode: scopeMode,
                        select: { store.selectTab(tab.id) },
                        close: { store.closeTab(tab.id) }
                    )
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(height: 28)
        .background(Color.primary.opacity(0.025))
    }
}

/// One compact horizontal tab pill inside `PCodeBrowserTabStrip`.
private struct PCodeBrowserTabPill: View {
    @ObservedObject var tab: PCodeBrowserTab
    let profile: PCodeBrowserProfile
    let isActive: Bool
    let store: PCodeInspectorBrowserStore
    let scopeMode: PCodeBrowserScopeMode
    let select: () -> Void
    let close: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            if !profile.isDefault {
                PCodeBrowserProfileBadge(profile: profile)
            }

            Text(tab.displayTitle)
                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            if isHovered {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Close tab")
            } else if tab.isWaitingForHuman || tab.isPausedByUser {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                    .frame(width: 14, height: 14)
                    .help("Paused / waiting for you")
            } else if tab.isAgentDriving {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .frame(width: 14, height: 14)
                    .help("The agent is using this tab")
            } else if tab.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 14, height: 14)
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 22)
        .frame(minWidth: 56, maxWidth: 160, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isActive ? Color.primary.opacity(0.11) : (isHovered ? Color.primary.opacity(0.05) : .clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { isHovered = $0 }
        .contextMenu {
            let workspace = scopeMode.workspace
            Button("Expand to Full Browser") { workspace.showBrowserTab(tab.id, beside: nil) }
            Button("Pop Out Tab") { workspace.popOutBrowserTab(tab.id) }
            Menu("Profile") {
                PCodeBrowserProfileActions(workspace: workspace, store: store, tab: tab)
            }
            Divider()
            PCodeBrowserConnectionActions(workspace: workspace, store: store, tab: tab)
            Divider()
            Button("Unload Tab") { tab.unload() }
                .disabled(isActive || !store.canTransferTab(tab.id) || !tab.canUnload)
            Button(role: .destructive, action: close) {
                Label("Close Tab", systemImage: "xmark")
            }
        }
        .help(tab.displayedURLString.isEmpty ? tab.displayTitle : tab.displayedURLString)
    }
}

/// Drawer under the page with two panes. Console: the tab's captured console output, uncaught
/// errors, and failed fetch/XHR requests. Network: the local dev request log the agent reads.
/// Both newest at the bottom; text is selectable and Copy grabs what's shown.
private struct PCodeBrowserConsoleDrawer: View {
    @ObservedObject var tab: PCodeBrowserTab
    @Binding var errorsOnly: Bool
    let close: () -> Void
    @State private var isHovering = false

    fileprivate static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var entries: [PCodeBrowserConsoleEntry] {
        errorsOnly ? tab.consoleEntries.filter(\.isError) : tab.consoleEntries
    }

    var body: some View {
        let shown = entries
        VStack(spacing: 0) {
            header(shown)
            Divider()
            if tab.drawerShowsNetwork {
                // Keyed by tab: entry ids are per-tab sequence numbers, so expand state mustn't carry over.
                PCodeBrowserNetworkPane(entries: tab.networkEntries)
                    .id(tab.id)
            } else if shown.isEmpty {
                Text(errorsOnly ? "No errors" : "No console messages")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list(shown)
            }
        }
        .frame(height: 180)
    }

    private func paneButton(_ title: String, network: Bool) -> some View {
        let selected = tab.drawerShowsNetwork == network
        return Button(title) { tab.drawerShowsNetwork = network }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .lineLimit(1)
            .help(network ? "Fetch/XHR requests from local dev pages" : "Console messages and errors")
    }

    private func header(_ shown: [PCodeBrowserConsoleEntry]) -> some View {
        let errorCount = tab.errorCount
        let network = tab.networkEntries
        return HStack(spacing: 8) {
            paneButton("Console", network: false)
            paneButton(network.isEmpty ? "Network" : "Network (\(network.count))", network: true)
            if tab.drawerShowsNetwork {
                Spacer(minLength: 0)
                headerButton("Copy", help: "Copy shown requests") {
                    Self.copy(network.map(\.copyText).joined(separator: "\n"))
                }
                .disabled(network.isEmpty)
                // One buffer backs both this view and the agent's `network` action.
                headerButton("Clear", help: "Clear requests (the agent's view too)") {
                    tab.activity.clearNetwork()
                }
                .disabled(network.isEmpty)
            } else {
                Picker("", selection: $errorsOnly) {
                    Text("All").tag(false)
                    Text(errorCount > 0 ? "Errors (\(errorCount))" : "Errors").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .fixedSize()
                Spacer(minLength: 0)
                headerButton("Copy", help: "Copy shown messages") {
                    Self.copy(shown.map(Self.line).joined(separator: "\n"))
                }
                .disabled(shown.isEmpty)
                // One buffer backs both this view and the agent's `browser_console_logs`.
                headerButton("Clear", help: "Clear console (the agent's view too)") { tab.clearConsole() }
                    .disabled(tab.consoleEntries.isEmpty)
            }
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Hide drawer")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func headerButton(_ title: String, help: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .help(help)
    }

    /// Follows new messages, except while the pointer is over the list so the user can scroll
    /// back and read without being yanked to the bottom.
    private func list(_ shown: [PCodeBrowserConsoleEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(shown) { entry in
                        row(entry)
                            .id(entry.id)
                    }
                }
                .textSelection(.enabled)
            }
            .onHover { isHovering = $0 }
            .onAppear {
                // A lazy stack may not be laid out yet on appear.
                DispatchQueue.main.async { scrollToEnd(proxy, shown.last?.id) }
            }
            .onChange(of: shown.last?.id) { last in
                if !isHovering { scrollToEnd(proxy, last) }
            }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, _ last: UUID?) {
        if let last {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }

    private func row(_ entry: PCodeBrowserConsoleEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: Self.icon(entry.level))
                .font(.system(size: 9.5))
                .foregroundStyle(Self.color(entry.level))
                .frame(width: 12)
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .foregroundStyle(.tertiary)
            Text(entry.uiMessage)
                .foregroundStyle(entry.isError ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(Self.color(entry.level).opacity(entry.isError || entry.level == "warn" ? 0.07 : 0))
    }

    private static func icon(_ level: String) -> String {
        switch level {
        case "error": return "xmark.octagon.fill"
        case "network": return "wifi.exclamationmark"
        case "warn": return "exclamationmark.triangle.fill"
        case "info": return "info.circle"
        default: return "chevron.right"
        }
    }

    private static func color(_ level: String) -> Color {
        switch level {
        case "error", "network": return .red
        case "warn": return .orange
        case "info": return .blue
        default: return .secondary
        }
    }

    private static func line(_ entry: PCodeBrowserConsoleEntry) -> String {
        "\(timeFormatter.string(from: entry.timestamp)) [\(entry.level)] \(entry.uiMessage)"
    }
}

/// The drawer's Network pane: local dev fetch/XHR requests, newest at the bottom. Clicking a
/// row expands its redacted query, headers and body excerpt.
private struct PCodeBrowserNetworkPane: View {
    let entries: [PCodeBrowserNetworkEntry]
    @State private var expanded: Set<Int> = []
    @State private var isHovering = false

    var body: some View {
        if entries.isEmpty {
            VStack(spacing: 3) {
                Text("No requests")
                    .foregroundStyle(.secondary)
                Text("Records fetch/XHR requests made by local dev pages (localhost) only.")
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 11))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            list
        }
    }

    /// Follows new requests unless the pointer is over the list (as the Console does).
    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        row(entry)
                            .id(entry.id)
                    }
                }
            }
            .onHover { isHovering = $0 }
            .onAppear {
                DispatchQueue.main.async { scrollToEnd(proxy, entries.last?.id) }
            }
            .onChange(of: entries.last?.id) { last in
                if !isHovering { scrollToEnd(proxy, last) }
            }
            .onChange(of: entries.map(\.id)) { ids in
                expanded.formIntersection(ids)
            }
        }
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, _ last: Int?) {
        if let last { proxy.scrollTo(last, anchor: .bottom) }
    }

    private func row(_ entry: PCodeBrowserNetworkEntry) -> some View {
        let isExpanded = expanded.contains(entry.id)
        let tint: AnyShapeStyle = entry.failed ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary)
        return VStack(alignment: .leading, spacing: 3) {
            Button {
                if isExpanded { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(PCodeBrowserConsoleDrawer.timeFormatter.string(from: entry.date))
                        .foregroundStyle(.tertiary)
                    Text(entry.method)
                        .frame(width: 52, alignment: .leading)
                    Text(entry.statusLabel)
                        .foregroundStyle(tint)
                        .frame(width: 52, alignment: .leading)
                    Text(entry.path + (entry.redirected ? " (redirected)" : ""))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.kind)
                        .foregroundStyle(.secondary)
                    Text("\(entry.elapsedMs)ms")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 52, alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(entry.hint.map { "\(entry.path) — \($0)" } ?? entry.path)

            if isExpanded { detail(entry) }
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(Color.red.opacity(entry.failed ? 0.07 : 0))
    }

    private func detail(_ entry: PCodeBrowserNetworkEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            section("path", entry.pathWithoutQuery)
            if !entry.queryItems.isEmpty {
                section("query", entry.queryItems.joined(separator: "\n"))
            }
            if let hint = entry.hint { section("hint", hint) }
            if let text = entry.detailText {
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("No headers or body kept for this request.")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 10.5, design: .monospaced))
        // Selection only here: on the summary row it would swallow the expand click.
        .textSelection(.enabled)
        .padding(.leading, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ label: String, _ value: String) -> some View {
        // Matches `detailText`'s `label:` + two-space-indented lines.
        Text(label + ":\n" + value.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n"))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A non-Default profile's mark on a tab pill: its initial on a color fixed by the profile id.
struct PCodeBrowserProfileBadge: View {
    let profile: PCodeBrowserProfile

    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .brown]

    static func color(for id: UUID) -> Color { palette[colorIndex(for: id)] }

    /// Same id, same color, on every launch (unlike `hashValue`, which is seeded per process).
    static func colorIndex(for id: UUID) -> Int {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        return bytes.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFF } % palette.count
    }

    var body: some View {
        Text(profile.name.first.map { String($0).uppercased() } ?? "?")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 14, height: 14)
            .background(Circle().fill(Self.color(for: profile.id)))
            .help(profile.allowAgent ? "\(profile.name) profile" : "\(profile.name) profile (agent control off)")
    }
}

/// Hosts the active tab's persistent `WKWebView` without recreating it on SwiftUI view updates.
private struct PCodeBrowserWebViewContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        // Same guard as `updateNSView`: never pull the view out of element fullscreen.
        if webView.fullscreenState == .notInFullscreen {
            attach(webView, to: container)
        }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        // In element fullscreen WebKit moves the view into its own window and leaves a
        // placeholder here; re-attaching would yank it out (and drop the placeholder WebKit
        // restores it to on exit).
        if webView.superview !== container, webView.fullscreenState == .notInFullscreen {
            attach(webView, to: container)
        }
    }

    private func attach(_ webView: WKWebView, to container: NSView) {
        // Switching tabs swaps which WebView the container shows; the old one stays alive on its tab.
        for subview in container.subviews where subview !== webView {
            subview.removeFromSuperview()
        }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.needsLayout = true
        webView.needsLayout = true
        webView.needsDisplay = true
    }
}

/// The logins Fill can use for the page, on the shared floating card.
struct PCodeBrowserCredentialPicker: View {
    @ObservedObject var store: PCodeInspectorBrowserStore

    @State private var focused: Int?
    @Namespace private var highlightNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let choices = store.credentialChoices
        VStack(alignment: .leading, spacing: 8) {
            PCodeCardHeader(
                icon: "key.fill",
                title: choices.first.map { "Fill from \($0.provider.displayName)" } ?? "Choose a login")
            Text(verbatim: store.credentialChoicesLabel)
                .cardFont(.body, weight: .medium)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
            if let confirmation = store.credentialConfirmation {
                // Choosing a login below is the confirmation.
                Label(confirmation, systemImage: "exclamationmark.shield")
                    .cardFont(.detail, weight: .medium)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            PCodeCardDivider()
            let rows = accountRows(choices)
            if choices.count > 5 {
                ScrollViewReader { scroll in
                    ScrollView { rows }
                        .frame(height: 240)
                        .onChange(of: focused) { _, index in
                            if let index { scroll.scrollTo(index) }
                        }
                }
            } else {
                rows
            }
            PCodeCardDivider()
            HStack {
                Text("Selection expires after 1 minute")
                    .cardFont(.detail)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { store.dismissCredentialChoices() }
                    .controlSize(.small)
            }
        }
        .padding(PCodeFloatingCard.padding)
        .frame(width: 320)
        .cardMenuKeyboard(
            count: choices.count,
            focused: $focused,
            onAccept: { index in
                guard choices.indices.contains(index) else { return }
                store.chooseCredential(choices[index])
            })
    }

    private func accountRows(_ choices: [PCodeCredentialItem]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, item in
                Button {
                    store.chooseCredential(item)
                } label: {
                    PCodeCardRow(highlighted: focused == index, namespace: highlightNamespace) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .cardFont(.body, weight: .medium)
                                .lineLimit(1)
                            Text(item.username.isEmpty
                                ? item.provider.displayName
                                : "\(item.username) · \(item.provider.displayName)")
                                .cardFont(.detail)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let note = store.credentialChoiceNotes[item.id] {
                                Text(note)
                                    .cardFont(.detail)
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
                .id(index)
                .onHover { inside in
                    if inside { focused = index } else if focused == index { focused = nil }
                }
            }
        }
        .animation(PCodeMotion.selectionGlide(reduceMotion: reduceMotion), value: focused)
    }
}
