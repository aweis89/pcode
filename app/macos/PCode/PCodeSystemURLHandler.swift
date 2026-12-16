import AppKit
import Foundation

/// Opens the `http`/`https` links macOS hands Pcode once it's the default web
/// browser (`brand.sh` declares the URL schemes and HTML document types that
/// put it in System Settings' Default web browser list).
///
/// Each link goes through `PCodeOpenURLServer.handleWorkspaceRequest`, the same
/// routing `pcode open-url` uses, so it lands in its profile's space in the
/// Global Browser. A link from another app has no session behind it and gets
/// the Default profile. Session link clicks don't come through here: while
/// Pcode is the default they open in-app directly (`opensWebLinksInPcode`) so
/// they keep their session's profile. If one still arrives from our own
/// process (when LaunchServices reports our PID as the sender), it gets the
/// selected session's profile.
///
/// It also takes `pcode://space/<sessions|browser|board>` (declared by `brand.sh`
/// for the release bundle ID only), which brings the workspace window forward on
/// that space, so a global hotkey tool can run `open pcode://space/board`.
@MainActor
final class PCodeSystemURLHandler: NSObject {
    static let shared = PCodeSystemURLHandler()

    /// Links that arrived before the workspace window existed, opened by
    /// `flushPending()` once it does. Capped so a burst can't grow unbounded.
    private(set) var pending: [PCodeOpenURLServer.Request] = []
    static let maxPending = 20
    /// The latest `pcode://space/...` that arrived before the workspace window existed.
    private(set) var pendingSpace: PCodeSpace?

    /// Overridable for tests.
    var workspaceModeEnabled: () -> Bool = { PCodeWorkspaceMode.enabled }
    var workspace: () -> PCodeWorkspace? = { PCodeWorkspaceController.existing?.workspace }
    var route: (PCodeOpenURLServer.Request, PCodeWorkspace) -> PCodeOpenURLServer.Response = { request, workspace in
        PCodeOpenURLServer.handleWorkspaceRequest(request, workspace: workspace)
    }
    var fallbackOpener: (URL) -> Void = { PCodeSystemURLHandler.openInOtherBrowser($0) }
    var showSpace: (PCodeSpace, PCodeWorkspace) -> Void = { space, workspace in
        PCodeSystemURLHandler.show(space, in: workspace)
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
        let senderPID = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
        open(url, fromSelf: senderPID == getpid())
    }

    func open(_ url: URL, fromSelf: Bool) {
        if url.scheme?.lowercased() == Self.appScheme {
            openAppURL(url)
            return
        }
        guard PCodeBrowserLinkTarget.isWebLink(url) else { return }
        guard let workspace = workspace() else {
            // Without workspace mode no window ever flushes the queue, and a
            // full queue would drop links: give those to another browser now.
            if workspaceModeEnabled(), pending.count < Self.maxPending {
                pending.append(PCodeOpenURLServer.Request(url: url, fromSystem: true))
            } else {
                fallbackOpener(url)
            }
            return
        }
        let request = PCodeOpenURLServer.Request(
            url: url,
            paneID: fromSelf ? workspace.selectedPane?.id : nil,
            fromSystem: true
        )
        deliver(request, to: workspace)
    }

    func flushPending() {
        guard let workspace = workspace() else { return }
        let requests = pending
        pending.removeAll()
        for request in requests { deliver(request, to: workspace) }
        if let space = pendingSpace {
            pendingSpace = nil
            showSpace(space, workspace)
        }
    }

    static let appScheme = "pcode"

    /// The space a `pcode://space/<name>` URL names, or nil for anything else.
    nonisolated static func space(from url: URL) -> PCodeSpace? {
        guard url.scheme?.lowercased() == appScheme, url.host?.lowercased() == "space" else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 1 else { return nil }
        return PCodeSpace(rawValue: parts[0].lowercased())
    }

    private func openAppURL(_ url: URL) {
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

    /// Fronts the workspace window on `space`, the way its Show shortcut does.
    private static func show(_ space: PCodeSpace, in workspace: PCodeWorkspace) {
        let action: PCodeShortcutAction = switch space {
        case .sessions: .showSessions
        case .browser: .showBrowser
        case .board: .showBoard
        }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        // A popped-out Browser comes forward on its own; the main window stays put.
        let poppedOutBrowser = space == .browser && workspace.isGlobalBrowserPoppedOut
        if !poppedOutBrowser, let window = workspace.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        guard workspace.canPerform(action) else {
            NSSound.beep()
            return
        }
        workspace.perform(action)
    }

    private func deliver(_ request: PCodeOpenURLServer.Request, to workspace: PCodeWorkspace) {
        if !route(request, workspace).ok {
            fallbackOpener(request.url)
        }
    }

    /// HTML files are in `brand.sh`'s document types only to qualify as a browser.
    nonisolated static func isHTMLDocument(_ path: String) -> Bool {
        ["html", "htm", "xhtml", "shtml"].contains((path as NSString).pathExtension.lowercased())
    }

    private nonisolated static let probeURL = URL(string: "https://example.com")!

    /// Whether macOS sends `https` links to this app (any build sharing its bundle ID).
    nonisolated static var isDefaultBrowser: Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: probeURL),
              let ownID = Bundle.main.bundleIdentifier
        else { return false }
        return Bundle(url: appURL)?.bundleIdentifier == ownID
    }

    /// Opens `url` in the first other browser (an app that also handles
    /// `https`, so an HTML file doesn't land in an editor). Never
    /// `NSWorkspace.open(url)`: with Pcode the default, that comes straight back.
    /// Dev builds share the release bundle ID, so match by ID, not path.
    @discardableResult
    nonisolated static func openInOtherBrowser(_ url: URL) -> Bool {
        let ownID = Bundle.main.bundleIdentifier
        let browsers = Set(NSWorkspace.shared.urlsForApplications(toOpen: probeURL))
        let other = NSWorkspace.shared.urlsForApplications(toOpen: url).first { appURL in
            browsers.contains(appURL) && Bundle(url: appURL)?.bundleIdentifier != ownID
        }
        guard let other else {
            NSLog("pcode: no other browser to open %@", url.absoluteString)
            NSSound.beep()
            return false
        }
        NSWorkspace.shared.open([url], withApplicationAt: other, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}
