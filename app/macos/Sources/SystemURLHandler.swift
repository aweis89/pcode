import AppKit
import Foundation

/// Takes `pcode://space/<sessions|board|terminal>` (declared by `brand.sh` for the release
/// bundle ID only), which brings the workspace window forward on that space, so a global
/// hotkey tool can run `open pcode://space/board`.
@MainActor
final class SystemURLHandler: NSObject {
    static let shared = SystemURLHandler()

    /// The latest `pcode://space/...` that arrived before the workspace window existed.
    private(set) var pendingSpace: WorkspaceSurface?

    /// Overridable for tests.
    var workspaceModeEnabled: () -> Bool = { WorkspaceMode.enabled }
    var workspace: () -> Workspace? = { WorkspaceController.navigationWorkspace() }
    var showSpace: (WorkspaceSurface, Workspace) -> Void = { space, workspace in
        SystemURLHandler.show(space, in: workspace)
    }

    /// Called from `applicationWillFinishLaunching`, so the Get URL event that
    /// cold-launched the app reaches this handler and not AppKit's default.
    func install() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply _: NSAppleEventDescriptor) {
        guard let raw = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        open(url)
    }

    func open(_ url: URL) {
        if ["http", "https"].contains(url.scheme?.lowercased()) { return openInBrowser(url) }
        guard let space = Self.space(from: url) else {
            NSLog("pcode: unknown app URL %@", url.absoluteString)
            NSSound.beep()
            return
        }
        if let workspace = workspace() {
            showSpace(space, workspace)
        } else if workspaceModeEnabled() {
            pendingSpace = space
        }
    }

    /// macOS may still send web links here if Pcode was the default browser before it lost its
    /// own. Names another app, since asking for the default one could come straight back.
    private func openInBrowser(_ url: URL) {
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        guard let app = apps.first(where: {
            Bundle(url: $0)?.bundleIdentifier?.hasPrefix("com.pcode.terminal") != true
        }) else { return NSSound.beep() }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            NSLog("pcode: could not pass a link to %@: %@", app.lastPathComponent, error.localizedDescription)
            Task { @MainActor in NSSound.beep() }
        }
    }

    func flushPending() {
        guard let space = pendingSpace, let workspace = workspace() else { return }
        pendingSpace = nil
        showSpace(space, workspace)
    }

    static let appScheme = "pcode"

    /// The space a `pcode://space/<name>` URL names, or nil for anything else.
    nonisolated static func space(from url: URL) -> WorkspaceSurface? {
        guard url.scheme?.lowercased() == appScheme, url.host?.lowercased() == "space" else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 1 else { return nil }
        return WorkspaceSurface(rawValue: parts[0].lowercased())
    }

    /// Fronts the workspace window on `space`, the way its Show shortcut does.
    private static func show(_ space: WorkspaceSurface, in workspace: Workspace) {
        let action = space.showAction
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let window = workspace.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        // Terminal can be asked for by name whether or not it is in the sidebar; the Board needs
        // its extension.
        guard space == .terminal || workspace.canPerform(action) else {
            NSSound.beep()
            return
        }
        workspace.perform(action)
    }
}
