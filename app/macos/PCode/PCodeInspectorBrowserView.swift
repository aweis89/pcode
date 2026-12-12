import AppKit
import SwiftUI
import WebKit

/// Unified embedded browser surface: toolbar with an interactive Agent status pill,
/// an auto-hiding 28pt horizontal tab strip (hidden when only 1 tab is open), per-tab
/// human-handoff banner, WebView, and console drawer.
struct PCodeInspectorBrowserView<TrailingControls: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    var agentEnabled: Bool
    var canToggleAgent: Bool
    var onSetAgentEnabled: ((Bool) -> Void)?
    var scopeMode: PCodeBrowserScopeMode?
    let trailingControls: () -> TrailingControls

    init(
        store: PCodeInspectorBrowserStore,
        agentEnabled: Bool = false,
        canToggleAgent: Bool = false,
        onSetAgentEnabled: ((Bool) -> Void)? = nil,
        scopeMode: PCodeBrowserScopeMode? = nil,
        @ViewBuilder trailingControls: @escaping () -> TrailingControls
    ) {
        self.store = store
        self.agentEnabled = agentEnabled
        self.canToggleAgent = canToggleAgent
        self.onSetAgentEnabled = onSetAgentEnabled
        self.scopeMode = scopeMode
        self.trailingControls = trailingControls
    }

    var body: some View {
        PCodeBrowserPageView(
            store: store,
            tab: store.activeTab,
            settings: store.settings,
            agentEnabled: agentEnabled,
            canToggleAgent: canToggleAgent,
            onSetAgentEnabled: onSetAgentEnabled,
            scopeMode: scopeMode,
            trailingControls: trailingControls
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension PCodeInspectorBrowserView where TrailingControls == EmptyView {
    init(
        store: PCodeInspectorBrowserStore,
        agentEnabled: Bool = false,
        canToggleAgent: Bool = false,
        onSetAgentEnabled: ((Bool) -> Void)? = nil,
        scopeMode: PCodeBrowserScopeMode? = nil
    ) {
        self.init(
            store: store,
            agentEnabled: agentEnabled,
            canToggleAgent: canToggleAgent,
            onSetAgentEnabled: onSetAgentEnabled,
            scopeMode: scopeMode,
            trailingControls: { EmptyView() }
        )
    }
}

/// Toolbar, auto-hiding horizontal tab strip, per-tab handoff banner, page, and console footer.
private struct PCodeBrowserPageView<TrailingControls: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore
    var agentEnabled: Bool
    var canToggleAgent: Bool
    var onSetAgentEnabled: ((Bool) -> Void)?
    var scopeMode: PCodeBrowserScopeMode?
    let trailingControls: () -> TrailingControls
    @AppStorage("PCodeBrowserConsoleOpen") private var consoleOpen = false
    @State private var consoleErrorsOnly = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar

            Divider()

            if store.tabs.count > 1 {
                PCodeBrowserTabStrip(store: store, settings: settings, scopeMode: scopeMode)
                Divider()
            }

            if tab.isWaitingForHuman || tab.isPausedByUser {
                humanHandoffBanner
                Divider()
            } else if !store.supportsAgent, let status = store.fillStatus {
                fillStatusBanner(status)
                Divider()
            }

            ZStack {
                PCodeBrowserWebViewContainer(webView: tab.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if tab.currentURLString.isEmpty && !tab.isLoading {
                    emptyStateOverlay
                }

                PCodeBrowserAgentOverlayView(control: tab.agentControl, mark: tab.agentMark)
            }

            if consoleOpen {
                Divider()
                PCodeBrowserConsoleDrawer(
                    tab: tab,
                    errorsOnly: $consoleErrorsOnly,
                    close: { consoleOpen = false }
                )
            } else if tab.errorCount > 0 {
                Divider()
                consoleFooter
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button(action: tab.goBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!tab.canGoBack)
            .help("Back")

            Button(action: tab.goForward) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(!tab.canGoForward)
            .help("Forward")

            Button(action: tab.reloadOrStop) {
                Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(tab.isLoading ? "Stop loading" : "Reload")

            // One AppKit field (no separate placeholder view drawn over it); its suggestions
            // float in a child window above the page.
            PCodeBrowserAddressField(tab: tab)
                .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )

            // When only one tab is open the horizontal tab bar is hidden, so keep New Tab
            // (and profile selection) one click away in the toolbar.
            if store.tabs.count == 1 {
                PCodeBrowserNewTabControl(store: store, settings: settings, compact: true)
            }

            if case .session(let onDetachTab, let onDetachAll, let onPopOutToWindow) = scopeMode {
                sessionDetachMenu(
                    onDetachTab: onDetachTab,
                    onDetachAll: onDetachAll,
                    onPopOutToWindow: onPopOutToWindow
                )
            }

            Button {
                tab.openInDefaultBrowser()
            } label: {
                Image(systemName: "safari")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(tab.defaultBrowserURL == nil)
            .help("Open in default browser")
            .accessibilityLabel("Open in default browser")

            Button {
                // The toolbar opens the full console; the error footer opens it filtered.
                if !consoleOpen { consoleErrorsOnly = false }
                consoleOpen.toggle()
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tab.errorCount > 0 ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary))
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(consoleOpen ? 0.1 : 0))
                    )
            }
            .buttonStyle(.plain)
            .help(consoleOpen ? "Hide console" : "Show console")
            .accessibilityLabel(consoleOpen ? "Hide console" : "Show console")

            if !store.credentialProviders.isEmpty {
                fillButton
            }

            if case .global(let sessions, let onAttachTab, let onAttachAll) = scopeMode {
                globalAttachMenu(
                    sessions: sessions,
                    onAttachTab: onAttachTab,
                    onAttachAll: onAttachAll
                )
                .layoutPriority(1)
            } else {
                PCodeBrowserAgentPill(
                    store: store,
                    tab: tab,
                    agentEnabled: agentEnabled,
                    canToggleAgent: canToggleAgent,
                    onSetAgentEnabled: onSetAgentEnabled
                )
                .layoutPriority(1)
            }

            trailingControls()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func sessionDetachMenu(
        onDetachTab: @escaping (UUID) -> Void,
        onDetachAll: @escaping () -> Void,
        onPopOutToWindow: @escaping () -> Void
    ) -> some View {
        let canMoveCurrent = store.canTransferTab(tab.id)
        let canMoveAll = store.canTransferAllTabs()
        let tabCount = store.tabs.count
        Menu {
            if tabCount == 1 {
                Button {
                    onDetachTab(tab.id)
                } label: {
                    Label("Detach to Global", systemImage: "globe")
                }
                .disabled(!canMoveCurrent)

                Button {
                    onPopOutToWindow()
                } label: {
                    Label("Pop Out to Window", systemImage: "macwindow")
                }
                .disabled(!canMoveAll)
            } else {
                Button {
                    onDetachTab(tab.id)
                } label: {
                    Label("Detach Current Tab to Global", systemImage: "globe")
                }
                .disabled(!canMoveCurrent)

                Button {
                    onDetachAll()
                } label: {
                    Label("Detach All \(tabCount) Tabs to Global", systemImage: "globe")
                }
                .disabled(!canMoveAll)

                Divider()

                Button {
                    onPopOutToWindow()
                } label: {
                    Label("Pop Out All \(tabCount) Tabs to Window", systemImage: "macwindow")
                }
                .disabled(!canMoveAll)
            }
        } label: {
            Image(systemName: "arrow.up.forward.square")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!canMoveCurrent && !canMoveAll)
        .help("Detach browser to Global or pop out into a window")
        .accessibilityLabel("Detach to Global")
    }

    @ViewBuilder
    private func globalAttachMenu(
        sessions: [PCodeBrowserSessionTarget],
        onAttachTab: @escaping (UUID, UUID) -> Void,
        onAttachAll: @escaping (UUID) -> Void
    ) -> some View {
        let tabCount = store.tabs.count
        Menu {
            if sessions.count == 1, let target = sessions.first {
                if tabCount == 1 {
                    Button("Attach to \(target.label)") {
                        onAttachTab(tab.id, target.id)
                    }
                } else {
                    Button("Attach Current Tab to \(target.label)") {
                        onAttachTab(tab.id, target.id)
                    }
                    Button("Attach All \(tabCount) Tabs to \(target.label)") {
                        onAttachAll(target.id)
                    }
                }
            } else if tabCount == 1 {
                Section("Attach to Session") {
                    ForEach(sessions) { target in
                        Button(target.label) {
                            onAttachTab(tab.id, target.id)
                        }
                    }
                }
            } else {
                Section("Attach Current Tab To") {
                    ForEach(sessions) { target in
                        Button(target.label) {
                            onAttachTab(tab.id, target.id)
                        }
                    }
                }
                Section("Attach All \(tabCount) Tabs To") {
                    ForEach(sessions) { target in
                        Button(target.label) {
                            onAttachAll(target.id)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.left.circle")
                    .font(.system(size: 10.5, weight: .medium))
                ViewThatFits(in: .horizontal) {
                    Text("Attach")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                    EmptyView()
                }
            }
            .foregroundStyle(sessions.isEmpty ? Color.secondary : Color.primary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
        .disabled(sessions.isEmpty)
        .help(
            sessions.isEmpty
                ? "Open a session to attach this browser"
                : "Attach this browser to a session"
        )
        .accessibilityLabel("Attach to Session")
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

            HStack(spacing: 8) {
                if tab.pageHasLoginForm && !store.credentialProviders.isEmpty {
                    Button { store.beginFill() } label: { Label(fillLabel, systemImage: "key.fill") }
                        .buttonStyle(.bordered)
                        .disabled(store.isFetchingCredentials)
                }
                Spacer(minLength: 0)
                Button("Cancel") { store.cancelHumanHandoff(tabID: tab.id) }
                    .buttonStyle(.bordered)
                Button(tab.handoff?.kind == .approval ? "Approve & Resume" : "Resume Agent") {
                    store.resumeAgent(tabID: tab.id)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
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

    private var fillLabel: String {
        store.credentialProviders.count == 1
            ? "Fill from \(store.credentialProviders[0].displayName)"
            : "Fill"
    }

    private var fillButton: some View {
        Button {
            store.beginFill()
        } label: {
            Group {
                if store.isFetchingCredentials {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "key.fill")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .disabled(!store.canFill)
        .help(
            store.supportsAgent
                ? fillLabel + " (pauses the agent on this tab; it never sees the filled values)"
                : fillLabel
        )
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

    private var isGlobalMode: Bool {
        if case .global = scopeMode { return true }
        return false
    }

    private var emptyStateOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "globe")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text(isGlobalMode ? "Global Browser" : "Embedded Browser")
                .font(.system(size: 13, weight: .semibold))
            Text(
                isGlobalMode
                    ? "Enter a URL above to browse independently, or click Attach to move this browser into a session."
                    : (agentEnabled
                        ? "Enter a URL above or ask the agent to open a page."
                        : "Enter a URL above or turn Agent on to let the session drive this browser.")
            )
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 280)
        }
        .padding(20)
        .allowsHitTesting(false)
    }

    /// Collapsed summary while the console is hidden; clicking it opens the console on errors.
    private var consoleFooter: some View {
        HStack(spacing: 8) {
            Button {
                consoleErrorsOnly = true
                consoleOpen = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                    Text("\(tab.errorCount) console / network \(tab.errorCount == 1 ? "error" : "errors")")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show console")
            Button("Clear") {
                tab.clearConsole()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

/// Interactive Agent status pill in the browser toolbar:
/// `Off` -> `Ready` -> `Driving` -> `Paused`.
private struct PCodeBrowserAgentPill: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    var agentEnabled: Bool
    var canToggleAgent: Bool
    var onSetAgentEnabled: ((Bool) -> Void)?

    private enum Status {
        case paused
        case driving
        case ready
        case off
    }

    private var status: Status {
        if tab.isWaitingForHuman || tab.isPausedByUser { return .paused }
        if tab.isAgentDriving { return .driving }
        if agentEnabled { return .ready }
        return .off
    }

    var body: some View {
        switch status {
        case .paused:
            Button {
                store.resumeAgent(tabID: tab.id)
            } label: {
                pillLabel(
                    dotColor: .orange,
                    fullText: "Paused",
                    compactIcon: "play.fill",
                    foreground: .orange,
                    background: Color.orange.opacity(0.16)
                )
            }
            .buttonStyle(.plain)
            .disabled(tab.handoff?.kind == .approval)
            .help(tab.handoff?.kind == .approval ? "Review the request below to approve or cancel." : "Agent paused on this tab. Click to resume.")

        case .driving:
            Button {
                store.takeControl(tabID: tab.id)
            } label: {
                pillLabel(
                    dotColor: .accentColor,
                    fullText: "Driving",
                    compactIcon: "pause.fill",
                    foreground: .accentColor,
                    background: Color.accentColor.opacity(0.16)
                )
            }
            .buttonStyle(.plain)
            .help("Agent is driving this tab. Click to pause.")

        case .ready:
            Menu {
                Button {
                    store.takeControl(tabID: tab.id)
                } label: {
                    Label("Pause on This Tab", systemImage: "hand.raised")
                }

                if canToggleAgent, let onSetAgentEnabled {
                    Divider()
                    Button {
                        onSetAgentEnabled(false)
                    } label: {
                        Label("Turn Off Agent Control", systemImage: "power")
                    }
                }
            } label: {
                pillLabel(
                    dotColor: .green,
                    fullText: "Ready",
                    compactIcon: "sparkles",
                    foreground: .primary,
                    background: Color.accentColor.opacity(0.12)
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Agent browser control is on (/browser pane). Click to pause or turn off.")

        case .off:
            Button {
                onSetAgentEnabled?(true)
            } label: {
                pillLabel(
                    dotColor: .secondary.opacity(0.5),
                    fullText: "Agent Off",
                    compactIcon: "sparkles",
                    foreground: .secondary,
                    background: Color.primary.opacity(0.06)
                )
            }
            .buttonStyle(.plain)
            .disabled(!canToggleAgent || onSetAgentEnabled == nil)
            .help(
                canToggleAgent
                    ? "Enable agent browser control (/browser pane)"
                    : "Open a session to enable agent browser control"
            )
        }
    }

    private func pillLabel(
        dotColor: Color,
        fullText: String,
        compactIcon: String,
        foreground: Color,
        background: Color
    ) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            ViewThatFits(in: .horizontal) {
                Text(fullText)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: compactIcon)
                    .font(.system(size: 10, weight: .medium))
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(background)
        )
    }
}

/// Compact 28pt horizontal tab strip shown above the web view whenever `tabs.count > 1`.
private struct PCodeBrowserTabStrip: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var settings: PCodeBrowserSettingsStore
    var scopeMode: PCodeBrowserScopeMode?

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(store.tabs) { tab in
                        PCodeBrowserTabPill(
                            tab: tab,
                            profile: store.profile(for: tab),
                            isActive: tab.id == store.activeTabID,
                            canTransfer: store.canTransferTab(tab.id),
                            scopeMode: scopeMode,
                            select: { store.selectTab(tab.id) },
                            close: { store.closeTab(tab.id) }
                        )
                    }
                }
                .padding(.horizontal, 6)
            }

            Divider()
                .frame(height: 16)

            PCodeBrowserNewTabControl(store: store, settings: settings, compact: false)
                .padding(.horizontal, 4)
        }
        .frame(height: 28)
        .background(Color.primary.opacity(0.025))
    }
}

/// `+` button (plus optional profile chooser when multiple profiles exist) shared between
/// the toolbar (when 1 tab is open) and the 28pt horizontal tab strip (when >1 tab is open).
private struct PCodeBrowserNewTabControl: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var settings: PCodeBrowserSettingsStore
    var compact: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button {
                store.newTab()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New tab in \(store.profileForNewTab().name)")

            if settings.profiles.count > 1 {
                profileMenu
            }
        }
    }

    private var profileMenu: some View {
        let current = store.profileForNewTab()
        return Menu {
            Section("New Tab In") {
                ForEach(settings.profiles) { profile in
                    Button(profile.name) {
                        store.newTab(profileID: profile.id)
                    }
                }
            }
            if let project = store.projectPath {
                Section("Default for This Project") {
                    ForEach(settings.profiles) { profile in
                        Toggle(
                            "Use \(profile.name) by default for this project",
                            isOn: Binding(
                                get: { profile.id == current.id },
                                set: { on in if on { settings.setDefaultProfile(profile.id, forProject: project) } }
                            )
                        )
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: compact ? 12 : 14, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("New tab in another profile, or this project's default profile")
    }
}

/// One compact horizontal tab pill inside `PCodeBrowserTabStrip`.
private struct PCodeBrowserTabPill: View {
    @ObservedObject var tab: PCodeBrowserTab
    let profile: PCodeBrowserProfile
    let isActive: Bool
    let canTransfer: Bool
    let scopeMode: PCodeBrowserScopeMode?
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
            switch scopeMode {
            case .session(let onDetachTab, _, _):
                Button {
                    onDetachTab(tab.id)
                } label: {
                    Label("Detach Tab to Global", systemImage: "arrow.up.forward.square")
                }
                .disabled(!canTransfer)
                Divider()
            case .global(let sessions, let onAttachTab, _):
                if sessions.count == 1, let target = sessions.first {
                    Button {
                        onAttachTab(tab.id, target.id)
                    } label: {
                        Label("Attach Tab to \(target.label)", systemImage: "arrow.down.left.circle")
                    }
                    Divider()
                } else if sessions.count > 1 {
                    Menu("Attach Tab To") {
                        ForEach(sessions) { target in
                            Button(target.label) {
                                onAttachTab(tab.id, target.id)
                            }
                        }
                    }
                    Divider()
                }
            case nil:
                EmptyView()
            }
            Button(role: .destructive, action: close) {
                Label("Close Tab", systemImage: "xmark")
            }
        }
        .help(tab.currentURLString.isEmpty ? tab.displayTitle : tab.currentURLString)
    }
}

/// Console drawer under the page: the tab's captured console output, uncaught errors, and
/// failed fetch/XHR requests, newest at the bottom. Text is selectable; Copy grabs what's shown.
private struct PCodeBrowserConsoleDrawer: View {
    @ObservedObject var tab: PCodeBrowserTab
    @Binding var errorsOnly: Bool
    let close: () -> Void
    @State private var isHovering = false

    private static let timeFormatter: DateFormatter = {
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
            if shown.isEmpty {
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

    private func header(_ shown: [PCodeBrowserConsoleEntry]) -> some View {
        let errorCount = tab.errorCount
        return HStack(spacing: 8) {
            Text("Console")
                .font(.system(size: 11, weight: .semibold))
            Picker("", selection: $errorsOnly) {
                Text("All").tag(false)
                Text(errorCount > 0 ? "Errors (\(errorCount))" : "Errors").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.mini)
            .fixedSize()
            Spacer()
            headerButton("Copy", help: "Copy shown messages") {
                let text = shown.map(Self.line).joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            .disabled(shown.isEmpty)
            // One buffer backs both this view and the agent's `browser_console_logs`.
            headerButton("Clear", help: "Clear console (the agent's view too)") { tab.clearConsole() }
                .disabled(tab.consoleEntries.isEmpty)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Hide console")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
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
            Text(entry.message)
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
        "\(timeFormatter.string(from: entry.timestamp)) [\(entry.level)] \(entry.message)"
    }
}

/// A non-Default profile's mark on a tab pill: its initial on a color fixed by the profile id.
struct PCodeBrowserProfileBadge: View {
    let profile: PCodeBrowserProfile

    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .brown]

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
            .background(Circle().fill(Self.palette[Self.colorIndex(for: profile.id)]))
            .help(profile.allowAgent ? "\(profile.name) profile" : "\(profile.name) profile (agent control off)")
    }
}

/// Hosts the active tab's persistent `WKWebView` without recreating it on SwiftUI view updates.
private struct PCodeBrowserWebViewContainer: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attach(webView, to: container)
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
private struct PCodeBrowserCredentialPicker: View {
    @ObservedObject var store: PCodeInspectorBrowserStore

    @State private var focused: Int?
    @Namespace private var highlightNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let choices = store.credentialChoices
        VStack(alignment: .leading, spacing: 8) {
            PCodeCardHeader(
                icon: "key.fill",
                title: store.credentialChoicesLabel.isEmpty
                    ? "Choose a login" : "Choose a login for \(store.credentialChoicesLabel)")
            if let confirmation = store.credentialConfirmation {
                // Choosing a login below is the confirmation.
                Label(confirmation, systemImage: "exclamationmark.shield")
                    .cardFont(.detail, weight: .medium)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            PCodeCardDivider()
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
                    .onHover { inside in
                        if inside { focused = index } else if focused == index { focused = nil }
                    }
                }
            }
            .animation(PCodeMotion.selectionGlide(reduceMotion: reduceMotion), value: focused)
        }
        .padding(PCodeFloatingCard.padding)
        .frame(width: 280)
        .cardMenuKeyboard(
            count: choices.count,
            focused: $focused,
            onAccept: { index in
                guard choices.indices.contains(index) else { return }
                store.chooseCredential(choices[index])
            })
    }
}
