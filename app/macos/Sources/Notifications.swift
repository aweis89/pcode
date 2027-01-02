import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

// MARK: - Persisted Attention & Live Notification Models

/// Attention flag persisted at `<session_dir>/<session_id>/attention.json` and
/// drop-box notification event written to `<notification_dir>/<ms>-<id>.json`
/// by `src/pcode/notifications.py` (`ask_user` and `notify_user` tools).
struct SessionAttention: Identifiable, Equatable, Hashable, Codable, Sendable {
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
    /// What `ask_user` asked; empty for other kinds.
    let questions: [AskedQuestion]
    let toolCallID: String?
    var sentAnswers: [Int: AnsweredQuestion]

    var isPartial: Bool { !sentAnswers.isEmpty && sentAnswers.count < questions.count }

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
        case questions
        case toolCallID = "tool_call_id"
        case sentAnswers = "sent_answers"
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
        createdAt: String = "",
        questions: [AskedQuestion] = [],
        toolCallID: String? = nil,
        sentAnswers: [Int: AnsweredQuestion] = [:]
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
        self.questions = questions
        self.toolCallID = toolCallID
        self.sentAnswers = sentAnswers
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
        // The one-line fields still say what is wanted if these can't be read.
        questions = (try? c.decodeIfPresent([AskedQuestion].self, forKey: .questions)) ?? []
        toolCallID = try c.decodeIfPresent(String.self, forKey: .toolCallID)
        sentAnswers = try c.decodeIfPresent([Int: AnsweredQuestion].self, forKey: .sentAnswers) ?? [:]
    }

    func identified(by fallback: String) -> Self {
        var event = self
        if event.id.isEmpty { event.id = fallback }
        return event
    }

    /// True for kinds that pin the session in Inbox until answered or dismissed.
    var isActionable: Bool { isPersistentAttention || kind == "approval" || kind == "failed" }

    var isPersistentAttention: Bool {
        [Self.handover, "question", "blocked", "incomplete"].contains(kind)
    }

    /// The agent waits for the user in its live browser (`browser_request_human`).
    static let handover = "handover"

    /// The questions to put to the user, one or more for a `question`.
    var asks: [AskedQuestion] {
        guard kind == "question" else { return [] }
        if !questions.isEmpty { return questions }
        return [AskedQuestion(question.isEmpty ? message : question, options: options.map { .init($0) })]
    }

    /// Why the agent is asking, unless that only repeats the questions.
    var questionContext: String? {
        let asks = asks
        let topics = asks.map { $0.header.isEmpty ? $0.question : $0.header }.joined(separator: ", ")
        // The question itself, which pcode cuts shorter here than in `questions`.
        let repeats = asks.count == 1 && asks[0].question.hasPrefix(message)
        return message.isEmpty || message == topics || repeats ? nil : message
    }

    var label: String { Self.label(forKind: kind) }
    var symbolName: String { Self.symbolName(forKind: kind) }
    var tintColor: Color { Self.tintColor(forKind: kind) }

    /// How each kind reads, by name, glyph and colour. The sidebar status mark, the
    /// board and the banners all draw from these, so a kind looks the same everywhere.
    static func label(forKind kind: String) -> String {
        switch kind {
        case "question": return "Question"
        case handover: return "Your turn"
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
        case handover: return "hand.point.up.left.fill"
        case "blocked": return "hand.raised.fill"
        case "incomplete": return "exclamationmark.triangle.fill"
        case "info": return "bell.fill"
        case "failed": return "xmark.circle.fill"
        case "completed": return "checkmark.circle.fill"
        case "approval": return "lock.shield.fill"
        default: return "exclamationmark.circle.fill"
        }
    }

    /// Warm ochre that stays legible on light paper canvases (unlike system `.yellow`)
    /// while remaining distinct from orange attention and red error marks.
    private static let incompleteColor = Color(nsColor: NSColor(name: "pcode.incomplete") { appearance in
        appearance.isDark
            ? NSColor(srgbRed: 0.89, green: 0.72, blue: 0.26, alpha: 1)
            : NSColor(srgbRed: 0.58, green: 0.40, blue: 0.00, alpha: 1)
    })

    static func tintColor(forKind kind: String) -> Color {
        switch kind {
        case "question", handover: return .pcodeAttention
        case "blocked": return .pcodeError
        case "incomplete": return incompleteColor
        case "info": return .accentColor
        case "failed": return .pcodeError
        case "completed": return .pcodeSuccess
        case "approval": return .pcodeAttention
        default: return .pcodeAttention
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
        let session = cardTitle(sessionTitle: sessionTitle)
        let place = project.flatMap { $0.isEmpty ? nil : $0 } ?? (workspace as NSString).lastPathComponent
        return [place, session].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The session's part of `cardSource`.
    func cardTitle(sessionTitle: String? = nil) -> String {
        if let sessionTitle, !SessionInfo.isPlaceholderTitle(sessionTitle) { return sessionTitle }
        return SessionInfo.isPlaceholderTitle(title) ? String(sessionID.prefix(8)) : title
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

    static func attentionURL(sessionID: String, root: URL = SessionInfo.root) -> URL? {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeSessionID(trimmed) else { return nil }
        let dir = root.appendingPathComponent(trimmed, isDirectory: true)
        guard !isSymlink(dir) else { return nil }
        let file = dir.appendingPathComponent(attentionFilename, isDirectory: false)
        guard !isSymlink(file) else { return nil }
        return file
    }

    static func load(sessionID: String, root: URL = SessionInfo.root) -> SessionAttention? {
        guard let url = attentionURL(sessionID: sessionID, root: root),
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(SessionAttention.self, from: data),
              !parsed.message.isEmpty,
              parsed.isPersistentAttention
        else { return nil }
        return parsed
    }

    /// Scan `attention.json` for a batch of session IDs off the main thread.
    static func loadBatch(
        sessionIDs: [String],
        root: URL = SessionInfo.root
    ) -> [String: SessionAttention] {
        var result: [String: SessionAttention] = [:]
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
    static func clear(sessionID: String, root: URL = SessionInfo.root) -> Bool {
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
            "questions": questions.map(\.payload),
        ]
    }
}

/// Ephemeral sidebar traffic only. No prompt, reply, project or title crosses this channel.
struct SessionTraffic: Decodable {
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
final class NotificationWatcher: ObservableObject {
    @Published private(set) var history: [SessionAttention] = []
    @Published private(set) var readIDs: Set<String> = []
    @Published private(set) var resolvedIDs: Set<String> = []
    @Published private(set) var mutedSessions: Set<String> = []
    /// The Inbox is global, but only the requesting window presents its popover.
    @Published private(set) var historyOwner: ObjectIdentifier?

    @MainActor
    func setHistoryPresented(_ presented: Bool, by workspace: Workspace) {
        let owner = ObjectIdentifier(workspace)
        // SwiftUI may deliver the previous popover's dismissal after a handoff.
        if presented || historyOwner == owner { historyOwner = presented ? owner : nil }
    }

    private let native = NativeNotifications()
    var isForeground: @MainActor () -> Bool = { NSApp.isActive && !NSApp.isHidden }
    @MainActor lazy var postNative: (SessionAttention) -> Void = native.post
    private var focusObservers: Set<AnyCancellable> = []
    private var escalationCandidates: Set<String> = []
    private var escalation: DispatchWorkItem?
    let escalationDelay: TimeInterval
    private let defaults: UserDefaults
    private var settings: NotificationSettings { NotificationSettings(defaults: defaults) }
    private var reminders: [String: DispatchWorkItem] = [:]
    @Published private(set) var activeToasts: [SessionAttention] = []
    /// Questions waiting in the floating panel (`QuestionPanel`), oldest first.
    @Published private(set) var panelQuestions: [SessionAttention] = []
    @Published private var panelQuestionID: String?
    /// Counts the questions that arrived in the panel wanting notice, unlike ones coming back to it.
    @Published private(set) var panelArrivals = 0
    /// Questions left unanswered in a session the user has seen them in. They go back in the
    /// panel once another session is in front.
    private var setAside: [SessionAttention] = []
    /// The session in front of the user, in the window they are in.
    @Published private(set) var viewedSessionID: String?
    /// Counts the times the question in the panel left it, answered or put away.
    @Published private(set) var panelDepartures = 0
    /// Whether the last to leave was answered, rather than put away or settled elsewhere.
    private(set) var lastDepartureAnswered = false
    /// Uncovered by the reader while previews are off.
    @Published var revealedQuestionID: String?
    var playQuestionSound: @MainActor () -> Void = {
        if !AlertSound.isUnattended { NSSound(named: "Glass")?.play() }
    }
    @MainActor private var drafts: [String: QuestionDraft] = [:]

    let directory: URL
    /// Called on the main actor whenever a new event arrives (even when no toast is shown).
    var onEvent: ((SessionAttention) -> Void)?
    var onTraffic: ((SessionTraffic) -> Void)?
    /// Return true if the user is already looking at this session (suppresses redundant corner toast).
    var isViewingSession: ((String) -> Bool)?
    /// Called on the main actor when the user clicks a native notification or in-app toast.
    var onOpenSession: ((SessionAttention) -> Void)?
    var onSendReply: (@MainActor (SessionAttention, String, Bool) async -> Bool)?
    var onPeek: ((SessionAttention) -> Void)?
    /// The session's project and current title as the sidebar shows them, for card headers
    /// (`SessionAttention.cardSource`); nil parts fall back to the event's own fields.
    var sessionLabel: (@MainActor (String) -> (project: String?, title: String?))?

    private let queue = DispatchQueue(label: "com.pcode.notifications.watcher", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private var seenIDs: Set<String> = []
    private var dismissTimers: [String: DispatchWorkItem] = [:]
    private var hoveredToastIDs: Set<String> = []
    private let startTime: Date
    private var scanned: [String: JournalStamp] = [:]
    private var directoryStamp: JournalStamp?
    private var lastScan = Date.distantPast

    init(directory: URL = SessionAttention.notificationRoot(), defaults: UserDefaults = .standard,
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
                let full = self.history.first { $0.id == event.id } ?? event
                let formatted: String
                if full.kind == "question", full.asks.count == 1,
                   let asked = full.asks.first, !asked.question.isEmpty
                {
                    let isPicked = asked.options.contains { $0.label == answer }
                    formatted = AnsweredQuestion.format([
                        AnsweredQuestion(
                            header: asked.header,
                            question: asked.question,
                            picked: isPicked ? [answer] : [],
                            typed: isPicked ? "" : answer
                        )
                    ])
                } else {
                    formatted = answer
                }
                if !(await self.reply(full, answer: formatted)) { self.open(full) }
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
    func dismissToast(id: String, answered: Bool = false) {
        dismissTimers.removeValue(forKey: id)?.cancel()
        hoveredToastIDs.remove(id)
        activeToasts.removeAll { $0.id == id }
        dropPanelQuestions(answered: answered) { $0.id == id }
    }

    var panelQuestion: SessionAttention? {
        panelQuestions.first { $0.id == panelQuestionID } ?? panelQuestions.first
    }

    @MainActor
    func showPanelQuestion(id: String) {
        guard panelQuestions.contains(where: { $0.id == id }) else { return }
        panelQuestionID = id
    }

    /// `sessionID` is the session in front now ("" for one that hasn't started). Its question
    /// needs no line in the panel, and one left behind elsewhere gets its line back, quietly.
    @MainActor
    func viewing(sessionID: String) {
        if viewedSessionID != sessionID { viewedSessionID = sessionID }
        // An unread one keeps its line until it has been in view long enough to be read.
        setAsidePanelQuestions { $0.sessionID == sessionID && readIDs.contains($0.id) }
        let back = setAside.filter { $0.sessionID != sessionID }
        guard !back.isEmpty else { return }
        setAside.removeAll { $0.sessionID != sessionID }
        guard settings.questionPanel else { return }
        panelQuestions += back.filter { event in
            settings.allows(event.kind) && !resolvedIDs.contains(event.id) && reminders[event.id] == nil
                && !panelQuestions.contains { $0.id == event.id }
        }
    }

    /// A window stopped showing what it did, which may leave nothing in front.
    @MainActor
    func stoppedViewing() {
        guard let id = viewedSessionID, isViewingSession?(id) != true else { return }
        viewedSessionID = nil
    }

    @MainActor
    private func setAsidePanelQuestions(where shown: (SessionAttention) -> Bool) {
        let leaving = panelQuestions.filter(shown)
        dropPanelQuestions(where: shown)
        leaving.forEach(setAsideQuestion)
    }

    @MainActor
    private func setAsideQuestion(_ event: SessionAttention) {
        setAside.removeAll { $0.id == event.id }
        setAside.append(event)
    }

    @MainActor
    private func dropPanelQuestions(answered: Bool = false, where gone: (SessionAttention) -> Bool) {
        guard panelQuestions.contains(where: gone) else { return }
        // Whatever slides into the current one's place is next.
        let index = panelQuestions.firstIndex { $0.id == panelQuestion?.id } ?? 0
        let before = panelQuestions[..<index].filter { !gone($0) }.count
        let left = panelQuestions.filter { !gone($0) }
        if let current = panelQuestion, gone(current) {
            lastDepartureAnswered = answered
            panelDepartures += 1
        }
        panelQuestionID = left.isEmpty ? nil : left[min(before, left.count - 1)].id
        panelQuestions = left
    }

    /// The answer in progress for `event`, shared by every surface that shows it.
    @MainActor
    func draft(for event: SessionAttention) -> QuestionDraft {
        if let draft = drafts[event.id] { return draft }
        let draft = QuestionDraft(event.asks, sentAnswers: event.sentAnswers) { [weak self] answer, progress in
            var updated = event
            updated.sentAnswers = progress
            return await self?.reply(updated, answer: answer) ?? false
        }
        drafts[event.id] = draft
        return draft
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
        // Its own card is in front of them now, with the same draft.
        if isViewingSession?(sessionID) == true {
            setAsidePanelQuestions { $0.sessionID == sessionID }
        } else {
            dropPanelQuestions { $0.sessionID == sessionID }
        }
    }

    @MainActor
    func closeCard(id: String) {
        escalationCandidates.remove(id)
        setAside.removeAll { $0.id == id }
        dismissToast(id: id)
    }

    @MainActor
    func deliver(_ event: SessionAttention, isAppActive: Bool? = nil) {
        guard !history.contains(where: { $0.id == event.id }) else { return }
        // Over before it got here, and nothing would take it down again.
        if event.kind == SessionAttention.handover, SessionAttention.load(sessionID: event.sessionID)?.id != event.id { return }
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
            drafts.removeValue(forKey: old.id)
            dismissToast(id: old.id)
        }
        present(event, active: isAppActive ?? isForeground())
    }

    @MainActor
    private func present(_ event: SessionAttention, active: Bool) {
        guard settings.allows(event.kind), event.isActionable || !mutedSessions.contains(event.sessionID) else {
            readIDs.insert(event.id)
            return
        }
        let viewed = active && !event.sessionID.isEmpty && isViewingSession?(event.sessionID) == true
        if viewed { readIDs.insert(event.id) }
        let preferences = settings
        if event.kind == "question" && preferences.questionPanel {
            // One surface for a question whichever app is in front, so no toast or alert too.
            guard !panelQuestions.contains(where: { $0.id == event.id }) else { return }
            guard !viewed else { return setAsideQuestion(event) }
            setAside.removeAll { $0.id == event.id }
            panelQuestions.append(event)
            panelArrivals += 1
            if preferences.sounds { playQuestionSound() }
            return
        }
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
    func open(_ event: SessionAttention) {
        historyOwner = nil
        readIDs.insert(event.id)
        dismissToast(id: event.id)
        native.remove(event)
        if event.kind == "question", !resolvedIDs.contains(event.id) {
            setAsideQuestion(event)
        }
        onOpenSession?(event)
    }

    @MainActor
    func peek(_ event: SessionAttention) {
        historyOwner = nil
        readIDs.insert(event.id)
        dropPanelQuestions { $0.id == event.id }
        onPeek?(event)
    }

    @Published private(set) var replyingIDs: Set<String> = []

    @MainActor
    func reply(_ event: SessionAttention, answer: String, inline: Bool = false) async -> Bool {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, event.isPersistentAttention, !resolvedIDs.contains(event.id),
              let onSendReply, replyingIDs.insert(event.id).inserted else { return false }
        defer { replyingIDs.remove(event.id) }
        guard await onSendReply(event, text, inline) else { return false }
        if event.isPartial {
            if let index = history.firstIndex(where: { $0.id == event.id }) { history[index] = event }
            return true
        }
        resolve(sessionID: event.sessionID, id: event.id)
        if (activeToasts + panelQuestions).contains(where: { $0.id == event.id }) {
            // Long enough to see "Sent", and shorter when another question is next.
            let linger = panelQuestions.count > 1 ? 0.6 : 1.2
            DispatchQueue.main.asyncAfter(deadline: .now() + linger) { [weak self] in
                self?.dismissToast(id: event.id, answered: true)
            }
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
            setAside.removeAll { $0.id == event.id }
            native.remove(event)
            if !replyingIDs.contains(event.id) { dismissToast(id: event.id) }
        }
    }

    @MainActor
    func snooze(_ event: SessionAttention, minutes: Int) {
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
    func toggleMute(_ event: SessionAttention) {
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

    private func currentStamp() -> JournalStamp? {
        var st = stat()
        guard lstat(directory.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return JournalStamp(stat: st)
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

        var fresh: [SessionAttention] = []
        var next: [String: JournalStamp] = [:]
        for url in sorted {
            let name = url.lastPathComponent
            guard let stamp = JournalStamp(path: url.path) else { continue }
            if scanned[name] == stamp {
                next[name] = stamp
                continue
            }
            let modified = Double(stamp.mtimeSec) + Double(stamp.mtimeNsec) / 1e9
            let stale = seeding && modified < startTime.timeIntervalSince1970
            if name.hasSuffix(".traffic.json") {
                guard let data = try? Data(contentsOf: url),
                      let event = try? JSONDecoder().decode(SessionTraffic.self, from: data)
                else { continue }
                next[name] = stamp
                guard seenIDs.insert(name).inserted, !stale else { continue }
                DispatchQueue.main.async { [weak self] in self?.onTraffic?(event) }
                continue
            }
            guard let data = try? Data(contentsOf: url),
                  let parsed = try? JSONDecoder().decode(SessionAttention.self, from: data),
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
struct SessionAttentionHost: View {
    @ObservedObject private var attentionStore: SessionAttentionStore
    @ObservedObject var pane: SessionPane

    init(workspace: Workspace, pane: SessionPane) {
        attentionStore = workspace.resources.attention
        self.pane = pane
    }

    var body: some View {
        if let sid = pane.sessionID,
           !sid.isEmpty,
           let attention = attentionStore.event(for: sid),
           attention.kind != "question"  // Above the composer: `SessionQuestionHost`.
        {
            if attention.kind == SessionAttention.handover {
                LiveHandoverBanner(inspector: pane.inspectorState, reason: attention.message) { pane.showLiveBrowser() }
            } else {
                SessionAttentionBanner(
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
}

/// Persistent, dismissible banner shown inside a session pane when `notify_user`
/// flagged it as needing attention, with one-click suggested answer buttons.
struct SessionAttentionBanner: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let attention: SessionAttention
    let onSelectOption: (String) -> Void
    let onDismiss: () -> Void

    private var isDark: Bool {
        !NSColor(surfaceColors.background).isLightColor
    }

    var body: some View {
        let headline = attention.question.isEmpty ? attention.message : attention.question
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Circle()
                    .fill(attention.tintColor)
                    .frame(width: 7, height: 7)
                    .padding(.top, 5.5)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    let status = Text(verbatim: attention.label)
                        .fontWeight(.semibold)
                        .foregroundStyle(attention.tintColor)
                    Group {
                        if !headline.isEmpty {
                            let dot = Text(" · ")
                                .foregroundStyle(Color.secondary.opacity(0.6))
                            let body = Text(verbatim: headline)
                                .fontWeight(.semibold)
                                .foregroundStyle(.primary)
                            Text("\(status)\(dot)\(body)")
                        } else {
                            status
                        }
                    }
                    .font(.system(size: 13))
                    .lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    if !attention.question.isEmpty && attention.question != attention.message {
                        Text(attention.message)
                            .font(.system(size: 12))
                            .lineSpacing(1.5)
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
                .accessibilityLabel("Dismiss attention flag")
            }

            if !attention.options.isEmpty {
                OptionChipWrap(
                    options: attention.options,
                    tint: attention.tintColor,
                    isDark: isDark,
                    onSelect: onSelectOption
                )
                .padding(.leading, 16)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            surfaceColors.background
                .overlay(attention.tintColor.opacity(isDark ? 0.085 : 0.05))
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(attention.tintColor.opacity(isDark ? 0.24 : 0.18))
                .frame(height: 1)
        }
        .environment(\.colorScheme, isDark ? .dark : .light)
    }
}

/// Wrapping flow layout for chips, so every one stays visible: the one-click suggested
/// answers here, and the names on the Files tab's start page.
struct ChipFlowLayout: Layout {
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
private struct OptionChipWrap: View {
    let options: [String]
    let tint: Color
    let isDark: Bool
    let onSelect: (String) -> Void

    var body: some View {
        ChipFlowLayout(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                ActionOptionChip(label: option, tint: tint, isDark: isDark) {
                    onSelect(option)
                }
            }
        }
    }
}

/// Shared 8pt rounded option chip used by notification cards and session attention banners,
/// with pressed feedback and disabled-state gating.
struct ActionOptionChip: View {
    let label: String
    let tint: Color
    let isDark: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(verbatim: label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .buttonStyle(ActionOptionChipStyle(tint: tint, isDark: isDark, hovering: hovering && isEnabled))
        .help("Reply with “\(label)”")
        .onHover { hovering = $0 }
    }
}

private struct ActionOptionChipStyle: ButtonStyle {
    let tint: Color
    let isDark: Bool
    let hovering: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 8, style: .continuous) }

    func makeBody(configuration: Configuration) -> some View {
        let active = hovering || configuration.isPressed
        configuration.label
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                tint.opacity(active ? (isDark ? 0.24 : 0.16) : (isDark ? 0.14 : 0.09)),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    tint.opacity(active ? (isDark ? 0.42 : 0.34) : (isDark ? 0.26 : 0.20)),
                    lineWidth: 1
                )
            )
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(shape)
    }
}
