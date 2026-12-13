import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI
import UserNotifications

// MARK: - Persisted Attention & Live Notification Models

/// Attention flag persisted at `<session_dir>/<session_id>/attention.json` and
/// drop-box notification event written to `<notification_dir>/<ms>-<id>.json`
/// by `src/pcode/notifications.py` (`notify_user` tool).
struct PCodeSessionAttention: Identifiable, Equatable, Hashable, Codable, Sendable {
    let id: String
    let sessionID: String
    /// One of `"question"`, `"blocked"`, `"incomplete"`, or `"info"`.
    let kind: String
    let message: String
    let question: String
    let options: [String]
    let workspace: String
    let title: String
    let createdAt: String

    private enum CodingKeys: String, CodingKey {
        case id
        case sessionID = "session_id"
        case kind
        case message
        case question
        case options
        case workspace
        case title
        case createdAt = "created_at"
    }

    init(
        id: String,
        sessionID: String,
        kind: String,
        message: String,
        question: String = "",
        options: [String] = [],
        workspace: String = "",
        title: String = "",
        createdAt: String = ""
    ) {
        self.id = id
        self.sessionID = sessionID
        self.kind = kind
        self.message = message
        self.question = question
        self.options = options
        self.workspace = workspace
        self.title = title
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "question"
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        workspace = try c.decodeIfPresent(String.self, forKey: .workspace) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }

    /// True for kinds that pin the session in Inbox until answered or dismissed.
    var isActionable: Bool {
        kind == "question" || kind == "blocked" || kind == "incomplete"
    }

    var label: String { Self.label(forKind: kind) }
    var symbolName: String { Self.symbolName(forKind: kind) }
    var tintColor: Color { Self.tintColor(forKind: kind) }

    /// How each kind reads, by name, glyph and colour. The sidebar status mark, the
    /// board and the banners all draw from these, so a kind looks the same everywhere.
    static func label(forKind kind: String) -> String {
        switch kind {
        case "question": return "Question"
        case "blocked": return "Blocked"
        case "incomplete": return "Incomplete"
        case "info": return "Notice"
        default: return "Needs you"
        }
    }

    static func symbolName(forKind kind: String) -> String {
        switch kind {
        case "question": return "questionmark.circle.fill"
        case "blocked": return "hand.raised.fill"
        case "incomplete": return "exclamationmark.triangle.fill"
        case "info": return "bell.fill"
        default: return "exclamationmark.circle.fill"
        }
    }

    static func tintColor(forKind kind: String) -> Color {
        switch kind {
        case "question": return .orange
        case "blocked": return .red
        case "incomplete": return .yellow
        case "info": return .accentColor
        default: return .orange
        }
    }

    /// The status mark's tooltip and accessibility label: the kind, then what was said.
    var statusHelp: String {
        summaryLine.isEmpty ? label : "\(label): \(summaryLine)"
    }

    /// Compact one-line summary for cards and tooltips.
    var summaryLine: String {
        if !question.isEmpty && question != message {
            return "\(message) — \(question)"
        }
        return message
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if !workspace.isEmpty {
            let last = (workspace as NSString).lastPathComponent
            if !last.isEmpty { return last }
        }
        return "Agent session"
    }

    static let attentionFilename = "attention.json"

    static func notificationRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let dir = environment["PCODE_NOTIFICATION_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
        }
        let state = environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return URL(fileURLWithPath: state, isDirectory: true).appendingPathComponent("pcode/notifications", isDirectory: true)
    }

    static func isSafeSessionID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && !trimmed.contains("\0")
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("..")
    }

    static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func attentionURL(sessionID: String, root: URL = PCodeSessionInfo.root) -> URL? {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeSessionID(trimmed) else { return nil }
        let dir = root.appendingPathComponent(trimmed, isDirectory: true)
        guard !isSymlink(dir) else { return nil }
        let file = dir.appendingPathComponent(attentionFilename, isDirectory: false)
        guard !isSymlink(file) else { return nil }
        return file
    }

    static func load(sessionID: String, root: URL = PCodeSessionInfo.root) -> PCodeSessionAttention? {
        guard let url = attentionURL(sessionID: sessionID, root: root),
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(PCodeSessionAttention.self, from: data),
              !parsed.message.isEmpty,
              parsed.isActionable
        else { return nil }
        return parsed
    }

    /// Scan `attention.json` for a batch of session IDs off the main thread.
    static func loadBatch(
        sessionIDs: [String],
        root: URL = PCodeSessionInfo.root
    ) -> [String: PCodeSessionAttention] {
        var result: [String: PCodeSessionAttention] = [:]
        let rootPath = root.path
        let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        for sid in sessionIDs where result[sid] == nil {
            let trimmed = sid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSafeSessionID(trimmed) else { continue }
            // Almost no session has an attention file: one lstat rules it out, where
            // `load` spends two symlink checks and a failed open on each of them.
            // An intermediate symlinked session dir is still rejected by `load`.
            var st = stat()
            guard lstat(base + trimmed + "/" + attentionFilename, &st) == 0,
                  (st.st_mode & S_IFMT) != S_IFLNK
            else { continue }
            if let attn = load(sessionID: trimmed, root: root) {
                result[sid] = attn
            }
        }
        return result
    }

    @discardableResult
    static func clear(sessionID: String, root: URL = PCodeSessionInfo.root) -> Bool {
        guard let url = attentionURL(sessionID: sessionID, root: root) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    func serializedPayload() -> [String: Any] {
        [
            "id": id,
            "kind": kind,
            "message": message,
            "question": question,
            "options": options,
            "created_at": createdAt,
        ]
    }
}

/// Ephemeral sidebar traffic only. No prompt, reply, project or title crosses this channel.
struct PCodeSessionTraffic: Decodable {
    enum Operation: String, Decodable {
        case ask = "ask_host", send = "send_to_host", start = "start_session"
    }

    struct Cue: Equatable {
        let outgoing: Bool
        let operation: Operation
        let expires: Date

        var help: String {
            switch operation {
            case .ask: return outgoing ? "Asked another session" : "Received a question from another session"
            case .send: return outgoing ? "Sent a message to another session" : "Received a message from another session"
            case .start: return outgoing ? "Started another session" : "Started by another session"
            }
        }
    }

    let source: String
    let target: String
    let operation: Operation
    let timestamp: TimeInterval

    func cues(now: Date) -> [String: Cue] {
        let sent = Date(timeIntervalSince1970: timestamp)
        let expires = sent.addingTimeInterval(6)
        guard sent <= now, now < expires, !source.isEmpty, !target.isEmpty, source != target else { return [:] }
        return [source: Cue(outgoing: true, operation: operation, expires: expires),
                target: Cue(outgoing: false, operation: operation, expires: expires)]
    }
}

// MARK: - Native macOS + In-App Notification Watcher

/// Watches `<state>/pcode/notifications` for `notify_user` events and routes each
/// new notification to either:
/// - a native macOS `UNUserNotificationCenter` alert when Pcode.app is in the background, or
/// - an interactive in-app toast overlay when Pcode.app is frontmost.
final class PCodeNotificationWatcher: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var activeToasts: [PCodeSessionAttention] = []

    let directory: URL
    /// Called on the main actor whenever a new event arrives (even when no toast is shown).
    var onEvent: ((PCodeSessionAttention) -> Void)?
    var onTraffic: ((PCodeSessionTraffic) -> Void)?
    /// Return true if the user is already looking at this session (suppresses redundant corner toast).
    var isViewingSession: ((String) -> Bool)?
    /// Called on the main actor when the user clicks a native notification or in-app toast.
    var onOpenSession: ((PCodeSessionAttention) -> Void)?
    /// Called on the main actor when the user clicks a one-click suggested answer on a toast.
    var onReplyOption: ((PCodeSessionAttention, String) -> Void)?

    private let queue = DispatchQueue(label: "com.pcode.notifications.watcher", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private var seenIDs: Set<String> = []
    private var dismissTimers: [String: DispatchWorkItem] = [:]
    private var hoveredToastIDs: Set<String> = []
    private let startTime: Date
    private var requestedNativeAuth = false
    /// Existing `UNUserNotificationCenter.delegate` (Ghostty's AppDelegate), chained so
    /// Ghostty's OSC 9/777 terminal notifications keep working alongside `notify_user`.
    private weak var previousNotificationDelegate: (any UNUserNotificationCenterDelegate)?

    private static let maxVisibleToasts = 3
    private static let toastDuration: TimeInterval = 10.0
    private static let pollInterval: TimeInterval = 2.0

    private static var canUseNativeNotifications: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            && Bundle.main.bundleIdentifier != nil
    }

    init(directory: URL = PCodeSessionAttention.notificationRoot()) {
        self.directory = directory
        // Ignore stale events written before this launch (keep a 2s grace window for races).
        self.startTime = Date().addingTimeInterval(-2.0)
        super.init()
    }

    deinit {
        // Cancel sources/timers directly without capturing `[weak self]` (ObjC traps on weak self in deinit).
        let source = dirSource
        let timer = pollTimer
        let timers = dismissTimers
        source?.cancel()
        timer?.cancel()
        for work in timers.values { work.cancel() }
    }

    private func installNotificationDelegateIfNeeded() {
        guard Self.canUseNativeNotifications else { return }
        let center = UNUserNotificationCenter.current()
        if center.delegate !== self {
            previousNotificationDelegate = center.delegate
            center.delegate = self
        }
    }

    func start() {
        installNotificationDelegateIfNeeded()
        queue.async { [weak self] in
            guard let self else { return }
            self.seedExisting()
            self.openDirectorySourceIfNeeded()
            self.startPollTimer()
        }
    }

    func stop() {
        if Self.canUseNativeNotifications {
            let center = UNUserNotificationCenter.current()
            if center.delegate === self {
                center.delegate = previousNotificationDelegate
            }
            previousNotificationDelegate = nil
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.dirSource?.cancel()
            self.dirSource = nil
            self.pollTimer?.cancel()
            self.pollTimer = nil
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for work in self.dismissTimers.values { work.cancel() }
            self.dismissTimers.removeAll()
            self.hoveredToastIDs.removeAll()
        }
    }

    @MainActor
    func dismissToast(id: String) {
        dismissTimers.removeValue(forKey: id)?.cancel()
        hoveredToastIDs.remove(id)
        activeToasts.removeAll { $0.id == id }
    }

    @MainActor
    func setToastHovered(id: String, hovered: Bool) {
        if hovered {
            hoveredToastIDs.insert(id)
            dismissTimers.removeValue(forKey: id)?.cancel()
        } else {
            hoveredToastIDs.remove(id)
            if activeToasts.contains(where: { $0.id == id }) {
                scheduleAutoDismiss(id: id, delay: 4.0)
            }
        }
    }

    /// Inject a notification directly (used by unit tests and debug tooling).
    @MainActor
    func deliver(_ event: PCodeSessionAttention, isAppActive: Bool? = nil) {
        onEvent?(event)
        let active = isAppActive ?? NSApp.isActive
        if active {
            // Actionable kinds already show the inline banner inside the active session;
            // non-actionable `info` notices have no banner, so still show a toast.
            if event.isActionable, !event.sessionID.isEmpty, isViewingSession?(event.sessionID) == true {
                return
            }
            enqueueToast(event)
        } else {
            postNativeNotification(event)
        }
    }

    @MainActor
    private func enqueueToast(_ event: PCodeSessionAttention) {
        let replaced = activeToasts.filter {
            $0.id == event.id || (!event.sessionID.isEmpty && $0.sessionID == event.sessionID)
        }
        for old in replaced {
            dismissTimers.removeValue(forKey: old.id)?.cancel()
            hoveredToastIDs.remove(old.id)
        }
        activeToasts.removeAll {
            $0.id == event.id || (!event.sessionID.isEmpty && $0.sessionID == event.sessionID)
        }
        activeToasts.insert(event, at: 0)
        if activeToasts.count > Self.maxVisibleToasts {
            let dropped = activeToasts.removeLast()
            dismissTimers.removeValue(forKey: dropped.id)?.cancel()
            hoveredToastIDs.remove(dropped.id)
        }
        scheduleAutoDismiss(id: event.id, delay: Self.toastDuration)
    }

    @MainActor
    private func scheduleAutoDismiss(id: String, delay: TimeInterval) {
        dismissTimers.removeValue(forKey: id)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.hoveredToastIDs.contains(id) else { return }
            self.dismissToast(id: id)
        }
        dismissTimers[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func postNativeNotification(_ event: PCodeSessionAttention) {
        guard Self.canUseNativeNotifications else { return }
        installNotificationDelegateIfNeeded()
        let center = UNUserNotificationCenter.current()
        let send = {
            let content = UNMutableNotificationContent()
            content.title = "\(event.displayTitle) · \(event.label)"
            content.body = event.summaryLine
            content.sound = .default
            content.userInfo = [
                "pcode_notify": true,
                "id": event.id,
                "session_id": event.sessionID,
                "workspace": event.workspace,
                "kind": event.kind,
                "message": event.message,
                "question": event.question,
                "title": event.title,
            ]
            let requestID = event.id.isEmpty ? UUID().uuidString : "pcode-notify-\(event.id)"
            let request = UNNotificationRequest(identifier: requestID, content: content, trigger: nil)
            center.add(request, withCompletionHandler: nil)
        }
        if !requestedNativeAuth {
            requestedNativeAuth = true
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                if granted { send() }
            }
        } else {
            send()
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let info = notification.request.content.userInfo
        if (info["pcode_notify"] as? Bool) == true {
            // When frontmost, the custom in-app toast handles display cleanly.
            completionHandler([])
            return
        }
        if let previous = previousNotificationDelegate,
           previous.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)))
        {
            previous.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
            return
        }
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        guard (info["pcode_notify"] as? Bool) == true else {
            if let previous = previousNotificationDelegate,
               previous.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:)))
            {
                previous.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
                return
            }
            completionHandler()
            return
        }
        let event = PCodeSessionAttention(
            id: (info["id"] as? String) ?? "",
            sessionID: (info["session_id"] as? String) ?? "",
            kind: (info["kind"] as? String) ?? "question",
            message: (info["message"] as? String) ?? "",
            question: (info["question"] as? String) ?? "",
            workspace: (info["workspace"] as? String) ?? "",
            title: (info["title"] as? String) ?? ""
        )
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.onOpenSession?(event)
            completionHandler()
        }
    }

    // MARK: Filesystem Watcher

    private func seedExisting() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls where url.pathExtension == "json" {
            if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = values.contentModificationDate,
               modified >= startTime
            {
                continue
            }
            if let data = try? Data(contentsOf: url),
               let parsed = try? JSONDecoder().decode(PCodeSessionAttention.self, from: data),
               !parsed.id.isEmpty
            {
                seenIDs.insert(parsed.id)
            } else {
                seenIDs.insert(url.lastPathComponent)
            }
        }
    }

    private func startPollTimer() {
        guard pollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.pollInterval, repeating: Self.pollInterval, leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.openDirectorySourceIfNeeded()
            self.scanDirectory()
        }
        timer.resume()
        pollTimer = timer
    }

    private func openDirectorySourceIfNeeded() {
        guard dirSource == nil else { return }
        let fd = Darwin.open(directory.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: queue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            if let flags = source?.data, !flags.isDisjoint(with: [.delete, .rename]) {
                source?.cancel()
                self.dirSource = nil
            }
            self.scanDirectory()
        }
        source.setCancelHandler { Darwin.close(fd) }
        source.resume()
        dirSource = source
    }

    func scanDirectoryNow() {
        queue.async { [weak self] in
            self?.scanDirectory()
        }
    }

    private func scanDirectory() {
        guard !PCodeSessionAttention.isSymlink(directory) else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let sorted = urls
            .filter { $0.pathExtension == "json" && !PCodeSessionAttention.isSymlink($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var fresh: [PCodeSessionAttention] = []
        for url in sorted {
            if url.lastPathComponent.hasSuffix(".traffic.json") {
                guard seenIDs.insert(url.lastPathComponent).inserted,
                      let data = try? Data(contentsOf: url),
                      let event = try? JSONDecoder().decode(PCodeSessionTraffic.self, from: data)
                else { continue }
                DispatchQueue.main.async { [weak self] in self?.onTraffic?(event) }
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? JSONDecoder().decode(PCodeSessionAttention.self, from: data),
                  !parsed.message.isEmpty
            else { continue }
            let key = parsed.id.isEmpty ? url.lastPathComponent : parsed.id
            guard seenIDs.insert(key).inserted else { continue }
            fresh.append(parsed)
        }
        guard !fresh.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for event in fresh {
                self.deliver(event)
            }
        }
    }
}

// MARK: - In-App Notification Toast Stack

/// Floating top-right clickable notification cards shown when Pcode.app is frontmost.
struct PCodeInAppNotificationOverlay: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var watcher: PCodeNotificationWatcher
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isDark: Bool {
        !NSColor(ghostty.config.backgroundColor).isLightColor
    }

    private var cardBackground: Color {
        let base = NSColor(ghostty.config.backgroundColor)
        let tint: NSColor = isDark ? .white : .black
        let fraction: CGFloat = isDark ? 0.07 : 0.025
        return Color(nsColor: base.blended(withFraction: fraction, of: tint) ?? base)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Spacer(minLength: 0)
            ForEach(watcher.activeToasts) { event in
                PCodeInAppNotificationCard(
                    event: event,
                    background: cardBackground,
                    borderColor: ghostty.config.splitDividerColor,
                    isDark: isDark,
                    onOpen: {
                        watcher.dismissToast(id: event.id)
                        watcher.onOpenSession?(event)
                    },
                    onSelectOption: { option in
                        watcher.dismissToast(id: event.id)
                        watcher.onReplyOption?(event, option)
                    },
                    onDismiss: {
                        watcher.dismissToast(id: event.id)
                    },
                    onHover: { hovered in
                        watcher.setToastHovered(id: event.id, hovered: hovered)
                    }
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(.bottom, 16)
        .padding(.trailing, 14)
        .animation(
            PCodeMotion.panel(reduceMotion: reduceMotion),
            value: watcher.activeToasts.map(\.id)
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

private struct PCodeInAppNotificationCard: View {
    let event: PCodeSessionAttention
    let background: Color
    let borderColor: Color
    let isDark: Bool
    let onOpen: () -> Void
    let onSelectOption: (String) -> Void
    let onDismiss: () -> Void
    let onHover: (Bool) -> Void

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: event.symbolName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(event.tintColor)
                Text(event.displayTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(event.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(event.tintColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(event.tintColor.opacity(0.14), in: Capsule())
                Spacer(minLength: 4)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss notification")
            }

            Text(event.message)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if !event.question.isEmpty && event.question != event.message {
                Text(event.question)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !event.options.isEmpty {
                PCodeOptionChipWrap(options: event.options, tint: event.tintColor, onSelect: onSelectOption)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 340, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    hovering ? event.tintColor.opacity(0.6) : borderColor.opacity(0.9),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(isDark ? 0.45 : 0.16), radius: 14, x: 0, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture(perform: onOpen)
        .onHover { inside in
            hovering = inside
            onHover(inside)
        }
    }
}

// MARK: - Inline Session Attention Banner

/// Observes workspace attention state + pane session ID so the inline banner
/// appears and clears immediately without re-rendering unrelated panes.
struct PCodeSessionAttentionHost: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var pane: PCodeSessionPane

    var body: some View {
        if let sid = pane.sessionID,
           !sid.isEmpty,
           let attention = workspace.attention(for: sid)
        {
            PCodeSessionAttentionBanner(
                attention: attention,
                onSelectOption: { option in
                    workspace.replyToSessionAttention(
                        sessionID: sid,
                        workspacePath: attention.workspace,
                        answer: option
                    )
                },
                onDismiss: {
                    workspace.dismissAttention(for: sid)
                }
            )
        }
    }
}

/// Persistent, dismissible banner shown inside a session pane when `notify_user`
/// flagged it as needing attention, with one-click suggested answer buttons.
struct PCodeSessionAttentionBanner: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let attention: PCodeSessionAttention
    let onSelectOption: (String) -> Void
    let onDismiss: () -> Void

    private var isDark: Bool {
        !NSColor(ghostty.config.backgroundColor).isLightColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: attention.symbolName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(attention.tintColor)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(attention.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(attention.tintColor)
                        Text(attention.message)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !attention.question.isEmpty && attention.question != attention.message {
                        Text(attention.question)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss attention flag")
            }

            if !attention.options.isEmpty {
                PCodeOptionChipWrap(
                    options: attention.options,
                    tint: attention.tintColor,
                    onSelect: onSelectOption
                )
                .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(attention.tintColor.opacity(isDark ? 0.12 : 0.09))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(attention.tintColor.opacity(0.28))
                .frame(height: 1)
        }
    }
}

/// Wrapping flow layout for chips, so every one stays visible: the one-click suggested
/// answers here, and the names on the Files tab's start page.
struct PCodeChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let childProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for view in subviews {
            let raw = view.sizeThatFits(childProposal)
            let width = maxWidth.isFinite ? min(raw.width, maxWidth) : raw.width
            if x > 0 && x + width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += width + spacing
            usedWidth = max(usedWidth, min(x - spacing, maxWidth))
            rowHeight = max(rowHeight, raw.height)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        let childProposal = ProposedViewSize(width: maxWidth, height: nil)
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let raw = view.sizeThatFits(childProposal)
            let width = min(raw.width, maxWidth)
            if x > bounds.minX && x + width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(
                at: CGPoint(x: x, y: y),
                proposal: ProposedViewSize(width: width, height: raw.height)
            )
            x += width + spacing
            rowHeight = max(rowHeight, raw.height)
        }
    }
}

/// Wrapping row of one-click suggested answer buttons.
private struct PCodeOptionChipWrap: View {
    let options: [String]
    let tint: Color
    let onSelect: (String) -> Void

    var body: some View {
        PCodeChipFlowLayout(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    onSelect(option)
                } label: {
                    HStack(spacing: 4) {
                        Text(option)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 10))
                            .opacity(0.75)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(tint.opacity(0.16), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(tint.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Reply with \"\(option)\"")
            }
        }
    }
}
