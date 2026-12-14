import AppKit
import UserNotifications

/// Shares the app's notification center with Ghostty's terminal notifications.
final class PCodeNativeNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let open = "pcode.open"
    private static let reply = "pcode.reply"
    private static let notice = "pcode.notice"
    private static let attention = "pcode.attention"

    @MainActor var isForeground: () -> Bool = { NSApp.isActive }
    @MainActor var onOpen: ((PCodeSessionAttention) -> Void)?
    @MainActor var onReply: ((PCodeSessionAttention, String) -> Void)?
    private weak var previousDelegate: (any UNUserNotificationCenterDelegate)?
    @MainActor private var center: UNUserNotificationCenter?
    @MainActor private var registration: Task<Void, Never>?
    @MainActor private var authorization: Task<Bool, Never>?
    @MainActor private var pending: [String: Task<Void, Never>] = [:]

    @MainActor func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        guard center.delegate !== self else { return }
        self.center = center
        previousDelegate = center.delegate
        center.delegate = self
        registration = Task {
            // setNotificationCategories replaces the entire set, including Ghostty's Show action.
            let existing = await center.notificationCategories()
            guard !Task.isCancelled else { return }
            let open = UNNotificationAction(
                identifier: Self.open, title: "Open Session", options: [.foreground, .authenticationRequired]
            )
            let reply = UNTextInputNotificationAction(
                identifier: Self.reply, title: "Reply", options: [.authenticationRequired],
                textInputButtonTitle: "Send", textInputPlaceholder: "Reply"
            )
            var categories = existing.filter { $0.identifier != Self.notice && $0.identifier != Self.attention }
            categories.insert(UNNotificationCategory(
                identifier: Self.notice, actions: [open], intentIdentifiers: [], options: []
            ))
            categories.insert(UNNotificationCategory(
                identifier: Self.attention, actions: [reply, open], intentIdentifiers: [], options: []
            ))
            center.setNotificationCategories(categories)
        }
    }

    @MainActor func stop() {
        if center?.delegate === self { center?.delegate = previousDelegate }
        previousDelegate = nil
        center = nil
        registration?.cancel()
        registration = nil
        authorization = nil
        for task in pending.values { task.cancel() }
        pending.removeAll()
    }

    private static func identifier(_ event: PCodeSessionAttention) -> String {
        "pcode-notify-" + (event.id.isEmpty ? event.sessionID : event.id)
    }

    @MainActor func post(_ event: PCodeSessionAttention) {
        guard let center else { return }
        if center.delegate !== self { start() }
        if authorization == nil {
            authorization = Task { [weak self] in
                defer { self?.authorization = nil } // Recheck after permission changes in System Settings.
                return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }
        }
        let id = Self.identifier(event)
        guard pending[id] == nil else { return }
        pending[id] = Task { [weak self, registration, authorization] in
            defer { if !Task.isCancelled { self?.pending[id] = nil } }
            await registration?.value
            guard await authorization?.value == true, !Task.isCancelled else { return }
            let settings = PCodeNotificationSettings()
            // The user may have returned while the authorization sheet was open.
            guard settings.native, settings.allows(event.kind),
                  !settings.backgroundOnly || self?.isForeground() == false else { return }
            let content = UNMutableNotificationContent()
            content.title = settings.previews ? "\(event.displayTitle) · \(event.label)" : "Pcode"
            content.body = settings.previews ? event.summaryLine : event.label
            content.categoryIdentifier = event.isPersistentAttention ? Self.attention : Self.notice
            if settings.groupBySession { content.threadIdentifier = event.sessionID }
            if settings.sounds && event.isActionable { content.sound = .default }
            content.userInfo = [
                "pcode_notify": true, "id": event.id, "session_id": event.sessionID,
                "workspace": event.workspace, "kind": event.kind,
            ]
            if settings.previews {
                content.userInfo["title"] = event.title
                content.userInfo["message"] = event.message
                content.userInfo["question"] = event.question
            }
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            try? await center.add(request)
            // Resolution can race the daemon accepting an immediate request.
            if Task.isCancelled && self?.pending[id] == nil { Self.clear(id, from: center) }
        }
    }

    @MainActor func remove(_ event: PCodeSessionAttention) {
        guard let center else { return }
        let id = Self.identifier(event)
        pending.removeValue(forKey: id)?.cancel()
        Self.clear(id, from: center)
    }

    private static func clear(_ id: String, from center: UNUserNotificationCenter) {
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let info = notification.request.content.userInfo
        if info["pcode_test"] as? Bool == true {
            completionHandler([.banner, .sound])
        } else if PCodeBrowserWebNotificationCenter.isWebNotification(info) {
            completionHandler([.list, .banner, .sound]) // A page's own notification, like Safari's.
        } else if info["pcode_notify"] as? Bool == true {
            DispatchQueue.main.async { [weak self] in
                let settings = PCodeNotificationSettings()
                guard settings.native, !settings.backgroundOnly || self?.isForeground() == false else {
                    completionHandler([])
                    return
                }
                completionHandler([.list, .banner, .sound])
            }
        } else if let previous = previousDelegate,
                  previous.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
            previous.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
        } else {
            completionHandler([.banner, .sound])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if info["pcode_test"] as? Bool == true {
            completionHandler()
            return
        }
        if PCodeBrowserWebNotificationCenter.isWebNotification(info) {
            let clicked = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            nonisolated(unsafe) let info = info
            DispatchQueue.main.async {
                if clicked { PCodeBrowserWebNotificationCenter.shared.handleClick(userInfo: info) }
                completionHandler()
            }
            return
        }
        guard info["pcode_notify"] as? Bool == true else {
            if let previous = previousDelegate,
               previous.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
                previous.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
            } else {
                completionHandler()
            }
            return
        }
        let event = PCodeSessionAttention(
            id: info["id"] as? String ?? "",
            sessionID: info["session_id"] as? String ?? "",
            kind: info["kind"] as? String ?? "info",
            message: info["message"] as? String ?? "",
            question: info["question"] as? String ?? "",
            workspace: info["workspace"] as? String ?? "",
            title: info["title"] as? String ?? ""
        )
        let action = response.actionIdentifier
        let reply = (response as? UNTextInputNotificationResponse)?.userText
        DispatchQueue.main.async { [weak self] in
            defer { completionHandler() }
            switch action {
            case UNNotificationDefaultActionIdentifier, Self.open:
                NSApp.activate(ignoringOtherApps: true)
                self?.onOpen?(event)
            case Self.reply where event.isPersistentAttention:
                if let reply, !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self?.onReply?(event, reply)
                }
            default: break
            }
        }
    }
}
