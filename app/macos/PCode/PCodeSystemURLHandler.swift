import AppKit
import Foundation

/// Opens the `http`/`https` links macOS hands Pcode once it's the default web
/// browser (`brand.sh` declares the URL schemes and HTML document types that
/// put it in System Settings' Default web browser list).
///
/// Each link goes through `PCodeOpenURLServer.handleWorkspaceRequest`, the same
/// routing `pcode open-url` uses, so it lands in its profile's space in the
/// Global Browser. A link from another app has no session behind it and gets
/// the Default profile. A link Pcode itself passed to `NSWorkspace` (an
/// "open externally" path that now comes back here) gets the selected
/// session's profile, as if clicked in it.
@MainActor
final class PCodeSystemURLHandler: NSObject {
    static let shared = PCodeSystemURLHandler()

    /// Links that arrived before the workspace window existed, opened by
    /// `flushPending()` once it does. Capped so a burst can't grow unbounded.
    private(set) var pending: [PCodeOpenURLServer.Request] = []
    static let maxPending = 20

    /// Overridable for tests.
    var workspace: () -> PCodeWorkspace? = { PCodeWorkspaceController.existing?.workspace }
    var route: (PCodeOpenURLServer.Request, PCodeWorkspace) -> PCodeOpenURLServer.Response = { request, workspace in
        PCodeOpenURLServer.handleWorkspaceRequest(request, workspace: workspace)
    }
    var fallbackOpener: (URL) -> Void = { PCodeSystemURLHandler.openInOtherBrowser($0) }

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
        guard PCodeBrowserLinkTarget.isWebLink(url) else { return }
        guard let workspace = workspace() else {
            if pending.count < Self.maxPending {
                pending.append(PCodeOpenURLServer.Request(url: url, fromSystem: true))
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
        guard !pending.isEmpty, let workspace = workspace() else { return }
        let requests = pending
        pending.removeAll()
        for request in requests { deliver(request, to: workspace) }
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

    /// Opens `url` in the first other app registered for it. Never
    /// `NSWorkspace.open(url)`: with Pcode the default, that comes straight back.
    /// Dev builds share the release bundle ID, so match by ID, not path.
    nonisolated static func openInOtherBrowser(_ url: URL) {
        let ownID = Bundle.main.bundleIdentifier
        let other = NSWorkspace.shared.urlsForApplications(toOpen: url).first { appURL in
            Bundle(url: appURL)?.bundleIdentifier != ownID
        }
        guard let other else { return }
        NSWorkspace.shared.open([url], withApplicationAt: other, configuration: NSWorkspace.OpenConfiguration())
    }
}
