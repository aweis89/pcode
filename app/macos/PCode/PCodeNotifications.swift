import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

// MARK: - Persisted Attention & Live Notification Models

/// Attention flag persisted at `<session_dir>/<session_id>/attention.json` and
/// drop-box notification event written to `<notification_dir>/<ms>-<id>.json`
/// by `src/pcode/notifications.py` (`notify_user` tool).
struct PCodeSessionAttention: Identifiable, Equatable, Hashable, Codable, Sendable {
    private(set) var id: String
    let sessionID: String
    /// Agent attention kind or an app-generated approval, failed or completed event.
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

    func identified(by fallback: String) -> Self {
        var event = self
        if event.id.isEmpty { event.id = fallback }
        return event
    }

    /// True for kinds that pin the session in Inbox until answered or dismissed.
    var isActionable: Bool { isPersistentAttention || kind == "approval" || kind == "failed" }

    var isPersistentAttention: Bool {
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
        case "failed": return "Failed"
        case "completed": return "Completed"
        case "approval": return "Approval"
        default: return "Needs you"
        }
    }

    static func symbolName(forKind kind: String) -> String {
        switch kind {
        case "question": return "questionmark.circle.fill"
        case "blocked": return "hand.raised.fill"
        case "incomplete": return "exclamationmark.triangle.fill"
        case "info": return "bell.fill"
        case "failed": return "xmark.circle.fill"
        case "completed": return "checkmark.circle.fill"
        case "approval": return "lock.shield.fill"
        default: return "exclamationmark.circle.fill"
        }
    }

    static func tintColor(forKind kind: String) -> Color {
        switch kind {
        case "question": return .orange
        case "blocked": return .red
        case "incomplete": return .yellow
        case "info": return .accentColor
        case "failed": return .red
        case "completed": return .green
        case "approval": return .orange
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

    /// A notification card's header: the project, then the session's title.
    ///
    /// The event's `workspace` is often a worktree (`pcode-d2a8557e`) and its `title`
    /// empty, which named the session by id twice. Prefer the live title and project the
    /// sidebar shows, then the event's title, and only then a short id.
    func cardSource(project: String? = nil, sessionTitle: String? = nil) -> String {
        let session: String
        if let sessionTitle, !PCodeSessionInfo.isPlaceholderTitle(sessionTitle) {
            session = sessionTitle
        } else if !PCodeSessionInfo.isPlaceholderTitle(title) {
            session = title
        } else {
            session = String(sessionID.prefix(8))
        }
        let place = project.flatMap { $0.isEmpty ? nil : $0 } ?? (workspace as NSString).lastPathComponent
        return [place, session].filter { !$0.isEmpty }.joined(separator: " · ")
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
              parsed.isPersistentAttention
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

/// Directory scans run on the watcher queue. Presentation and history live on the main actor.
final class PCodeNotificationWatcher: ObservableObject {
    @Published private(set) var history: [PCodeSessionAttention] = []
    @Published private(set) var readIDs: Set<String> = []
    @Published private(set) var resolvedIDs: Set<String> = []
    @Published private(set) var mutedSessions: Set<String> = []
    /// The Inbox is global, but only the requesting window presents its popover.
    @Published private(set) var historyOwner: ObjectIdentifier?

    @MainActor
    func setHistoryPresented(_ presented: Bool, by workspace: PCodeWorkspace) {
        let owner = ObjectIdentifier(workspace)
        // SwiftUI may deliver the previous popover's dismissal after a handoff.
        if presented || historyOwner == owner { historyOwner = presented ? owner : nil }
    }

    private let native = PCodeNativeNotifications()
    var isForeground: @MainActor () -> Bool = { NSApp.isActive && !NSApp.isHidden }
    @MainActor lazy var postNative: (PCodeSessionAttention) -> Void = native.post
    private var focusObservers: Set<AnyCancellable> = []
    private var escalationCandidates: Set<String> = []
    private var escalation: DispatchWorkItem?
    let escalationDelay: TimeInterval
    private let defaults: UserDefaults
    private var settings: PCodeNotificationSettings { PCodeNotificationSettings(defaults: defaults) }
    private var reminders: [String: DispatchWorkItem] = [:]
    @Published private(set) var activeToasts: [PCodeSessionAttention] = []

    let directory: URL
    /// Called on the main actor whenever a new event arrives (even when no toast is shown).
    var onEvent: ((PCodeSessionAttention) -> Void)?
    var onTraffic: ((PCodeSessionTraffic) -> Void)?
    /// Return true if the user is already looking at this session (suppresses redundant corner toast).
    var isViewingSession: ((String) -> Bool)?
    /// Called on the main actor when the user clicks a native notification or in-app toast.
    var onOpenSession: ((PCodeSessionAttention) -> Void)?
    var onSendReply: (@MainActor (PCodeSessionAttention, String, Bool) async -> Bool)?
    var onPeek: ((PCodeSessionAttention) -> Void)?
    /// The session's project and current title as the sidebar shows them, for card headers
    /// (`PCodeSessionAttention.cardSource`); nil parts fall back to the event's own fields.
    var sessionLabel: (@MainActor (String) -> (project: String?, title: String?))?

    private let queue = DispatchQueue(label: "com.pcode.notifications.watcher", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private var seenIDs: Set<String> = []
    private var dismissTimers: [String: DispatchWorkItem] = [:]
    private var hoveredToastIDs: Set<String> = []
    private let startTime: Date
    private var scanned: [String: PCodeJournalStamp] = [:]
    private var directoryStamp: PCodeJournalStamp?
    private var lastScan = Date.distantPast

    init(directory: URL = PCodeSessionAttention.notificationRoot(), defaults: UserDefaults = .standard,
         escalationDelay: TimeInterval = 60) {
        self.escalationDelay = escalationDelay
        self.defaults = defaults
        self.directory = directory
        // Ignore stale events written before this launch (keep a 2s grace window for races).
        self.startTime = Date().addingTimeInterval(-2.0)
    }

    deinit {
        // Cancel sources/timers directly without capturing `[weak self]` (ObjC traps on weak self in deinit).
        let source = dirSource
        let timer = pollTimer
        let timers = dismissTimers
        source?.cancel()
        timer?.cancel()
        escalation?.cancel()
        for work in timers.values { work.cancel() }
        for work in reminders.values { work.cancel() }
    }

    @MainActor
    func start() {
        native.onOpen = { [weak self] event in self?.open(event) }
        native.onReply = { [weak self] event, answer in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !(await self.reply(event, answer: answer)) { self.open(event) }
            }
        }
        native.isForeground = { [weak self] in self?.isForeground() ?? true }
        native.start()
        focusObservers.removeAll()
        for name in [NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] note in
                    self?.focusChanged()
                    if note.name == NSApplication.didBecomeActiveNotification { self?.scanDirectoryNow() }
                }
                .store(in: &focusObservers)
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.openDirectorySourceIfNeeded()
            self.scanDirectory(seeding: true)
            self.startPollTimer()
        }
    }

    @MainActor
    func stop() {
        native.stop()
        focusObservers.removeAll()
        escalation?.cancel()
        escalation = nil
        escalationCandidates.removeAll()
        for work in reminders.values { work.cancel() }
        reminders.removeAll()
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

    /// Count a continuous minute away, not a minute since the original toast.
    /// Only foreground cards qualify: background arrivals already got a native alert.
    @MainActor
    func focusChanged() {
        if isForeground() {
            escalation?.cancel()
            escalation = nil
            return
        }
        guard escalation == nil, !escalationCandidates.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.escalation = nil
            guard !self.isForeground() else { return }
            let ids = self.escalationCandidates
            self.escalationCandidates.removeAll()
            let preferences = self.settings
            guard preferences.native else { return }
            for event in self.history where ids.contains(event.id) && preferences.allows(event.kind)
                && !self.readIDs.contains(event.id) && !self.resolvedIDs.contains(event.id)
                && !self.replyingIDs.contains(event.id) && self.reminders[event.id] == nil {
                self.postNative(event)
            }
        }
        escalation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + escalationDelay, execute: work)
    }

    @MainActor
    func acknowledge(sessionID: String) {
        for event in history where event.sessionID == sessionID && !readIDs.contains(event.id) {
            readIDs.insert(event.id)
            escalationCandidates.remove(event.id)
        }
    }

    @MainActor
    func closeCard(id: String) {
        escalationCandidates.remove(id)
        dismissToast(id: id)
    }

    @MainActor
    func deliver(_ event: PCodeSessionAttention, isAppActive: Bool? = nil) {
        guard !history.contains(where: { $0.id == event.id }) else { return }
        if event.isPersistentAttention && !event.sessionID.isEmpty {
            // Only one attention.json can be current. Old suggestions must not answer a new question.
            if let old = history.first(where: { $0.sessionID == event.sessionID && $0.isPersistentAttention }) {
                resolve(sessionID: old.sessionID, id: old.id)
            }
        }
        onEvent?(event)
        history.insert(event, at: 0)
        // Keep notification text in memory only. Never evict an outstanding reminder.
        if history.count > 100, let index = history.lastIndex(where: {
            $0.id != event.id && reminders[$0.id] == nil && (!$0.isActionable || resolvedIDs.contains($0.id))
        }) {
            let old = history.remove(at: index)
            readIDs.remove(old.id)
            resolvedIDs.remove(old.id)
            dismissToast(id: old.id)
        }
        present(event, active: isAppActive ?? isForeground())
    }

    @MainActor
    private func present(_ event: PCodeSessionAttention, active: Bool) {
        guard settings.allows(event.kind), event.isActionable || !mutedSessions.contains(event.sessionID) else {
            readIDs.insert(event.id)
            return
        }
        let viewed = active && !event.sessionID.isEmpty && isViewingSession?(event.sessionID) == true
        if viewed { readIDs.insert(event.id) }
        let preferences = settings
        if preferences.native && (!active || !preferences.backgroundOnly) { postNative(event) }
        guard active, preferences.inApp, !viewed || event.kind == "info" else { return }
        if preferences.native && preferences.backgroundOnly && event.isActionable {
            escalationCandidates.insert(event.id)
        }
        if settings.groupBySession && !event.sessionID.isEmpty {
            for old in activeToasts where old.sessionID == event.sessionID && !hoveredToastIDs.contains(old.id) {
                if old.isActionable && !event.isActionable { return }
                dismissToast(id: old.id)
            }
        }
        activeToasts.insert(event, at: 0)
        scheduleAutoDismiss(id: event.id, delay: settings.duration(for: event.kind))
    }

    @MainActor
    func markAllRead() {
        readIDs = Set(history.map(\.id))
        escalationCandidates.removeAll()
    }

    @MainActor
    func open(_ event: PCodeSessionAttention) {
        historyOwner = nil
        readIDs.insert(event.id)
        dismissToast(id: event.id)
        native.remove(event)
        onOpenSession?(event)
    }

    @MainActor
    func peek(_ event: PCodeSessionAttention) {
        historyOwner = nil
        readIDs.insert(event.id)
        onPeek?(event)
    }

    @Published private(set) var replyingIDs: Set<String> = []

    @MainActor
    func reply(_ event: PCodeSessionAttention, answer: String, inline: Bool = false) async -> Bool {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, event.isPersistentAttention, !resolvedIDs.contains(event.id),
              let onSendReply, replyingIDs.insert(event.id).inserted else { return false }
        defer { replyingIDs.remove(event.id) }
        guard await onSendReply(event, text, inline) else { return false }
        resolve(sessionID: event.sessionID, id: event.id)
        if activeToasts.contains(where: { $0.id == event.id }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.dismissToast(id: event.id) }
        }
        return true
    }

    @MainActor
    func resolve(sessionID: String, id: String? = nil) {
        guard !sessionID.isEmpty else { return }
        for event in history where event.sessionID == sessionID && (id == nil || event.id == id) && !resolvedIDs.contains(event.id) {
            escalationCandidates.remove(event.id)
            resolvedIDs.insert(event.id)
            readIDs.insert(event.id)
            reminders.removeValue(forKey: event.id)?.cancel()
            native.remove(event)
            if !replyingIDs.contains(event.id) { dismissToast(id: event.id) }
        }
    }

    @MainActor
    func snooze(_ event: PCodeSessionAttention, minutes: Int) {
        guard !resolvedIDs.contains(event.id) else { return }
        closeCard(id: event.id)
        native.remove(event)
        readIDs.insert(event.id)
        reminders.removeValue(forKey: event.id)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reminders.removeValue(forKey: event.id)
            self.readIDs.remove(event.id)
            self.present(event, active: self.isForeground())
        }
        reminders[event.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(minutes * 60), execute: work)
    }

    @MainActor
    func toggleMute(_ event: PCodeSessionAttention) {
        guard !event.sessionID.isEmpty else { return }
        if mutedSessions.remove(event.sessionID) == nil {
            mutedSessions.insert(event.sessionID)
            for toast in activeToasts where toast.sessionID == event.sessionID && !toast.isActionable {
                dismissToast(id: toast.id)
            }
        }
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

    // MARK: Filesystem Watcher

    // Keep the fallback below the six-second lifetime of traffic cues. A single
    // directory stat catches missed atomic writes without enumerating old files.
    private func schedulePoll() {
        let delay: TimeInterval = dirSource == nil ? 2 : 4
        pollTimer?.schedule(deadline: .now() + delay, leeway: .milliseconds(300))
    }

    private func currentStamp() -> PCodeJournalStamp? {
        var st = stat()
        guard lstat(directory.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return PCodeJournalStamp(stat: st)
    }

    private func startPollTimer() {
        guard pollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.openDirectorySourceIfNeeded()
            if self.dirSource == nil || self.directoryStamp != self.currentStamp() || abs(self.lastScan.timeIntervalSinceNow) >= 30 {
                self.scanDirectory()
            }
            self.schedulePoll()
        }
        pollTimer = timer
        schedulePoll()
        timer.resume()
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
                self.openDirectorySourceIfNeeded()
                self.schedulePoll()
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

    private func scanDirectory(seeding: Bool = false) {
        guard let stamp = currentStamp() else { return }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        let sorted = urls
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var fresh: [PCodeSessionAttention] = []
        var next: [String: PCodeJournalStamp] = [:]
        for url in sorted {
            let name = url.lastPathComponent
            guard let stamp = PCodeJournalStamp(path: url.path) else { continue }
            if scanned[name] == stamp {
                next[name] = stamp
                continue
            }
            let modified = Double(stamp.mtimeSec) + Double(stamp.mtimeNsec) / 1e9
            let stale = seeding && modified < startTime.timeIntervalSince1970
            if name.hasSuffix(".traffic.json") {
                guard let data = try? Data(contentsOf: url),
                      let event = try? JSONDecoder().decode(PCodeSessionTraffic.self, from: data)
                else { continue }
                next[name] = stamp
                guard seenIDs.insert(name).inserted, !stale else { continue }
                DispatchQueue.main.async { [weak self] in self?.onTraffic?(event) }
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? JSONDecoder().decode(PCodeSessionAttention.self, from: data),
                  !parsed.message.isEmpty
            else { continue }
            next[name] = stamp
            let key = parsed.id.isEmpty ? name : parsed.id
            guard seenIDs.insert(key).inserted, !stale else { continue }
            fresh.append(parsed.identified(by: key))
        }
        scanned = next
        directoryStamp = next.count == sorted.count ? stamp : nil
        lastScan = Date()
        guard !fresh.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for event in fresh {
                self.deliver(event)
            }
        }
    }
}

// MARK: - Inline Session Attention Banner

/// Observes the attention store + pane session ID so the inline banner
/// appears and clears immediately without re-rendering unrelated panes.
struct PCodeSessionAttentionHost: View {
    @ObservedObject private var attentionStore: PCodeSessionAttentionStore
    @ObservedObject var pane: PCodeSessionPane

    init(workspace: PCodeWorkspace, pane: PCodeSessionPane) {
        attentionStore = workspace.resources.attention
        self.pane = pane
    }

    var body: some View {
        if let sid = pane.sessionID,
           !sid.isEmpty,
           let attention = attentionStore.event(for: sid)
        {
            PCodeSessionAttentionBanner(
                attention: attention,
                onSelectOption: { option in
                    Task { _ = await attentionStore.notificationWatcher.reply(attention, answer: option, inline: true) }
                },
                onDismiss: {
                    if attentionStore.event(for: sid)?.id == attention.id { attentionStore.dismiss(sid) }
                }
            )
        }
    }
}

/// Persistent, dismissible banner shown inside a session pane when `notify_user`
/// flagged it as needing attention, with one-click suggested answer buttons.
struct PCodeSessionAttentionBanner: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let attention: PCodeSessionAttention
    let onSelectOption: (String) -> Void
    let onDismiss: () -> Void

    private var isDark: Bool {
        !NSColor(surfaceColors.background).isLightColor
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
                        Text(attention.question.isEmpty ? attention.message : attention.question)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !attention.question.isEmpty && attention.question != attention.message {
                        Text(attention.message)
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
