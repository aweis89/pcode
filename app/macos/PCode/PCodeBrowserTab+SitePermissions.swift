import AppKit
import CoreLocation
import WebKit

// Screen sharing (getDisplayMedia) and geolocation for Browser pages. Both reuse the camera
// and microphone flow in `handleMediaCaptureRequest`: the same per-site sheet, Always Allow
// store, Don't Allow memory and agent rules.
//
// Private WebKit API, each guarded so a WebKit without it just leaves the feature off:
// - `WKPreferences._setScreenCaptureEnabled:` turns getDisplayMedia on (already on in the
//   macOS 27 WebKit; set so an older default can't turn it off). `navigator.mediaDevices`
//   itself only exists because Info.plist has the camera usage string.
// - `_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:`
//   (WKUIDelegatePrivate) is how WebKit asks about it; without it every request is denied.
//   Its decision is `WKDisplayCapturePermissionDecision` (NSInteger: deny, screen prompt,
//   window prompt). After a prompt decision WebKit shows macOS's own picker, and macOS
//   asks for Screen Recording access the first time.
// - `_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:` is the
//   geolocation callback before macOS 27, which made it public (and calls the public one
//   when both are implemented).
// - `WKWebView._stopMediaCapture` ends a screen share when the site's grant is revoked.

extension PCodeBrowserTab {
    /// `WKDisplayCapturePermissionDecision` values (WKUIDelegatePrivate.h).
    enum DisplayCaptureDecision: Int {
        case deny = 0
        case screenPrompt = 1
        case windowPrompt = 2
    }

    /// Turns on `navigator.mediaDevices.getDisplayMedia`.
    static func enableScreenCapture(on preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setScreenCaptureEnabled:")
        guard preferences.responds(to: selector),
              let imp = preferences.method(for: selector)
        else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(imp, to: Setter.self)(preferences, selector, true)
    }

    static func stopDisplayCapture(in view: WKWebView) {
        let selector = NSSelectorFromString("_stopMediaCapture")
        guard view.responds(to: selector), let imp = view.method(for: selector) else { return }
        typealias Call = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(imp, to: Call.self)(view, selector)
    }

    /// What `deniedMediaRequests` and `pendingMediaPrompts` remember a request under.
    nonisolated static func mediaRequestKey(origin: String?, request: PCodeBrowserMediaRequest?, isMainFrame: Bool) -> String {
        "\(isMainFrame ? "main" : "sub")|\(origin ?? "")|\(request?.key ?? "")"
    }

    // MARK: Screen sharing

    @objc(_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:)
    nonisolated func _webView(
        _ webView: WKWebView,
        requestDisplayCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        withSystemAudio: Bool,
        decisionHandler: @escaping @convention(block) (Int) -> Void
    ) {
        nonisolated(unsafe) let decide = decisionHandler
        MainActor.assumeIsolated {
            let frameOrigin = frame.securityOrigin
            self.handleMediaCaptureRequest(
                origin: Self.originString(scheme: frameOrigin.protocol, host: frameOrigin.host, port: frameOrigin.port),
                request: .screen,
                isMainFrame: frame.isMainFrame,
                in: webView
            ) { decision in
                // The screen prompt is macOS's picker, where the user can pick a window too.
                decide((decision == .grant ? DisplayCaptureDecision.screenPrompt : .deny).rawValue)
            }
        }
    }

    // MARK: Geolocation

    @available(macOS 27.0, *)
    @objc(webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    nonisolated func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        MainActor.assumeIsolated {
            let frameOrigin = frame.securityOrigin
            self.handleGeolocationRequest(
                origin: Self.originString(scheme: frameOrigin.protocol, host: frameOrigin.host, port: frameOrigin.port),
                isMainFrame: frame.isMainFrame, in: webView, decisionHandler: decisionHandler)
        }
    }

    /// The same question before macOS 27 (private; the decision is a `WKPermissionDecision`).
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    nonisolated func _webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @escaping @convention(block) (Int) -> Void
    ) {
        nonisolated(unsafe) let decide = decisionHandler
        MainActor.assumeIsolated {
            let frameOrigin = frame.securityOrigin
            self.handleGeolocationRequest(
                origin: Self.originString(scheme: frameOrigin.protocol, host: frameOrigin.host, port: frameOrigin.port),
                isMainFrame: frame.isMainFrame, in: webView) { decide($0.rawValue) }
        }
    }

    /// The site prompt, then (once the site may) macOS's own Location Services check.
    func handleGeolocationRequest(
        origin: String?,
        isMainFrame: Bool,
        in webView: WKWebView,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        let initialMainSerial = (webView === _webView) ? documentSerial : nil
        handleMediaCaptureRequest(
            origin: origin,
            request: .location,
            isMainFrame: isMainFrame,
            in: webView
        ) { [weak self, weak webView] decision in
            guard decision == .grant, let self, !self.isClosed, let webView else {
                decisionHandler(.deny)
                return
            }
            let stillValid: () -> Bool = { [weak self, weak webView] in
                guard let self, !self.isClosed, let webView else { return false }
                let isMain = webView === self._webView
                if isMain {
                    if let initialMainSerial, self.documentSerial != initialMainSerial { return false }
                    return !self.agentIsActing
                }
                guard let popup = self.popups.first(where: { $0.webView === webView }) else { return false }
                return !(popup.isAgentAssociated && self.agentIsActing)
            }
            guard stillValid() else { decisionHandler(.deny); return }
            // The page may know the location only if macOS lets Pcode know it.
            // Hold the agent block while macOS's Location Services dialog may be on screen.
            Task { @MainActor [weak self] in
                guard let self, stillValid() else { decisionHandler(.deny); return }
                let block = self.beginAgentBlock(.permissionPrompt)
                defer { self.endAgentBlock(block) }
                let allowed = await self.locationAuthorization()
                guard stillValid() else { decisionHandler(.deny); return }
                if !allowed {
                    self.appendConsoleEntry(
                        level: "warn",
                        message: "Location denied: allow Pcode in System Settings > Privacy & Security > Location Services")
                }
                decisionHandler(allowed ? .grant : .deny)
            }
        }
    }
}

/// Asks macOS for Pcode's own location access, which a page's geolocation needs on top of the
/// site's permission. macOS prompts once (with Info.plist's NSLocationUsageDescription); after
/// that the answer comes from System Settings.
@MainActor
final class PCodeBrowserLocationAuthorization: NSObject, CLLocationManagerDelegate {
    static let shared = PCodeBrowserLocationAuthorization()

    private var manager: CLLocationManager?
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private var generation = 0

    nonisolated static func isAuthorized(_ status: CLAuthorizationStatus) -> Bool? {
        switch status {
        case .authorized, .authorizedAlways: return true
        case .denied, .restricted: return false
        case .notDetermined: return nil
        @unknown default: return false
        }
    }

    func authorize() async -> Bool {
        guard CLLocationManager.locationServicesEnabled() else { return false }
        let manager = manager ?? {
            let made = CLLocationManager()
            made.delegate = self
            self.manager = made
            return made
        }()
        if let known = Self.isAuthorized(manager.authorizationStatus) { return known }
        return await withCheckedContinuation { cont in
            waiters.append(cont)
            if waiters.count == 1 {
                manager.requestWhenInUseAuthorization()
                // Never leave WebKit waiting if macOS doesn't answer (no prompt shown).
                let batch = generation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(120))
                    if let self, self.generation == batch { self.finish(false) }
                }
            }
        }
    }

    private func finish(_ allowed: Bool) {
        let pending = waiters
        waiters.removeAll()
        generation &+= 1
        for cont in pending { cont.resume(returning: allowed) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            if let known = Self.isAuthorized(status) { self.finish(known) }
        }
    }
}
