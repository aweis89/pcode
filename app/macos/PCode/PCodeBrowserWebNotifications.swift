import AppKit
import UserNotifications
import WebKit

// Web notifications for Browser pages. WKWebView on macOS has no public Notification API, so a
// page-world shim (`shimJS`) defines `window.Notification` and talks to the tab through a
// reply-capable script message handler. Permission uses the same per-site prompt and Always
// Allow store as camera and microphone; delivery goes through UNUserNotificationCenter, and
// clicking a notification focuses its tab and fires the page's `click` event.
//
// The page can post to the handler directly, so nothing the shim sends is trusted: the tab
// checks the frame and origin WebKit reports, the permission, and a rate limit, and the
// content is sanitized and length-limited here.

/// One message from the shim.
enum PCodeBrowserNotificationMessage: Equatable, Sendable {
    /// The page loaded; reply with the current permission.
    case initialize
    /// `Notification.requestPermission()`; reply with the permission after any prompt.
    case requestPermission
    /// `new Notification(...)`; reply whether it was shown.
    case show(PCodeBrowserNotificationContent)
    /// `notification.close()`.
    case close(id: String, tag: String?)

    static let maxIDLength = 64
    static let maxTagLength = 64

    static func parse(_ body: Any) -> Self? {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return nil }
        switch type {
        case "init": return .initialize
        case "request": return .requestPermission
        case "show":
            guard let id = validID(dict["id"]) else { return nil }
            let title = PCodeBrowserNotificationContent.sanitize(
                dict["title"] as? String ?? "", limit: PCodeBrowserNotificationContent.maxTitleLength, multiline: false)
            let body = PCodeBrowserNotificationContent.sanitize(
                dict["body"] as? String ?? "", limit: PCodeBrowserNotificationContent.maxBodyLength, multiline: true)
            guard !title.isEmpty || !body.isEmpty else { return nil }
            return .show(PCodeBrowserNotificationContent(
                id: id, title: title, body: body, tag: tag(dict["tag"]), silent: dict["silent"] as? Bool ?? false))
        case "close":
            guard let id = validID(dict["id"]) else { return nil }
            return .close(id: id, tag: tag(dict["tag"]))
        default: return nil
        }
    }

    /// The shim's ids are short and plain; anything else is not from it.
    static func validID(_ value: Any?) -> String? {
        guard let id = value as? String, !id.isEmpty, id.count <= maxIDLength,
              id.unicodeScalars.allSatisfy(isPlain) else { return nil }
        return id
    }

    /// Tags only name a notification to replace, so anything outside `[A-Za-z0-9_-]` is
    /// dropped. Nil when nothing is left.
    static func tag(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let kept = String(String.UnicodeScalarView(raw.unicodeScalars.filter(isPlain)).prefix(maxTagLength))
        return kept.isEmpty ? nil : kept
    }

    private static func isPlain(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
    }
}

/// A notification a page asked to show, already sanitized.
struct PCodeBrowserNotificationContent: Equatable, Sendable {
    static let maxTitleLength = 120
    static let maxBodyLength = 500

    let id: String
    let title: String
    let body: String
    let tag: String?
    let silent: Bool

    /// Strips control and bidi-override characters (which can make text read differently from
    /// what it is), collapses whitespace (keeping up to one blank line in `multiline` text),
    /// and cuts to `limit` characters with an ellipsis.
    static func sanitize(_ text: String, limit: Int, multiline: Bool) -> String {
        let bidi: ClosedRange<UInt32> = 0x202A...0x202E
        let isolates: ClosedRange<UInt32> = 0x2066...0x2069
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if bidi.contains(value) || isolates.contains(value) || value == 0x200E || value == 0x200F
                || value == 0xFEFF || value == 0x2028 || value == 0x2029 { continue }
            if scalar == "\n" || scalar == "\r" {
                scalars.append(multiline ? "\n" : " ")
            } else if CharacterSet.whitespaces.contains(scalar) {
                scalars.append(" ")
            } else if scalar.properties.generalCategory == .control {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        let lines = String(scalars)
            .components(separatedBy: "\n")
            .map { $0.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ") }
        var kept: [String] = []
        for line in lines where !(line.isEmpty && (kept.last?.isEmpty ?? true)) {
            kept.append(line)
        }
        while kept.last?.isEmpty == true { kept.removeLast() }
        let joined = kept.joined(separator: "\n")
        guard joined.count > limit else { return joined }
        return String(joined.prefix(max(0, limit - 1))).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }
}

/// `Notification.permission` as the page sees it.
enum PCodeBrowserNotificationPermission: String, Sendable {
    case granted
    case denied
    case `default`

    static func state(granted: Bool, allowedOnPage: Bool, deniedOnPage: Bool) -> Self {
        if granted || allowedOnPage { return .granted }
        return deniedOnPage ? .denied : .default
    }
}

/// At most `limit` notifications per `window` seconds, per tab.
struct PCodeBrowserNotificationRateLimiter: Sendable {
    let limit: Int
    let window: TimeInterval
    private var shown: [Date] = []

    init(limit: Int = 5, window: TimeInterval = 15) {
        self.limit = limit
        self.window = window
    }

    mutating func allow(at now: Date = Date()) -> Bool {
        shown.removeAll { now.timeIntervalSince($0) >= window }
        guard shown.count < limit else { return false }
        shown.append(now)
        return true
    }
}

/// Posts page notifications to macOS and routes clicks back to their tab.
@MainActor
final class PCodeBrowserWebNotificationCenter {
    static let shared = PCodeBrowserWebNotificationCenter()

    static let userInfoKey = "pcode_web"
    private static let identifierPrefix = "pcode-web-"

    private final class WeakTab {
        weak var tab: PCodeBrowserTab?
        init(_ tab: PCodeBrowserTab) { self.tab = tab }
    }

    private var tabs: [UUID: WeakTab] = [:]
    private var authorization: Task<Bool, Never>?

    private var center: UNUserNotificationCenter? {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }

    /// macOS asks once whether Pcode may post notifications at all.
    @discardableResult
    func requestAuthorization() async -> Bool {
        guard let center else { return false }
        if let authorization { return await authorization.value }
        let task = Task { @MainActor in
            (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
        authorization = task
        let allowed = await task.value
        authorization = nil // Recheck after changes in System Settings.
        return allowed
    }

    nonisolated static func identifier(tabID: UUID, id: String, tag: String?) -> String {
        identifierPrefix + tabID.uuidString + "-" + (tag.map { "tag-" + $0 } ?? id)
    }

    func post(_ content: PCodeBrowserNotificationContent, origin: String, from tab: PCodeBrowserTab) {
        guard let center else { return }
        tabs = tabs.filter { $0.value.tab != nil }
        tabs[tab.id] = WeakTab(tab)
        let tabID = tab.id
        Task { @MainActor in
            guard await self.requestAuthorization() else { return }
            let note = UNMutableNotificationContent()
            note.title = content.title
            note.subtitle = PCodeBrowserSitePermissionItems.display(origin)
            note.body = content.body
            note.threadIdentifier = origin
            if !content.silent { note.sound = .default }
            note.userInfo = [
                Self.userInfoKey: true, "tab_id": tabID.uuidString, "id": content.id, "origin": origin,
            ]
            let identifier = Self.identifier(tabID: tabID, id: content.id, tag: content.tag)
            try? await center.add(UNNotificationRequest(identifier: identifier, content: note, trigger: nil))
        }
    }

    func close(id: String, tag: String?, tabID: UUID) {
        guard let center else { return }
        let identifier = Self.identifier(tabID: tabID, id: id, tag: tag)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    nonisolated static func isWebNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[userInfoKey] as? Bool == true
    }

    /// The user clicked a page notification: bring its tab forward and tell the page.
    func handleClick(userInfo: [AnyHashable: Any]) {
        NSApp.activate(ignoringOtherApps: true)
        guard let tabID = (userInfo["tab_id"] as? String).flatMap(UUID.init(uuidString:)),
              let tab = tabs[tabID]?.tab, !tab.isClosed
        else { return }
        let id = PCodeBrowserNotificationMessage.validID(userInfo["id"])
        let origin = userInfo["origin"] as? String
        if let workspace = PCodeWorkspaceController.existing?.workspace {
            if let space = workspace.browserRegistry.entries.first(where: { $0.id == tabID })?.spaceID,
               space != workspace.browserRegistry.activeSpaceID {
                workspace.browserRegistry.selectSpace(space)
            }
            workspace.showBrowserTab(tabID)
        }
        guard let view = tab._webView else { return }
        view.window?.makeKeyAndOrderFront(nil)
        guard let id, let origin, tab.mediaPermissionOrigin == origin else { return }
        view.callAsyncJavaScript(
            "const f = window.__pcodeNotificationEvent; if (typeof f === 'function') f(id, 'click');",
            arguments: ["id": id], in: nil, in: .page, completionHandler: nil)
    }
}

extension PCodeBrowserWebNotificationCenter {
    /// Page-world shim, main frame only, at document start (before page scripts).
    static let shimJS = #"""
    (() => {
      if (window.top !== window) return;
      const handlers = window.webkit && window.webkit.messageHandlers;
      const handler = handlers && handlers.pcodeNotifications;
      if (!handler) return;
      const post = (m) => { try { return Promise.resolve(handler.postMessage(m)); } catch (e) { return Promise.reject(e); } };
      let permission = 'default';
      const ready = post({ type: 'init' }).then((p) => { if (typeof p === 'string') permission = p; }, () => {});
      const live = new Map();
      let seq = 0;
      const fire = (n, type) => {
        const event = new Event(type, { cancelable: type === 'click' });
        const handler = n['on' + type];
        if (typeof handler === 'function') { try { handler.call(n, event); } catch (e) { setTimeout(() => { throw e; }); } }
        n.dispatchEvent(event);
      };
      const str = (v) => (v === undefined || v === null ? '' : String(v));
      const Notification = class Notification extends EventTarget {
        constructor(title, options) {
          super();
          if (arguments.length === 0) throw new TypeError("Failed to construct 'Notification': 1 argument required, but only 0 present.");
          const o = options || {};
          const id = 'n' + (++seq) + '_' + Math.random().toString(36).slice(2, 10);
          const fields = {
            title: str(title), body: str(o.body), tag: str(o.tag), icon: str(o.icon), image: str(o.image),
            badge: str(o.badge), lang: str(o.lang), dir: o.dir || 'auto', data: o.data === undefined ? null : o.data,
            silent: o.silent === undefined ? null : !!o.silent, requireInteraction: !!o.requireInteraction,
            renotify: !!o.renotify, timestamp: Date.now(), actions: [],
          };
          for (const k in fields) Object.defineProperty(this, k, { value: fields[k], enumerable: true });
          Object.defineProperty(this, '__pcodeID', { value: id });
          this.onclick = null; this.onshow = null; this.onclose = null; this.onerror = null;
          live.set(id, this);
          if (live.size > 100) live.delete(live.keys().next().value);
          ready.then(() => post({ type: 'show', id, title: fields.title, body: fields.body, tag: fields.tag, silent: !!o.silent }))
            .then((ok) => fire(this, ok ? 'show' : 'error'), () => fire(this, 'error'));
        }
        close() {
          if (!live.delete(this.__pcodeID)) return;
          post({ type: 'close', id: this.__pcodeID, tag: this.tag }).catch(() => {});
          fire(this, 'close');
        }
        static get permission() { return permission; }
        static get maxActions() { return 0; }
        static requestPermission(callback) {
          const result = ready.then(() => post({ type: 'request' })).then(
            (p) => { if (typeof p === 'string') permission = p; return permission; },
            () => permission);
          if (typeof callback === 'function') result.then(callback);
          return result;
        }
      };
      Object.defineProperty(window, 'Notification', { value: Notification, writable: true, configurable: true });
      Object.defineProperty(window, '__pcodeNotificationEvent', {
        value: (id, type) => { const n = live.get(id); if (n && type === 'click') { live.delete(id); fire(n, 'click'); } },
      });
      const permissions = navigator.permissions;
      if (permissions && typeof permissions.query === 'function') {
        const query = permissions.query.bind(permissions);
        permissions.query = (desc) => {
          if (!desc || desc.name !== 'notifications') return query(desc);
          return ready.then(() => {
            const status = new EventTarget();
            Object.defineProperty(status, 'name', { value: 'notifications' });
            Object.defineProperty(status, 'state', { get: () => (permission === 'default' ? 'prompt' : permission) });
            status.onchange = null;
            return status;
          });
        };
      }
    })();
    """#
}
