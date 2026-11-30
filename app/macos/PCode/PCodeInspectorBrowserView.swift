import AppKit
import SwiftUI
import WebKit

/// Side-pane embedded browser for the Session Inspector: a vertical tab sidebar plus the
/// active tab's toolbar, banner, and page.
struct PCodeInspectorBrowserView<TrailingControls: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @AppStorage("PCodeBrowserTabSidebarCollapsed") private var sidebarCollapsed = false
    let trailingControls: () -> TrailingControls

    init(
        store: PCodeInspectorBrowserStore,
        @ViewBuilder trailingControls: @escaping () -> TrailingControls
    ) {
        self.store = store
        self.trailingControls = trailingControls
    }

    var body: some View {
        HStack(spacing: 0) {
            if !sidebarCollapsed {
                PCodeBrowserTabSidebar(store: store, settings: store.settings)
                Divider()
            }
            PCodeBrowserPageView(
                store: store,
                tab: store.activeTab,
                sidebarCollapsed: $sidebarCollapsed,
                trailingControls: trailingControls
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension PCodeInspectorBrowserView where TrailingControls == EmptyView {
    init(store: PCodeInspectorBrowserStore) {
        self.init(store: store, trailingControls: { EmptyView() })
    }
}

/// Toolbar, handoff banner, page, and console footer for the active tab.
private struct PCodeBrowserPageView<TrailingControls: View>: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @Binding var sidebarCollapsed: Bool
    let trailingControls: () -> TrailingControls
    @AppStorage("PCodeBrowserConsoleOpen") private var consoleOpen = false
    @State private var consoleErrorsOnly = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar

            Divider()

            if store.isWaitingForHuman || store.isPausedByUser {
                humanHandoffBanner
                Divider()
            }

            ZStack {
                PCodeBrowserWebViewContainer(webView: tab.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if tab.currentURLString.isEmpty && !tab.isLoading {
                    emptyStateOverlay
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 0)
                    .stroke(borderColor, lineWidth: borderWidth)
                    .allowsHitTesting(false)
            )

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

    private var borderColor: Color {
        if store.isWaitingForHuman || store.isPausedByUser {
            return .orange.opacity(0.85)
        }
        if store.isAgentDriving {
            return .accentColor.opacity(0.8)
        }
        return .clear
    }

    private var borderWidth: CGFloat {
        (store.isWaitingForHuman || store.isPausedByUser || store.isAgentDriving) ? 2 : 0
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button {
                sidebarCollapsed.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(sidebarCollapsed ? "Show tabs" : "Hide tabs")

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
                .layoutPriority(1)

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

            trailingControls()

            if !store.credentialProviders.isEmpty {
                fillButton
            }

            if store.isWaitingForHuman || store.isPausedByUser {
                Button("Resume Agent") {
                    store.resumeAgent()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(.orange)
            } else {
                Button {
                    store.takeControl()
                } label: {
                    HStack(spacing: 4) {
                        if store.isAgentDriving {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                        }
                        // Narrow panes (tab sidebar showing) fall back to an icon.
                        ViewThatFits(in: .horizontal) {
                            Text(store.isAgentDriving ? "Pause" : "Take Control")
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .fixedSize()
                            Image(systemName: store.isAgentDriving ? "pause.fill" : "hand.raised")
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .help("Pause agent browser actions while you interact with the page")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var humanHandoffBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 12))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(store.humanHandoffReason ?? "Agent paused. Interact with the page, then click Resume Agent.")
                    .font(.system(size: 11.5))
                    .lineLimit(2)
                if let status = store.fillStatus {
                    Text(status)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if tab.pageHasLoginForm && !store.credentialProviders.isEmpty {
                Button {
                    store.beginFill()
                } label: {
                    Label(fillLabel, systemImage: "key.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.isFetchingCredentials)
            }

            Button("Resume Agent") {
                store.resumeAgent()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.orange)

            Button("Cancel") {
                store.cancelHumanHandoff()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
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
        .contextMenu {
            if store.credentialProviders.contains(.bitwarden) {
                Button("Forget Bitwarden Touch ID Unlock") {
                    store.forgetBitwardenTouchID()
                }
            }
        }
        .help(fillLabel + " (pauses the agent; it never sees the filled values)")
        .popover(
            isPresented: Binding(
                get: { !store.credentialChoices.isEmpty },
                set: { if !$0 { store.dismissCredentialChoices() } }
            ),
            arrowEdge: .bottom
        ) {
            credentialPicker
        }
    }

    private var credentialPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(store.credentialChoicesLabel.isEmpty ? "Choose a login" : "Choose a login for \(store.credentialChoicesLabel)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
            if let confirmation = store.credentialConfirmation {
                // Choosing a login below is the confirmation.
                Label(confirmation, systemImage: "exclamationmark.shield")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
            }
            ForEach(store.credentialChoices) { item in
                Button {
                    store.chooseCredential(item)
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Text(item.username.isEmpty
                            ? item.provider.displayName
                            : "\(item.username) · \(item.provider.displayName)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let note = store.credentialChoiceNotes[item.id] {
                            Text(note)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(width: 260)
    }

    private var emptyStateOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "globe")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text("Embedded Browser")
                .font(.system(size: 13, weight: .semibold))
            Text("Enter a URL above or run `/browser pane` so the agent can drive this pane.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 260)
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

/// Vertical tab list: title + host per row, close on hover, "+" for a new tab, and a dot on
/// the tab the agent is driving. Tabs are mouse-driven; no ⌘T / ⌘W (those are the terminal's).
private struct PCodeBrowserTabSidebar: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    /// Observed so renamed profiles and a changed project default redraw at once.
    @ObservedObject var settings: PCodeBrowserSettingsStore

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 2) {
                    ForEach(store.tabs) { tab in
                        PCodeBrowserTabRow(
                            tab: tab,
                            profile: store.profile(for: tab),
                            isActive: tab.id == store.activeTabID,
                            select: { store.selectTab(tab.id) },
                            close: { store.closeTab(tab.id) }
                        )
                    }
                }
                .padding(6)
            }

            Divider()

            HStack(spacing: 0) {
                Button {
                    store.newTab()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("New Tab")
                            .font(.system(size: 11))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.leading, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open a new tab in \(store.profileForNewTab().name)")

                if settings.profiles.count > 1 {
                    profileMenu
                }
            }
        }
        .frame(width: 124)
        .background(Color.primary.opacity(0.025))
    }

    /// New Tab in a chosen profile, and the project's default profile for new tabs.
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
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 8)
        .help("New tab in another profile, or this project's default profile")
    }
}

/// A non-Default profile's mark on a tab row: its initial on a color fixed by the profile id.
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

private struct PCodeBrowserTabRow: View {
    @ObservedObject var tab: PCodeBrowserTab
    let profile: PCodeBrowserProfile
    let isActive: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 5) {
            if !profile.isDefault {
                PCodeBrowserProfileBadge(profile: profile)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.displayTitle)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !tab.displayHost.isEmpty {
                    Text(tab.displayHost)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isHovered {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Close tab")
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
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isActive ? Color.primary.opacity(0.10) : (isHovered ? Color.primary.opacity(0.05) : .clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { isHovered = $0 }
        .help(tab.currentURLString.isEmpty ? tab.displayTitle : tab.currentURLString)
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
        if webView.superview !== container {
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
