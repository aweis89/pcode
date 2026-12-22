import SwiftUI
import WebKit

@available(macOS 15.4, *)
struct PCodeBitwardenProfileSetting: View {
    @ObservedObject private var profile = PCodeBitwardenBrowser.shared
    @ObservedObject private var access = PCodeModelAccess.shared
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Bitwarden extension", systemImage: "shield.lefthalf.filled")
                Spacer()
                if profile.busy {
                    ProgressView().controlSize(.small)
                } else if profile.hasProtectedTabs {
                    Text("Choose Done in each protected tab")
                } else {
                    Button(profile.profileID == nil ? "Set up…" : "Open Bitwarden") {
                        // Prefer the page the user was last on, wherever it is shown.
                        if let page = PCodeBrowserWebView.lastFocused, let window = page.window,
                           !page.isHiddenOrHasHiddenAncestor, !page.visibleRect.isEmpty,
                           let tab = page.browserTab, !tab.isClosed, tab.webView === page,
                           !tab.settings.isBitwardenIsolated {
                            window.makeKeyAndOrderFront(nil)
                            profile.openProfile(from: tab)
                            return
                        }
                        guard let workspace = PCodeWorkspaceController.existing?.workspace else { return }
                        workspace.presentGlobalBrowser()
                        profile.openProfile(from: workspace.displayedBrowserStore.activeTab)
                    }
                }
            }
            if access.mode != .off || !profile.allowed {
                Text("Turn off Model access to Pcode and close any debug socket to use Bitwarden.")
            } else {
                Text("Set up Bitwarden once. Bitwarden uses the current tab’s profile for website logins. Agents and CLI Fill stay out of protected browsing.")
                    .foregroundStyle(.secondary)
                if let choice = profile.websiteChoice, let id = UUID(uuidString: choice) {
                    HStack {
                        Text("Last website profile: \(PCodeBrowserSettingsStore.shared.profile(id: id)?.name ?? "Unavailable")")
                        Spacer()
                        Button("Ask next time") { profile.resetWebsiteChoice() }
                            .disabled(profile.busy || profile.hasProtectedTabs)
                    }
                }
            }
            if profile.profileID != nil {
                Toggle("Allow Bitwarden Desktop pairing for Touch ID", isOn: $profile.paired)
                    .disabled(profile.busy || profile.hasProtectedTabs)
                Text("Choose Done before changing pairing. Sign out in Bitwarden before removing local data. Synced items and regular browser logins are kept.")
                    .foregroundStyle(.secondary)
                Button("Remove local profile…", role: .destructive) { confirmRemoval = true }
                    .disabled(profile.busy)
                    .confirmationDialog("Remove local Bitwarden data? Existing browser profiles keep their website sessions. Unsynced changes may be lost.", isPresented: $confirmRemoval) {
                        Button("Remove profile", role: .destructive) { profile.removeProfile() }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@available(macOS 15.4, *)
struct PCodeBitwardenSessionControls: View {
    @ObservedObject var store: PCodeInspectorBrowserStore

    var body: some View {
        HStack(spacing: 10) {
            if let host = store.settings.extensionHost as? PCodeBrowserExtensionHost {
                Group {
                    if let sites = PCodeBitwardenBrowser.shared.session(for: store)?.sites {
                        PCodeObserved(sites.settings) { _ in
                            Label(sites.name, systemImage: "lock.shield.fill")
                                .help(sites.scoped ? "Agent paused during sign-in. Review a page to resume." : "\(sites.name) · Agent control and CLI Fill off")
                        }
                    } else {
                        Label("Separate session", systemImage: "lock.shield.fill")
                    }
                }
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 132, alignment: .trailing)
                if let link = host.desktopLink {
                    PCodeObserved(link) { desktop in
                        Image(systemName: "touchid")
                            .foregroundStyle(desktop.state == .connected ? Color.green : desktop.state == .unavailable ? Color.orange : Color.secondary)
                            .help(desktop.state.rawValue)
                            .accessibilityLabel(desktop.state.rawValue)
                    }
                }
            }
            if store.tabs.count > 1 {
                Menu {
                    ForEach(Array(store.tabs.enumerated()), id: \.element.id) { index, tab in
                        Button("Page \(index + 1)") { store.selectTab(tab.id) }
                    }
                    Divider()
                    Button("Close current page") { store.closeTab(store.activeTabID) }
                } label: { Label("\(store.tabs.count)", systemImage: "square.on.square") }
                .fixedSize()
            }
            // An agent's request is answered in its own banner. Done here read as "continue" but refused it.
            if PCodeBitwardenBrowser.shared.login?.destination !== store {
                Button { PCodeBitwardenBrowser.shared.finish(in: store) } label: {
                    Label("Done", systemImage: "checkmark")
                }
                .controlSize(.small)
                .help("Finish sign-in without granting agent access")
                .accessibilityLabel("Finish sign-in")
            }
        }
        .font(.callout)
        .padding(.leading, 5)
    }
}

/// Scope the protected page and its navigation controls to one tab.
/// The human-only store must not become `displayedBrowserStore`.
struct PCodeBrowserProfileSurface<Standard: View, Vault: View>: View {
    let source: PCodeBrowserTab
    @ViewBuilder let standard: () -> Standard
    @ViewBuilder let vault: (PCodeInspectorBrowserStore) -> Vault

    var body: some View {
        if #available(macOS 15.4, *) {
            PCodeObserved(PCodeBitwardenBrowser.shared) { profile in
                if let store = profile.inlineStore(for: source) {
                    PCodeObserved(store) { vault($0) }
                } else { standard() }
            }
        } else {
            standard()
        }
    }
}

@available(macOS 15.4, *)
struct PCodeBitwardenToolbar: View {
    @ObservedObject private var profile = PCodeBitwardenBrowser.shared
    @ObservedObject var tab: PCodeBrowserTab
    /// Use the main window title bar's metrics (`28×26`, `13pt`).
    var titleBarSized = false

    var body: some View {
        if tab.settings.bitwardenStore?.isPersistent == true && !tab.settings.isReviewBrowser {
            Button { Self.showPopup(for: tab) } label: {
                Group {
                    if profile.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(titleBarSized ? PCodeChromeStyle.titleBarIconFont : .system(size: 11.5, weight: .medium))
                    }
                }
                .frame(
                    width: titleBarSized ? PCodeChromeStyle.titleBarIconWidth : 24,
                    height: titleBarSized ? PCodeChromeStyle.titleBarControlHeight : 22
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(
                PCodeTitleBarButtonStyle(
                    accented: true,
                    tint: .blue,
                    cornerRadius: titleBarSized ? PCodeChromeStyle.titleBarCornerRadius : 5
                )
            )
            .accessibilityLabel("Open Bitwarden")
            .help("Open Bitwarden")
            .disabled(profile.busy)
        }
    }

    static func showPopup(for tab: PCodeBrowserTab) {
        guard tab.settings.bitwardenStore?.isPersistent == true,
              let context = tab.extensionActions.first(where: { $0.uniqueIdentifier == "bitwarden-trial" }) else { return }
        PCodeBitwardenBrowser.shared.cancelPendingPopup()
        tab.performExtensionAction(context)
    }
}
