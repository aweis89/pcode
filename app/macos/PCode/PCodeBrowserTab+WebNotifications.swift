import Foundation
import WebKit

// The tab's side of web notifications (see PCodeBrowserWebNotifications.swift). Only the
// tab's own top document on an http(s) origin may ask or show; popups and subframes get
// "denied". Asking goes through the camera/microphone prompt flow, so it queues behind other
// sheets, is denied while the agent acts, and remembers Always Allow and Don't Allow alike.

extension PCodeBrowserTab {
    static let notificationHandlerName = "pcodeNotifications"

    /// Adds the shim and its reply handler to a new web view's content controller.
    func installWebNotifications(in controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(
            source: PCodeBrowserWebNotificationCenter.shimJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        let proxy = NotificationMessageProxy { [weak self] message, reply in
            MainActor.assumeIsolated {
                guard let self, let webView = message.webView else { reply(nil, nil); return }
                let origin = message.frameInfo.securityOrigin
                self.handleNotificationMessage(
                    PCodeBrowserNotificationMessage.parse(message.body),
                    origin: Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port),
                    isMainFrame: message.frameInfo.isMainFrame,
                    in: webView
                ) { reply($0, nil) }
            }
        }
        controller.addScriptMessageHandler(proxy, contentWorld: .page, name: Self.notificationHandlerName)
    }

    /// `Notification.permission` for `origin` on the tab's current page.
    func notificationPermission(origin: String) -> PCodeBrowserNotificationPermission {
        let deniedKey = Self.mediaRequestKey(origin: origin, request: .notifications, isMainFrame: true)
        let viewID = _webView.map(ObjectIdentifier.init)
        return .state(
            granted: settings.mediaPermissions.granted(origin: origin, profileID: historyProfileID).contains(.notifications),
            allowedOnPage: notificationsAllowedOnPage == origin,
            deniedOnPage: viewID.flatMap { deniedMediaRequests[$0]?.contains(deniedKey) } ?? false
        )
    }

    /// Answers one shim message; `reply` runs exactly once.
    func handleNotificationMessage(
        _ message: PCodeBrowserNotificationMessage?,
        origin: String?,
        isMainFrame: Bool,
        in webView: WKWebView,
        reply: @escaping @MainActor @Sendable (Any?) -> Void
    ) {
        guard let message else { reply(nil); return }
        guard !isClosed, webView === _webView, isMainFrame, let origin else {
            if case .show = message { reply(false) } else { reply(PCodeBrowserNotificationPermission.denied.rawValue) }
            return
        }
        switch message {
        case .initialize:
            reply(notificationPermission(origin: origin).rawValue)
        case .requestPermission:
            guard notificationPermission(origin: origin) == .default else {
                reply(notificationPermission(origin: origin).rawValue)
                return
            }
            handleMediaCaptureRequest(origin: origin, request: .notifications, isMainFrame: true, in: webView) {
                [weak self, weak webView] decision in
                guard let self, let webView, webView === self._webView else {
                    reply(PCodeBrowserNotificationPermission.denied.rawValue)
                    return
                }
                if decision == .grant {
                    // Allow (once) lasts for this page; Always Allow is in the store already.
                    self.notificationsAllowedOnPage = origin
                    Task { await PCodeBrowserWebNotificationCenter.shared.requestAuthorization() }
                }
                reply(self.notificationPermission(origin: origin).rawValue)
            }
        case .show(let content):
            guard notificationPermission(origin: origin) == .granted else { reply(false); return }
            guard notificationRateLimiter.allow() else {
                appendConsoleEntry(level: "warn", message: "Notification dropped: this page is showing too many")
                reply(false)
                return
            }
            deliverWebNotification(content, origin)
            reply(true)
        case .close(let id, let tag):
            PCodeBrowserWebNotificationCenter.shared.close(id: id, tag: tag, tabID: self.id)
            reply(nil)
        }
    }

    private final class NotificationMessageProxy: NSObject, WKScriptMessageHandlerWithReply {
        typealias Reply = @MainActor @Sendable (Any?, String?) -> Void
        private let onMessage: (WKScriptMessage, @escaping Reply) -> Void

        init(onMessage: @escaping (WKScriptMessage, @escaping Reply) -> Void) {
            self.onMessage = onMessage
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
        ) {
            onMessage(message, replyHandler)
        }
    }
}
