import Foundation
import WebKit

/// Opt-in `WKWebExtension` support for the browser (spike; macOS 15.4+).
///
/// Off unless `defaults write <bundle id> PCodeBrowserExtensionsEnabled -bool YES`. When on, each
/// browser profile gets one `WKWebExtensionController` bound to that profile's website data
/// store, and every unpacked extension (a folder or ZIP with a `manifest.json`) under
/// `~/Library/Application Support/<bundle id>/browser-extensions/<profile id>/` loads into it.
/// Nothing is bundled or downloaded.
///
/// Agent isolation: a tab with a controller turns on the bridge's private-values mode
/// (`privateValuesJS`), so an editable value the agent didn't type itself, such as a login an
/// extension filled without firing events, never reaches a snapshot or an unmasked screenshot.
/// The controller is never reachable from the agent's tools.
///
/// Spike limits: no `WKWebExtensionTab`/`Window` adapters yet, so extensions that message tabs
/// (most password managers: "Tab not found") don't fill; only content-script-driven filling
/// works. Extension UI injected as ordinary or open-shadow page DOM (say, an inline username
/// menu) is read like page content; extension iframes and closed shadow roots are not.
enum PCodeBrowserExtensions {
    static let enabledKey = "PCodeBrowserExtensionsEnabled"

    nonisolated static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.pcode.terminal")
            .appendingPathComponent("browser-extensions")
    }

    /// Runs in the agent world before `agentBridgeJS`, in every frame. Page scripts can't see or
    /// set it, and the bridge reads it once per document.
    static let privateValuesJS = "Object.defineProperty(window, '__pcodePrivateValues', { value: true });"

    /// The host for a settings store whose defaults opt in, or nil.
    @MainActor
    static func makeHost(defaults: UserDefaults) -> AnyObject? {
        guard defaults.bool(forKey: enabledKey) else { return nil }
        if #available(macOS 15.4, *) {
            return PCodeBrowserExtensionHost(directory: defaultDirectory, persistent: true)
        }
        return nil
    }
}

/// One `WKWebExtensionController` per browser profile. Private (non-persistent) tabs get none.
@available(macOS 15.4, *)
@MainActor
final class PCodeBrowserExtensionHost: NSObject, WKWebExtensionControllerDelegate {
    /// Where per-profile extension folders live; nil loads nothing automatically (tests).
    let directory: URL?
    private let persistent: Bool
    private var controllers: [UUID: WKWebExtensionController] = [:]

    init(directory: URL?, persistent: Bool) {
        self.directory = directory
        self.persistent = persistent
        super.init()
    }

    /// The profile's controller, created (and its installed extensions loaded) on first use.
    func controller(for profileID: UUID, dataStore: WKWebsiteDataStore) -> WKWebExtensionController? {
        guard dataStore.isPersistent else { return nil }
        if let existing = controllers[profileID] { return existing }
        let config: WKWebExtensionController.Configuration = persistent
            ? .init(identifier: profileID)
            : .nonPersistent()
        config.defaultWebsiteDataStore = dataStore
        let controller = WKWebExtensionController(configuration: config)
        controller.delegate = self
        controllers[profileID] = controller
        loadInstalled(profileID: profileID, into: controller)
        return controller
    }

    /// Unloads a deleted profile's extensions and lets go of its controller, which holds the
    /// profile's data store (WebKit can't remove a store that is still in use). WebKit has no
    /// API to wipe a persistent controller's extension storage, so that is left on disk.
    func removeController(for profileID: UUID) {
        guard let controller = controllers.removeValue(forKey: profileID) else { return }
        for context in controller.extensionContexts {
            try? controller.unload(context)
        }
    }

    /// Loads one unpacked extension into a controller. Spike policy: everything the manifest
    /// asks for is granted, since the user put it there on purpose behind an opt-in default.
    /// Real installs need per-permission consent.
    @discardableResult
    func load(
        _ url: URL, into controller: WKWebExtensionController, identifier: String? = nil
    ) async throws -> WKWebExtensionContext {
        let extensionValue = try await WKWebExtension(resourceBaseURL: url)
        let context = WKWebExtensionContext(for: extensionValue)
        // A stable identifier keeps the extension's storage across launches.
        context.uniqueIdentifier = identifier ?? url.lastPathComponent
        for permission in extensionValue.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in extensionValue.allRequestedMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
        try controller.load(context)
        return context
    }

    private func loadInstalled(profileID: UUID, into controller: WKWebExtensionController) {
        guard let directory else { return }
        let folder = directory.appendingPathComponent(profileID.uuidString)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        let urls = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        // One at a time, in name order. A tab restored at launch may load its page before these
        // finish and miss the first fill: a known spike limitation.
        Task { @MainActor in
            for url in urls {
                do {
                    try await self.load(url, into: controller)
                } catch {
                    NSLog("PCodeBrowserExtensionHost: loading %@ failed: %@", url.path, "\(error)")
                }
            }
        }
    }
}
