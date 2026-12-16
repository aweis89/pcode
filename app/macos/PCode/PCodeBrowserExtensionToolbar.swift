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
    /// Zero slots presents the same menu as a submenu of the page's overflow.
    let slots: Int
    let titleBarSized: Bool

    init(tab: PCodeBrowserTab, slots: Int = 0, titleBarSized: Bool = false) {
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

    var body: some View {
        if Self.available(in: settings) {
            let actions = tab.extensionActions.compactMap { Action(context: $0, tab: tab) }
            let profile = tab.historyProfileID
            let pinned = pins.identifiers(for: profile)
            if slots > 0 {
                let visible = pinned.compactMap { id in actions.first { $0.id == id } }.prefix(slots - 1)
                ForEach(visible) { action in
                    Button { tab.performExtensionAction(action.context) } label: {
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
                Menu {
                    items(actions, pinned: pinned, profile: profile)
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
                    items(actions, pinned: pinned, profile: profile)
                } label: {
                    Label("Extensions", systemImage: "puzzlepiece.extension")
                }
            }
        }
    }

    @ViewBuilder private func items(_ actions: [Action], pinned: [String], profile: UUID) -> some View {
        if actions.isEmpty {
            Text("No extension actions for this tab")
        } else {
            ForEach(actions) { action in
                Button { tab.performExtensionAction(action.context) } label: {
                    Label { Text(verbatim: action.title) } icon: { action.icon }
                }
                .disabled(!action.enabled)
            }
            Divider()
            Menu("Pin to Toolbar", systemImage: "pin") {
                ForEach(actions) { action in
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
        let context: WKWebExtensionContext
        let image: NSImage?

        init?(context: WKWebExtensionContext, tab: PCodeBrowserTab) {
            guard let action = context.action(for: tab) else { return nil }
            self.context = context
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
