import SwiftUI
import WebKit

/// Pin order is local to a website profile. A temporarily disabled extension keeps
/// its place, but only actions currently available to the active tab are rendered.
@MainActor
final class PCodeBrowserExtensionPins: ObservableObject {
    private let defaults: UserDefaults
    private static let key = "PCodeBrowserExtensions.pins"
    @Published private var profiles: [String: [String]]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        profiles = defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }

    func identifiers(for profile: UUID) -> [String] {
        profiles[profile.uuidString] ?? []
    }

    static let bitwardenID = "protected/bitwarden"

    func consolidateBitwardenPins(_ ids: [String], profile: UUID) {
        let current = identifiers(for: profile)
        guard current.contains(where: ids.contains) else { return }
        var updated = current.filter { !ids.contains($0) && $0 != Self.bitwardenID }
        let index = current.firstIndex { ids.contains($0) || $0 == Self.bitwardenID } ?? 0
        updated.insert(Self.bitwardenID, at: index)
        profiles[profile.uuidString] = updated
        defaults.set(profiles, forKey: Self.key)
    }

    func setPinned(_ pinned: Bool, id: String, profile: UUID) {
        var ids = identifiers(for: profile)
        guard ids.contains(id) != pinned else { return }
        if pinned { ids.append(id) } else { ids.removeAll { $0 == id } }
        profiles[profile.uuidString] = ids.isEmpty ? nil : ids
        defaults.set(profiles, forKey: Self.key)
    }
}

@available(macOS 15.4, *)
struct PCodeBrowserExtensionToolbar: View {
    @ObservedObject private var tab: PCodeBrowserTab
    @ObservedObject private var settings: PCodeBrowserSettingsStore
    @ObservedObject private var pins: PCodeBrowserExtensionPins
    @ObservedObject private var bitwarden = PCodeBitwardenBrowser.shared
    let offersBitwarden: Bool
    /// Zero slots presents the same menu as a submenu of the page's overflow.
    let slots: Int
    let titleBarSized: Bool

    init(tab: PCodeBrowserTab, slots: Int = 0, titleBarSized: Bool = false, offersBitwarden: Bool = true) {
        self.offersBitwarden = offersBitwarden && !tab.settings.isBitwardenIsolated && !tab.settings.isReviewBrowser
        self.tab = tab
        settings = tab.settings
        pins = tab.settings.extensionPins
        self.slots = slots
        self.titleBarSized = titleBarSized
    }

    static func available(in settings: PCodeBrowserSettingsStore) -> Bool {
        !settings.isBitwardenIsolated && !settings.isReviewBrowser && settings.extensionsEnabled
    }

    private var width: CGFloat { titleBarSized ? PCodeChromeStyle.titleBarIconWidth : 24 }
    private var height: CGFloat { titleBarSized ? PCodeChromeStyle.titleBarControlHeight : 22 }
    private var radius: CGFloat { titleBarSized ? PCodeChromeStyle.titleBarCornerRadius : 5 }

    // Only the built-in action can start protected sign-in. A separately loaded
    // copy remains callable from the menu, but doesn't get a second pin.
    static func isBitwardenName(_ name: String) -> Bool {
        let name = name.lowercased()
        return name == "bitwarden" || name.hasPrefix("bitwarden password manager") || name.hasPrefix("bitwarden - ")
    }

    private var toolbarActions: [Action] {
        var actions = Self.available(in: settings) ? tab.extensionActions.compactMap { Action(context: $0, tab: tab) } : []
        if offersBitwarden {
            actions.insert(Action(bitwarden: bitwarden, tab: tab), at: 0)
        }
        return actions
    }

    private struct PinMigration: Equatable {
        let profile: UUID
        let duplicates: [String]
    }

    var body: some View {
        if offersBitwarden || Self.available(in: settings) {
            let actions = toolbarActions
            let profile = tab.historyProfileID
            let pinned = pins.identifiers(for: profile)
            let duplicates = actions.filter {
                offersBitwarden && $0.id != PCodeBrowserExtensionPins.bitwardenID && Self.isBitwardenName($0.name)
            }.map(\.id)
            let pinnable = actions.filter { !duplicates.contains($0.id) }
            if slots > 0 {
                let visible = pinned.compactMap { id in pinnable.first { $0.id == id } }.prefix(slots - 1)
                ForEach(visible) { action in
                    Button(action: action.invoke) {
                        action.icon
                            .frame(width: width, height: height)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottomTrailing) {
                                if !action.badge.isEmpty {
                                    Text(verbatim: String(action.badge.prefix(4)))
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1).minimumScaleFactor(0.75)
                                        .padding(.horizontal, 2)
                                        .background(.red, in: Capsule())
                                }
                            }
                    }
                    .buttonStyle(PCodeTitleBarButtonStyle(cornerRadius: radius))
                    .disabled(!action.enabled)
                    .help(action.title)
                    .accessibilityLabel(action.title)
                    .contextMenu {
                        Button("Unpin from Toolbar", systemImage: "pin.slash") {
                            pins.setPinned(false, id: action.id, profile: profile)
                        }
                    }
                }
            }
            Group {
                if slots > 0 {
                    Menu {
                        items(actions, pinnable: pinnable, pinned: pinned, profile: profile)
                    } label: {
                        Image(systemName: "puzzlepiece.extension")
                            .font(titleBarSized ? PCodeChromeStyle.titleBarIconFont : .system(size: 11.5, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: width, height: height)
                    .pcodeTitleBarMenuChrome(active: false, cornerRadius: radius)
                    .fixedSize()
                    .help("Extensions")
                    .accessibilityLabel("Extensions")
                } else {
                    Menu {
                        items(actions, pinnable: pinnable, pinned: pinned, profile: profile)
                    } label: {
                        Label("Extensions", systemImage: "puzzlepiece.extension")
                    }
                }
            }
            .onChange(of: PinMigration(profile: profile, duplicates: duplicates), initial: true) { _, migration in
                pins.consolidateBitwardenPins(migration.duplicates, profile: migration.profile)
            }
        }
    }

    @ViewBuilder private func items(_ actions: [Action], pinnable: [Action], pinned: [String], profile: UUID) -> some View {
        if actions.isEmpty {
            Text("No extension actions for this tab")
        } else {
            ForEach(actions) { action in
                Button(action: action.invoke) {
                    Label { Text(verbatim: action.title) } icon: { action.icon }
                }
                .disabled(!action.enabled)
            }
            Divider()
            Menu("Pin to Toolbar", systemImage: "pin") {
                ForEach(pinnable) { action in
                    Toggle(action.name, isOn: Binding(
                        get: { pinned.contains(action.id) },
                        set: { pins.setPinned($0, id: action.id, profile: profile) }
                    ))
                }
            }
        }
        Button("Manage Extensions…", systemImage: "gearshape") {
            PCodeSettingsController.shared.show(tab: PCodeSettingsPane.browser.rawValue)
        }
    }

    /// Snapshot dynamic action state together. The controller invalidates the
    /// active tab when an extension changes its badge, title, icon or enabled state.
    @MainActor private struct Action: Identifiable {
        let id: String
        let name: String
        let title: String
        let badge: String
        let enabled: Bool
        let invoke: () -> Void
        let image: NSImage?

        init(bitwarden: PCodeBitwardenBrowser, tab: PCodeBrowserTab) {
            // A slash can't collide with a folder-based WebKit action identifier.
            id = PCodeBrowserExtensionPins.bitwardenID
            name = "Bitwarden"
            let label = bitwarden.profileID == nil ? "Set up Bitwarden" : "Open Bitwarden"
            title = tab.settings.profile(id: tab.historyProfileID).map { "\(label) — \($0.name)" } ?? label
            badge = ""
            enabled = !bitwarden.busy
            image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: nil)
            invoke = { bitwarden.openProfile(from: tab) }
        }

        init?(context: WKWebExtensionContext, tab: PCodeBrowserTab) {
            guard let action = context.action(for: tab) else { return nil }
            invoke = { tab.performExtensionAction(context) }
            id = context.uniqueIdentifier
            name = context.webExtension.displayName ?? context.uniqueIdentifier
            let label = action.label.isEmpty || action.label == name ? name : "\(name): \(action.label)"
            badge = action.badgeText
            title = badge.isEmpty ? label : "\(label) (\(badge))"
            enabled = action.isEnabled
            let size = CGSize(width: 16, height: 16)
            image = action.icon(for: size) ?? context.webExtension.icon(for: size)
        }

        @ViewBuilder var icon: some View {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 16, height: 16)
            } else {
                Image(systemName: "puzzlepiece.extension")
            }
        }
    }
}
