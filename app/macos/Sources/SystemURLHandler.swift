import AppKit
import Foundation

/// Takes `pcode://` links (declared by `brand.sh` for the release bundle ID only):
/// `pcode://space/<sessions|board|terminal>` brings the workspace window forward on that space,
/// so a global hotkey tool can run `open pcode://space/board`, and `pcode://session/<id>` opens
/// that session. Agents link to sessions with the second (`_FORMAT_INSTRUCTIONS` in `agent.py`).
@MainActor
final class SystemURLHandler: NSObject {
    static let shared = SystemURLHandler()

    enum Destination: Equatable {
        case space(WorkspaceSurface)
        case session(String)
    }

    /// The latest link that arrived before the workspace window existed.
    private(set) var pending: Destination?

    /// Overridable for tests.
    var workspaceModeEnabled: () -> Bool = { WorkspaceMode.enabled }
    var workspace: () -> Workspace? = { WorkspaceController.navigationWorkspace() }
    var show: (Destination, Workspace) -> Void = { destination, workspace in
        switch destination {
        case .space(let space): SystemURLHandler.show(space, in: workspace)
        case .session(let id): SystemURLHandler.showSession(id, in: workspace)
        }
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
        guard let destination = Self.destination(from: url) else {
            NSLog("pcode: unknown app URL %@", url.absoluteString)
            AlertSound.play()
            return
        }
        if let workspace = workspace() {
            show(destination, workspace)
        } else if workspaceModeEnabled() {
            pending = destination
        }
    }

    /// macOS may still send web links here if Pcode was the default browser before it lost its
    /// own. Names another app, since asking for the default one could come straight back.
    private func openInBrowser(_ url: URL) {
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        guard let app = apps.first(where: {
            Bundle(url: $0)?.bundleIdentifier?.hasPrefix("com.pcode.terminal") != true
        }) else { return AlertSound.play() }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            NSLog("pcode: could not pass a link to %@: %@", app.lastPathComponent, error.localizedDescription)
            Task { @MainActor in AlertSound.play() }
        }
    }

    func flushPending() {
        guard let destination = pending, let workspace = workspace() else { return }
        pending = nil
        show(destination, workspace)
    }

    static let appScheme = "pcode"

    /// What a `pcode://` URL opens, or nil for anything else.
    nonisolated static func destination(from url: URL) -> Destination? {
        guard url.scheme?.lowercased() == appScheme else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 1 else { return nil }
        let name = String(parts[0])
        switch url.host?.lowercased() {
        case "space": return WorkspaceSurface(rawValue: name.lowercased()).map(Destination.space)
        case "session": return SessionAttention.isSafeSessionID(name) ? .session(name) : nil
        default: return nil
        }
    }

    nonisolated static func isSessionLink(_ url: URL) -> Bool {
        if case .session = destination(from: url) { return true }
        return false
    }

    /// Fronts the workspace window on `space`, the way its Show shortcut does.
    private static func show(_ space: WorkspaceSurface, in workspace: Workspace) {
        let action = space.showAction
        bringForward(workspace)
        // Terminal can be asked for by name whether or not it is in the sidebar; the Board needs
        // its extension.
        guard space == .terminal || workspace.canPerform(action) else {
            AlertSound.play()
            return
        }
        workspace.perform(action)
    }

    /// Opens the session in whichever window already shows it, or says it is missing.
    private static func showSession(_ id: String, in workspace: Workspace) {
        // Looked up first: opening one dismisses Conductor, even when there is nothing to open.
        let sessionID = workspace.linkedSessionID(id)
        if let info = sessionID.flatMap(workspace.notificationInfo), Conductor.isConductorSession(info) {
            // Open the sender's Conductor, not whichever profile the reader last used.
            bringForward(workspace)
            let profile = Conductor.profileID(forWorkspace: info.workspace)
                ?? Conductor.profileID(forWorkspace: info.normalizedProjectPath) ?? Profile.defaultID
            if workspace.conductorPane?.sessionID == sessionID { return workspace.showConductor() }
            ProfileStore.shared.reload()
            guard Conductor.loadSessionID(forProfile: profile) == sessionID,
                  ProfileStore.shared.profile(id: profile) != nil else {
                workspace.selectedPane?.composer.showToast("That Conductor conversation is no longer active.")
                return
            }
            // Switching profiles tears down the previous host. Never interrupt a turn for a link.
            guard !workspace.isConductorRunning else {
                workspace.selectedPane?.composer.showToast("Conductor is busy. Try this link when it finishes.")
                return
            }
            workspace.setConductorProfile(profile, recordHistory: true)
            return workspace.showConductor()
        }
        guard let sessionID,
              let pane = workspace.openSessionFromNotification(sessionID: sessionID, allowWorkspaceFallback: false)
        else {
            bringForward(workspace)
            AlertSound.play()
            workspace.selectedPane?.composer.showToast("Session \(id.prefix(8)) not found.")
            return
        }
        bringForward(workspace.presentation(for: pane))
    }

    private static func bringForward(_ workspace: Workspace) {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        guard let window = workspace.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}
