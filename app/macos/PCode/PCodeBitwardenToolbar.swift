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
                } else if profile.embedded != nil {
                    Button("Close profile") { profile.end() }
                } else {
                    Button(profile.profileID == nil ? "Set up…" : "Open profile") { profile.openProfile() }
                        .disabled(profile.controller != nil)
                }
            }
            if access.mode != .off || !profile.allowed {
                Text("Turn off Model access to Pcode and close any debug socket to use Bitwarden.")
            } else {
                Text("Click the blue shield in Browser for a persistent, human-only profile. Regular tabs, agent tools and CLI Fill stay separate.")
            }
            Toggle("Pin Bitwarden in Browser", isOn: $profile.pinned)
            if profile.profileID != nil {
                Toggle("Allow Bitwarden Desktop pairing for Touch ID", isOn: $profile.paired)
                    .disabled(profile.busy || profile.embedded != nil)
                Text("Close the profile to change pairing. Sign out in Bitwarden before removing the profile. Removing local data does not delete a synced vault.")
                Button("Remove local profile…", role: .destructive) { confirmRemoval = true }
                    .disabled(profile.busy)
                    .confirmationDialog("Remove the Bitwarden profile, including local site and extension data? Unsynced changes may be lost.", isPresented: $confirmRemoval) {
                        Button("Remove profile", role: .destructive) { profile.removeProfile() }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Switch the rendered surface, never the workspace's registry or automation target.
/// The human-only store must not become `displayedBrowserStore`.
struct PCodeBrowserProfileSurface<Standard: View, Vault: View>: View {
    @ViewBuilder let standard: () -> Standard
    @ViewBuilder let vault: (PCodeInspectorBrowserStore) -> Vault

    var body: some View {
        if #available(macOS 15.4, *) {
            PCodeObserved(PCodeBitwardenBrowser.shared) { profile in
                if let store = profile.embedded { vault(store) } else { standard() }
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
    var menu = false

    private var inProfile: Bool { tab.settings.bitwardenStore?.isPersistent == true }
    private var label: String {
        if inProfile { return "Open Bitwarden" }
        return profile.profileID == nil ? "Set up Bitwarden" : "Switch to Bitwarden profile"
    }

    var body: some View {
        if menu {
            Button(label, systemImage: "shield.lefthalf.filled", action: invoke)
                .disabled(profile.busy)
            Button(profile.pinned ? "Unpin Bitwarden" : "Pin Bitwarden", systemImage: profile.pinned ? "pin.slash" : "pin") {
                profile.pinned.toggle()
            }
        } else if profile.pinned {
            Button(action: invoke) {
                Group {
                    if profile.busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.blue)
                    }
                }
                .frame(width: PCodeChromeStyle.titleBarIconWidth, height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: 5))
            .accessibilityLabel(label)
            .help(label)
            .disabled(profile.busy)
            .contextMenu {
                Button("Unpin Bitwarden") { profile.pinned = false }
            }
        }
    }

    private func invoke() {
        guard inProfile else { profile.openProfile(); return }
        Self.showPopup(for: tab)
    }

    static func showPopup(for tab: PCodeBrowserTab) {
        guard tab.settings.bitwardenStore?.isPersistent == true,
              let context = tab.extensionActions.first(where: { $0.uniqueIdentifier == "bitwarden-trial" }) else { return }
        tab.performExtensionAction(context)
    }
}
