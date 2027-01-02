import Foundation
import Observation
import UIKit

/// A sent prompt currently loaded back into the composer to edit.
/// Nothing changes in the conversation until the user taps Send.
struct PromptEdit: Equatable {
    let turn: String
    let original: String
    let savedDraft: String
    let savedAttachments: [Attachment]
    let savedQuotes: [MessageQuote]
}

/// A side answer that just finished while the user may be reading main.
struct SideReadyNotice: Equatable {
    let session: String
    let thread: String
    let asideID: String
}

/// The connection to `pcode mobile` on the Mac, and what it has sent so far.
@MainActor @Observable
final class Gateway {
    enum Status: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(Problem)

        /// For the `Trail`, without what went wrong in words: that can name the computer.
        var name: String {
            switch self {
            case .disconnected: "closed"
            case .connecting: "connecting"
            case .connected: "up"
            case .failed(.lost): "lost"
            case .failed(.unreachable): "unreachable"
            case .failed(.refused): "refused"
            case .failed(.incompatible): "incompatible"
            }
        }
    }

    enum Problem: Equatable {
        /// It was connected until just now.
        case lost
        case unreachable(String)
        case refused
        case incompatible
    }

    /// How a request went: `error` is nil once the Mac did it.
    struct Reply {
        var error: String?
        var session: String?
        var file: String?
        var patch: String?
        var cut = false
        /// Of each line of `patch` (`CodeColors.unpacked`).
        var colors: [[Int]] = []
        var piece: ServerMessage.Piece?
        var media: MediaFile?
        var plans: [UsagePlan]?
        var draft: String?
        var profile: String?
        var profiles: [UsageProfile]?
        var options: StartOptions?
        var source: SourceInfo?
        var thread: String?
        /// The connection went before the answer came.
        var wasDropped = false
    }

    /// `VERSION` in `src/pcode/mobile.py`.
    static let version = 2

    /// How often to make sure the computer is still there, and how long it may take to
    /// answer: longer while a conversation is coming in, which the answer waits behind.
    private static let pingSeconds = 10.0
    private let answerSeconds: Double
    private let headStart: Double
    private var loadingSeconds: Double { 4 * answerSeconds }
    /// The most to wait between tries.
    private static let retrySeconds = 15.0
    /// A file goes in pieces this large, so pings get through between them, also over cellular.
    private static let pieceBytes = 192 * 1024

    let machines: Machines
    /// The files the open session's answers show.
    let media: MediaStore
    private(set) var status = Status.disconnected {
        didSet { if status != oldValue { trail.note("connection \(status.name)\(isRelayed ? " by relay" : "")") } }
    }
    /// Whether this connection has sent its session list, and the open conversation.
    private(set) var isListCurrent = false
    private(set) var isTranscriptCurrent = false
    private(set) var sessions: [Session] = []
    /// Where a session can start. Empty for a pcode too old to start one from here.
    private(set) var projects: [Project] = []
    private(set) var areProjectsCurrent = false
    /// What sessions can run on, and at which efforts.
    private(set) var models: [Model] = []
    private(set) var frequentModels: [String] = []
    private(set) var efforts: [String] = []
    private(set) var transcript: Transcript?
    /// Conversations left earlier, the last one first, to show while the Mac sends them again.
    @ObservationIgnored private var copies: [Copy] = []
    private struct Copy {
        var transcript: Transcript
        /// The turn it ends with (`Session.mark`).
        var mark: String?
    }
    private static let copiesKept = 20
    /// Files of the project opened lately, the last one at the end.
    @ObservationIgnored private var sourceCopies: [(key: String, file: SourceFile)] = []
    private static let sourceCopiesKept = 8
    /// Whether `transcript` is one of them, until the Mac has sent it.
    @ObservationIgnored private var isCopy = false
    /// Profiles on this Mac that usage can be read for, Default first. Empty for an older Mac.
    private(set) var usageProfiles: [UsageProfile] = []
    /// The profile currently shown in Usage, or nil before the Mac has named any.
    private(set) var selectedUsageProfile: String?
    /// Incremented when the active usage profile changes (user pick or deleted-profile fallback).
    private(set) var usageSelectionVersion = 0
    /// Plans cached per profile key ("" for an older Mac with no profile support).
    private var plansByProfile: [String: [UsagePlan]] = [:]
    /// What the selected profile's plans on this Mac have used, as last asked for.
    var plans: [UsagePlan] { plansByProfile[selectedUsageProfile ?? ""] ?? [] }
    /// Whether this Mac's pcode is new enough to say.
    private(set) var hasUsage = false
    /// Whether this Mac's pcode can fork sessions.
    private(set) var canFork = false
    /// Whether this Mac's pcode says what a new session starts with, and lets it be changed.
    private(set) var hasStartOptions = false
    /// Whether this Mac's pcode can edit sent prompts.
    private(set) var canEdit = false
    /// Whether this Mac syncs read/unread state both ways.
    private(set) var syncsRead = false
    /// Whether this Mac syncs pinned sessions both ways.
    private(set) var syncsPins = false
    /// Whether this Mac syncs which sessions are done.
    private(set) var syncsDone = false
    /// Whether this Mac pushes and dismisses `ask_user` questions.
    private(set) var hasQuestions = false
    /// Whether this Mac supports `/btw` side threads.
    private(set) var hasAsides = false
    /// Whether this Mac makes pictures of videos.
    private(set) var hasPosters = false
    /// In-progress question answers, keyed by `"\(sessionKey)|\(questionID)"`, so partial
    /// multi-question answers survive folding or switching sessions.
    @ObservationIgnored private var questionDrafts: [String: MobileQuestionDraft] = [:]
    /// Question IDs answered or dismissed on this phone, with when they were settled so a
    /// stale 2s `sessions` poll captured before a live `.question` frame never resurfaces them.
    private var settledQuestions: [String: ContinuousClock.Instant] = [:]
    /// Dismiss requests currently in flight, so they are never pruned before the Mac replies.
    private var pendingDismissals: Set<String> = []
    /// The view chosen on this device.
    var sidebarView: SidebarView {
        didSet { defaults.set(sidebarView.rawValue, forKey: Self.sidebarViewKey) }
    }
    private static let sidebarViewKey = "sidebarView"
    /// The Mac's Spaces, in its order. Empty when it has none to choose between.
    private(set) var spaces: [Space] = []
    /// The Space chosen on this device for each computer. This Mac's own can be another one.
    private var chosenSpaces: [String: String] {
        didSet { defaults.set(chosenSpaces, forKey: Self.chosenSpacesKey) }
    }
    private static let chosenSpacesKey = "chosenSpaces"
    /// The Space the list is narrowed to, or nil for all of them. One deleted on the Mac is nil too.
    var space: Space? {
        get { server.flatMap { chosenSpaces[$0.id.uuidString] }.flatMap { id in spaces.first { $0.id == id } } }
        set { if let server { chosenSpaces[server.id.uuidString] = newValue?.id } }
    }
    /// Whether the list is what is left to do. An older Mac only has Status.
    var listsToDo: Bool { syncsDone && sidebarView == .todo }
    /// Unsent text by session, kept while other screens show and after a session ends.
    var drafts: [String: String] = [:]
    /// What is attached to them.
    var attachments: [String: [Attachment]] = [:]
    var quotes: [String: [MessageQuote]] = [:]
    /// Sent prompts currently being edited in the composer, by session.
    private(set) var editing: [String: PromptEdit] = [:]
    /// Sessions with an `edit` request currently in flight.
    private(set) var submittingEdit: Set<String> = []
    /// Messages sent and not yet in the conversation, by session. Kept here, as its screen can
    /// go meanwhile.
    private(set) var outbox: [String: [Outgoing]] = [:]
    /// Sessions the Mac is still making, or failed to.
    private(set) var launches: [Launch] = [] {
        didSet { saveFailedLaunches() }
    }
    /// Those it has made since, by `Launch.id`: what the session is called, and what it began as.
    private(set) var launched: [String: (session: String, launch: Launch)] = [:]
    /// The most bytes one attached file can have. Nil when this Mac takes none.
    private(set) var uploadLimit: Int?
    /// Messages on their way, and whether to disconnect once none are: the app is out of sight.
    private var deliveries = 0
    private var isAway = false
    private var extraTime = UIBackgroundTaskIdentifier.invalid
    /// Why the last message or stop failed, by session.
    var problems: [String: String] = [:]
    /// Per-thread `/btw` composer state, keyed by `"\(sessionKey)|\(thread)"` (`""` = new thread).
    var sideDrafts: [String: String] = [:]
    var sideAttachments: [String: [Attachment]] = [:]
    var sideQuotes: [String: [MessageQuote]] = [:]
    var sideTargets: [String: ModelChoice] = [:]
    var sideProblems: [String: String] = [:]
    /// Last active `/btw` thread per session (`""` = new thread).
    var sideSelectedThread: [String: String] = [:]
    /// Side-thread submissions currently in flight, keyed by `sideKey(session, thread:)`.
    private(set) var submittingSide: Set<String> = []
    /// Most recent side answer that just finished while the session was open.
    var sideReadyNotice: SideReadyNotice?

    /// The turn last seen on this phone (`Session.mark`), by session.
    private var seen: [String: String]
    /// Optimistic read/unread and pin/unpin changes sent to the Mac and waiting for its updated list.
    private var pendingUnread: [String: PendingToggle] = [:]
    private var pendingPinned: [String: PendingToggle] = [:]
    private var pendingDone: [String: PendingToggle] = [:]
    /// The `Session.mark` already dealt with for the open transcript, so an explicit Mark as
    /// Unread from the Mac (same mark) is not undone while the transcript stays open.
    private var openReadMark: String?
    /// How long a session must be on screen before it counts as read, as on the Mac (`Unread.dwell`).
    static let readDwell = 1.0
    /// Whether the app is in front, so that somebody can be reading.
    var isActive = true {
        didSet { if isActive != oldValue { updateReading() } }
    }
    /// The turn being read, until it was on screen for `readDwell`.
    private var reading: (turn: Turn, timer: Task<Void, Never>)?
    /// The failure read in the open session. It stays in Needs You until the reader leaves,
    /// so that its row doesn't move under them.
    private var viewedFailure: Turn?
    private let defaults: UserDefaults

    private struct Turn: Equatable {
        let session: String
        let mark: String?

        init(_ session: Session) { (self.session, mark) = (session.id, session.mark) }
    }

    private struct PendingToggle: Equatable {
        let value: Bool
        let tag: UUID
        var at = Date.now
    }

    private var connection: Task<Void, Never>?
    private var dialer: Dialer?
    private var socket: URLSessionWebSocketTask?
    /// Whether the connection goes through a relay.
    var isRelayed: Bool { address.map(Server.isRelay) ?? false }
    private var address: URL?
    /// The direct way opened and then went silent, so the relay goes first.
    private var directStalls = false
    /// The direct way was tried and didn't work, though the computer answered there.
    private var foundNoWay = false
    private var isLookingForWay = false
    /// What is said over it, once both sides know who the other is.
    private var channel: SecureChannel?
    private var server: Server?
    /// Whether the computer itself answers pings. Else only the socket's other end does.
    private var answersPings = false
    /// The socket was closed here, as nothing came back.
    private var wentSilent = false
    /// Requests the Mac has not answered yet, by tag.
    private var waiting: [String: CheckedContinuation<Reply, Never>] = [:]

    /// What to tell a Mac about crashes of this app, and whether this one wants to know.
    private let reports: Reports
    var trail: Trail { reports.trail }
    private var takesReports = false
    private var isSendingReports = false
    /// Over this connection, and since the last one came.
    private var hasOfferedReports = false
    /// Small, as a ping waits behind one, and nobody asked for this on a slow link.
    private static let reportPieceBytes = 32_000
    /// When the session on screen was asked for, until the reader sees it.
    private var opened: ContinuousClock.Instant?

    private let phoneKey: () -> PhoneKey?
    /// Saves what lets this phone in on a computer when that changes. False when it could not.
    var onAccess: (Server) -> Bool = { _ in true }
    /// Called when a computer has other projects than it had.
    var onProjects: () -> Void = {}

    init(
        machines: Machines = Machines(), media: MediaStore = MediaStore(), answerSeconds: Double = 15,
        headStart: Double = Dialer.headStart, defaults: UserDefaults = .standard,
        reports: Reports = Reports(), phoneKey: @escaping () -> PhoneKey? = { PhoneKey.load() }
    ) {
        self.reports = reports
        self.machines = machines
        self.answerSeconds = answerSeconds
        self.headStart = headStart
        self.media = media
        self.defaults = defaults
        self.seen = defaults.dictionary(forKey: "seenTurns") as? [String: String] ?? [:]
        self.sidebarView = defaults.string(forKey: Self.sidebarViewKey).flatMap(SidebarView.init) ?? .todo
        self.chosenSpaces = defaults.dictionary(forKey: Self.chosenSpacesKey) as? [String: String] ?? [:]
        self.phoneKey = phoneKey
        media.fetch = { [weak self] file, offset in
            await self?.piece(of: file, from: offset) ?? .refused(MediaStore.stopped)
        }
        media.fetchPoster = { [weak self] file in await self?.poster(of: file) }
        restoreFailedLaunches()
        reports.onNew = { [weak self] in
            self?.hasOfferedReports = false
            self?.offerReports()
        }
    }

    /// Connect, and keep reconnecting until `disconnect`. `again` when it is only over another
    /// way that it goes on.
    func connect(to server: Server, again: Bool = false) {
        disconnect()
        if !again { (foundNoWay, directStalls) = (false, false) }
        self.server = server
        media.machine = server.id.uuidString
        connection = Task { [weak self] in
            var wait = 2.0
            while !Task.isCancelled {
                guard await self?.run() ?? false else { return }
                if self?.status == .failed(.lost) { wait = 2 }
                try? await Task.sleep(for: .seconds(wait))
                wait = min(wait * 2, Self.retrySeconds)
            }
        }
    }

    /// Try again now, and not when the wait is over.
    func retry() {
        // Not while suspended, nor over a try that has only begun.
        guard let server, case .failed = status else { return }
        let before = status
        connect(to: server)
        // Until it worked, keep saying what went wrong.
        status = before
    }

    /// Ask a computer whether it is there: over the connection to the one in use, which is
    /// made anew if nothing comes back.
    func ping(_ server: Server) async {
        guard server.id == self.server?.id else { return await machines.check(server) }
        if status == .connected {
            await machines.asking(server.id) { await pingSocket() }
        } else {
            retry()
            await machines.check(server)
        }
    }

    func state(of server: Server) -> MachineState {
        guard server.id == self.server?.id else { return machines.state(of: server.id) }
        switch status {
        case .connected: return isListCurrent ? .connected : .updating
        case .connecting, .disconnected: return .connecting
        case .failed(.lost): return .reconnecting
        case .failed(.unreachable(let reason)): return .unreachable(reason)
        case .failed(.refused): return .refused
        case .failed(.incompatible): return .incompatible
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        dialer?.cancel()
        dialer = nil
        address = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        status = .disconnected
        dropped()
    }

    /// The app went out of sight, where iOS drops the connection. Not before a message is
    /// there: a phone is pocketed right after Send, and files take a while.
    func leave() {
        guard deliveries > 0 else { return disconnect() }
        isAway = true
        guard extraTime == .invalid else { return }
        extraTime = UIApplication.shared.beginBackgroundTask { [weak self] in
            // Out of time. It is called on the main thread.
            MainActor.assumeIsolated { self?.disconnectIfAway() }
        }
    }

    func comeBack() {
        isAway = false
        endExtraTime()
    }

    private func delivered() {
        deliveries -= 1
        if deliveries == 0 { disconnectIfAway() }
    }

    private func disconnectIfAway() {
        if isAway { disconnect() }
        isAway = false
        endExtraTime()
    }

    private func endExtraTime() {
        guard extraTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(extraTime)
        extraTime = .invalid
    }

    /// Disconnect, and drop what this Mac sent: the next server may be another one.
    /// Drafts stay, so what was typed is there on switching back.
    func forget() {
        disconnect()
        leaveReading()
        sessions = []
        spaces = []
        projects = []
        models = []
        frequentModels = []
        usageProfiles = []
        selectedUsageProfile = nil
        usageSelectionVersion = 0
        plansByProfile = [:]
        hasUsage = false
        canFork = false
        hasStartOptions = false
        canEdit = false
        syncsRead = false
        syncsPins = false
        syncsDone = false
        hasQuestions = false
        hasAsides = false
        hasPosters = false
        sideReadyNotice = nil
        submittingSide = []
        sideProblems = [:]
        for draft in questionDrafts.values { draft.cancelAdvance() }
        questionDrafts = [:]
        settledQuestions = [:]
        pendingDismissals = []
        pendingUnread = [:]
        pendingPinned = [:]
        pendingDone = [:]
        uploadLimit = nil
        transcript = nil
        copies = []
        media.leave()
    }

    /// Have the conversation of the selected session open, and no other. By the selection, not by
    /// its screen's `onAppear` and `onDisappear`: SwiftUI calls those in any order as a sheet
    /// closes over it, which closed a conversation that was on screen.
    func show(_ selected: String?) {
        if let selected {
            open(name(of: selected))
        } else if let transcript {
            close(transcript.session)
        }
    }

    func open(_ session: String) {
        if transcript?.session != session {
            keepCopy()
            media.leave()
            leaveReading()
            let known = atHand(session)
            isCopy = known?.isLoaded == true && known?.preview == nil
            transcript = known ?? Transcript(session: session)
        }
        isTranscriptCurrent = false
        updateReading()
        // The Mac doesn't know it yet.
        guard !launches.contains(where: { $0.id == session }) else { return }
        // After a drop, with the conversation still on screen: it isn't laid out from nothing.
        let isBack = !isCopy && transcript?.isLoaded == true && transcript?.preview == nil
        trail.note("\(isBack ? "reopen" : "open") \(session)\(isCopy ? " from a copy" : "")")
        opened = isBack ? nil : .now
        send(["type": "open", "session": session, "appends": true])
    }

    /// What this device can show of `session` before the Mac sends it.
    private func atHand(_ session: String) -> Transcript? {
        let id = key(session)
        let copy = copies.first { key($0.transcript.session) == id }
        // Until the Mac shows the message it was started with.
        if let launch = origin(of: session), launch.id == session || opening(of: session) != nil {
            var transcript = Transcript(of: launch, choice: copy?.transcript.choice)
            transcript.session = session
            return transcript
        }
        guard let copy,
              let listed = sessions.first(where: { $0.id == id }),
              // With a later answer it would open at the wrong one, and jump.
              copy.mark == listed.mark else { return nil }
        return copy.transcript.asCopy(
            of: session, isWorking: ["starting", "working", "waiting"].contains(listed.state))
    }

    /// Before leaving the open conversation. Not one that missed something since a drop.
    private func keepCopy() {
        guard let transcript, transcript.isLoaded, transcript.preview == nil, transcript.ended == nil,
              isTranscriptCurrent else { return }
        let id = key(transcript.session)
        copies.removeAll { key($0.transcript.session) == id }
        copies.insert(Copy(transcript: transcript, mark: sessions.first { $0.id == id }?.mark), at: 0)
        copies = Array(copies.prefix(Self.copiesKept))
    }

    /// Whether `session` is pinned, including optimistic in-flight changes.
    func isPinned(_ session: Session) -> Bool {
        pendingPinned[session.id]?.value ?? (session.pinned == true)
    }

    /// Whether `session` is unread (independent of whether it's pinned), including optimistic changes.
    func isUnread(_ session: Session) -> Bool {
        if let pending = pendingUnread[session.id], session.group == "unread" || session.group == "read" {
            return pending.value
        }
        switch session.group {
        case "unread": return syncsRead || !isSeen(session)
        case "read", "needs", "running": return false
        default:
            if session.state == "waiting" || session.state == "working" || session.state == "starting" {
                return false
            }
            return session.unseen
        }
    }

    /// Whether an unsent message for `session` waits here.
    func hasDraft(_ session: String) -> Bool {
        drafts[session]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || attachments[session]?.isEmpty == false || quotes[session]?.isEmpty == false
    }

    /// Whether `session` is done, including optimistic changes.
    func isDone(_ session: Session) -> Bool {
        guard let done = session.done else { return false }
        if let pending = pendingDone[session.id] { return pending.value }
        // Done by going quiet, though the Mac can't know of a message waiting here.
        return done && !(session.quiet == true && hasDraft(session.id))
    }

    /// When `session` was done, to list the last one first. Just marked here, that is now.
    func doneAt(_ session: Session) -> Double {
        if let pending = pendingDone[session.id], pending.value { return pending.at.timeIntervalSince1970 }
        return session.doneAt ?? session.updated
    }

    /// What marking `session` would make it in To Do: done, to do again, or nil when it can't
    /// be decided now.
    func doneTarget(_ session: Session) -> Bool? {
        listsToDo && status == .connected && session.done != nil ? !isDone(session) : nil
    }

    /// Mark `sessions` done, which also reads them, or put them back in To Do. Gives why it
    /// failed, or nil.
    @discardableResult
    func setDone(_ done: Bool, for sessions: [Session]) -> Task<String?, Never> {
        let tag = UUID(), now = Date.now
        for session in sessions { pendingDone[session.id] = PendingToggle(value: done, tag: tag, at: now) }
        // Which turn this is about: one with a newer reply by then stays in To Do.
        let named = sessions.map { session in
            var item = ["session": session.id]
            item["mark"] = session.mark
            return item
        }
        deliveries += 1
        return Task {
            defer { delivered() }
            let reply = await request(["type": "finish", "sessions": named, "done": done])
            for session in sessions where pendingDone[session.id]?.tag == tag {
                pendingDone.removeValue(forKey: session.id)
            }
            return reply.error
        }
    }

    /// Why `session` may still need the user, or nil when nothing says so.
    func hold(_ session: Session) -> String? {
        if hasDraft(session.id) { return "Has an unsent message" }
        return isUnread(session) ? "You haven\u{2019}t read the reply" : session.held
    }

    /// Which group `session` is in, given the view and what was read, pinned or marked done here.
    func group(of session: Session) -> SessionGroup {
        if listsToDo, isDone(session) { return .done }
        if isPinned(session) { return .pinned }
        let status = statusGroup(of: session)
        return listsToDo && (status == .unread || status == .read) ? .todo : status
    }

    /// What `session`'s row looks like: its group, but a pinned one that needs the user or is
    /// running shows that.
    func look(of session: Session) -> SessionGroup {
        let group = group(of: session)
        guard group == .pinned else { return group }
        let status = statusGroup(of: session)
        return status == .needs || status == .running ? status : .pinned
    }

    /// Where a pinned session goes among the others: what needs the user, unread, running, the rest.
    /// `asUnread` places a read one as if it weren't.
    func pinnedRank(_ session: Session, asUnread: Bool = false) -> Int {
        switch statusGroup(of: session) {
        case .needs: 0
        case .unread: 1
        case .running: 2
        case .pinned, .todo, .read, .done: asUnread ? 1 : 3
        }
    }

    /// Its group in the Status view, were it not pinned.
    func statusGroup(of session: Session) -> SessionGroup {
        switch session.group {
        case "needs":
            return isFailureCleared(session) ? .read : .needs
        case "running":
            return .running
        case "unread", "read":
            return isUnread(session) ? .unread : .read
        default:
            if session.state == "waiting" { return .needs }
            if session.state == "working" || session.state == "starting" { return .running }
            return session.unseen ? .unread : .read
        }
    }

    /// What `drafts` and `problems` know the session named `name` by.
    func key(_ name: String) -> String {
        let name = self.name(of: name)
        return sessions.first { $0.isNamed(name) }?.id ?? name
    }

    /// What the Mac calls the session opened as `name`, which can be a launch it has made since.
    func name(of name: String) -> String { launched[name]?.session ?? name }

    /// Mark `session` read by hand, which also clears its failure.
    func markRead(_ session: Session) {
        // Older Macs (without `read_sync`) and failed sessions remember reads on this device.
        if !syncsRead || session.state == "failed" { see(Turn(session)) }
        if syncsRead, hasUnread(session) { sendUnread(false, for: session) }
        updateReading()
    }

    /// Mark `session` unread by hand, which also brings back a failure that was cleared.
    func markUnread(_ session: Session) {
        if isFailureCleared(session) { setFailureCleared(false, for: session) }
        guard syncsRead else { return }
        keepAsMarked(session)
        let unread = pendingUnread[session.id]?.value ?? (session.group == "unread")
        guard !unread else { return }
        sendUnread(true, for: session)
    }

    /// Whether the user is done with how `session` failed. A later failure has another mark.
    func isFailureCleared(_ session: Session) -> Bool {
        session.state == "failed" && isSeen(session)
    }

    /// Take a failed session out of Needs You, or put it back. Remembered on this device only.
    func setFailureCleared(_ cleared: Bool, for session: Session) {
        guard session.state == "failed" else { return }
        if cleared {
            see(Turn(session))
            updateReading()
        } else {
            if isSeen(session) {
                seen.removeValue(forKey: session.id)
                defaults.set(seen, forKey: "seenTurns")
            }
            keepAsMarked(session)
        }
    }

    /// Pin `session`, or unpin it. Gives why it failed, or nil.
    @discardableResult
    func setPinned(_ pinned: Bool, for session: Session) -> Task<String?, Never> {
        guard syncsPins, isPinned(session) != pinned else { return Task { nil } }
        let tag = UUID()
        pendingPinned[session.id] = PendingToggle(value: pinned, tag: tag)
        deliveries += 1
        return Task {
            defer { delivered() }
            let reply = await request(["type": "pin", "session": session.id, "pinned": pinned])
            if pendingPinned[session.id]?.tag == tag {
                pendingPinned.removeValue(forKey: session.id)
            }
            return reply.error
        }
    }

    private func sendUnread(_ unread: Bool, for session: Session) {
        guard status == .connected else { return }
        let id = session.id, tag = UUID()
        pendingUnread[id] = PendingToggle(value: unread, tag: tag)
        var message: [String: Any] = ["type": "read", "session": id, "unread": unread]
        // Which turn this is about: a newer reply may be there by the time the Mac gets it.
        if let mark = session.mark { message["mark"] = mark }
        deliveries += 1
        Task { [message] in
            defer { delivered() }
            _ = await request(message)
            if pendingUnread[id]?.tag == tag {
                pendingUnread.removeValue(forKey: id)
            }
        }
    }

    private func isSeen(_ session: Session) -> Bool {
        session.mark != nil && seen[session.id] == session.mark
    }

    /// Whether `session` is in Needs You because it failed.
    private func needsClearing(_ session: Session) -> Bool {
        session.group == "needs" && session.state == "failed" && !isSeen(session)
    }

    private func see(_ turn: Turn) {
        guard let mark = turn.mark, seen[turn.session] != mark else { return }
        seen[turn.session] = mark
        if seen.count > 1000 { seen = seen.filter { id, _ in sessions.contains { $0.id == id } } }
        defaults.set(seen, forKey: "seenTurns")
    }

    /// Whether reading `session` would change anything, also while it runs or needs the user,
    /// when `isUnread` doesn't show it.
    private func hasUnread(_ session: Session) -> Bool {
        let unread = session.group == "unread" || session.unseen
        return syncsRead ? pendingUnread[session.id]?.value ?? unread : unread && !isSeen(session)
    }

    /// The open session as listed, while its conversation can be read. Nil while it is still
    /// coming in, the connection is gone or the app isn't in front.
    private var sessionOnScreen: Session? {
        guard isActive, status == .connected, isListCurrent, isTranscriptCurrent,
              let transcript, transcript.isLoaded else { return nil }
        return sessions.first { $0.isNamed(transcript.session) }
    }

    /// Start, keep or stop the wait until the open session counts as read, after anything
    /// `sessionOnScreen` depends on changed. `watched` is that session before a new list came.
    private func updateReading(after watched: (session: Session, wasUnread: Bool)? = nil) {
        guard let session = sessionOnScreen else { return stopReading() }
        if let viewedFailure, viewedFailure != Turn(session) { self.viewedFailure = nil }
        guard openReadMark != (session.mark ?? "") else { return stopReading() }
        // It finished under the reader's eyes, with nothing older unread. The Mac is told even
        // if it doesn't list it as unread yet: Pcode.app may be about to.
        if let watched, !watched.wasUnread, watched.session.mark != session.mark,
           !["starting", "working", "waiting", "failed"].contains(session.state) {
            return finishReading(session, tellsMac: true)
        }
        guard hasUnread(session) || needsClearing(session) else { return finishReading(session, tellsMac: false) }
        let turn = Turn(session)
        guard reading?.turn != turn else { return }
        stopReading()
        reading = (turn, Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.readDwell))
            guard !Task.isCancelled, let self, let session = self.sessionOnScreen, Turn(session) == turn else { return }
            self.finishReading(session, tellsMac: self.hasUnread(session))
        })
    }

    private func finishReading(_ session: Session, tellsMac: Bool) {
        stopReading()
        openReadMark = session.mark ?? ""
        if needsClearing(session) {
            viewedFailure = Turn(session)
        } else if !syncsRead {
            see(Turn(session))
        }
        if syncsRead, tellsMac { sendUnread(false, for: session) }
    }

    private func stopReading() {
        reading?.timer.cancel()
        reading = nil
    }

    /// What the user chose for `session` by hand stands while it stays open.
    private func keepAsMarked(_ session: Session) {
        guard let transcript, session.isNamed(transcript.session) else { return }
        stopReading()
        openReadMark = session.mark ?? ""
        viewedFailure = nil
    }

    /// The open session goes off screen for good, and a failure read there with it.
    private func leaveReading() {
        stopReading()
        if let viewedFailure { see(viewedFailure) }
        viewedFailure = nil
        openReadMark = nil
    }

    /// The conversation of `session` is laid out and scrolled to where reading starts.
    func shown(_ session: String) {
        trail.note("shown \(session)\(sinceOpened)")
        opened = nil
    }

    private var sinceOpened: String { opened.map { " after \(Self.seconds(since: $0))" } ?? "" }

    private static func seconds(since start: ContinuousClock.Instant) -> String {
        (ContinuousClock.now - start).formatted(.units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 2)))
    }

    func close(_ session: String) {
        // A session opened since must not be closed by the screen going away.
        // It can have got its own name since the screen was made.
        guard let transcript, key(transcript.session) == key(session) else { return }
        trail.note("close \(transcript.session)")
        keepCopy()
        leaveReading()
        self.transcript = nil
        media.leave()
        send(["type": "close"])
    }

    func addQuote(_ quote: MessageQuote, to session: String) {
        let key = key(session)
        guard quotes[key]?.contains(where: { $0.text == quote.text && $0.source == quote.source }) != true else { return }
        quotes[key, default: []].append(quote)
    }

    func sideKey(_ session: String, thread: String) -> String {
        "\(key(session))|\(thread)"
    }

    func addSideQuote(_ quote: MessageQuote, to session: String, thread: String) {
        let id = sideKey(session, thread: thread)
        guard sideQuotes[id]?.contains(where: { $0.text == quote.text && $0.source == quote.source }) != true else { return }
        sideQuotes[id, default: []].append(quote)
    }

    func isSubmittingSide(in session: String, thread: String) -> Bool {
        submittingSide.contains(sideKey(session, thread: thread))
    }

    /// Start a new `/btw` side thread or follow up in `thread`.
    /// Clears the draft optimistically and restores it on failure if nothing new was typed.
    func submitSide(
        in session: String,
        thread: String,
        mode: String = "steering"
    ) async -> (thread: String?, error: String?) {
        let sessionKey = key(session)
        let id = "\(sessionKey)|\(thread)"
        guard !submittingSide.contains(id) else { return (nil, nil) }
        let rawDraft = sideDrafts[id] ?? ""
        let files = sideAttachments[id] ?? []
        let pickedQuotes = sideQuotes[id] ?? []
        let target = sideTargets[id]
        guard !files.isEmpty || !rawDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, nil)
        }
        submittingSide.insert(id)
        deliveries += 1
        sideDrafts[id] = ""
        sideAttachments[id] = []
        sideQuotes[id] = []
        sideProblems[id] = nil
        defer {
            submittingSide.remove(id)
            submittingSide.remove(sideKey(session, thread: thread))
            delivered()
        }

        func restore(_ error: String) -> (String?, String?) {
            let currentKey = sideKey(session, thread: thread)
            if (sideDrafts[currentKey] ?? "").isEmpty,
               (sideAttachments[currentKey] ?? []).isEmpty,
               (sideQuotes[currentKey] ?? []).isEmpty {
                sideDrafts[currentKey] = rawDraft
                sideAttachments[currentKey] = files
                sideQuotes[currentKey] = pickedQuotes
            }
            sideProblems[currentKey] = error
            return (nil, error)
        }

        let composedText: String
        if !files.isEmpty {
            let (uploaded, problem) = await upload(files, with: rawDraft)
            guard let uploaded else { return restore(problem ?? "Could not upload attachments.") }
            composedText = uploaded
        } else {
            composedText = rawDraft
        }
        let body = MessageQuote.prompt(composedText, about: pickedQuotes)
        if thread.isEmpty {
            var payload: [String: Any] = ["type": "ask_aside", "session": session, "text": body]
            if let model = target?.model, !model.isEmpty { payload["model"] = model }
            if let effort = target?.effort, !effort.isEmpty { payload["effort"] = effort }
            let reply = await request(payload)
            if let error = reply.error { return restore(error) }
            if reply.wasDropped { return restore("The connection dropped before this was sent.") }
            // Reset single-use target override on the new-thread composer once started.
            sideTargets[sideKey(session, thread: "")] = nil
            if let newThread = reply.thread, !newThread.isEmpty {
                sideSelectedThread[key(session)] = newThread
                return (newThread, nil)
            }
            return (nil, nil)
        } else {
            var payload: [String: Any] = [
                "type": "follow_up_aside", "session": session, "thread": thread, "text": body, "mode": mode,
            ]
            if let model = target?.model, !model.isEmpty { payload["model"] = model }
            if let effort = target?.effort, !effort.isEmpty { payload["effort"] = effort }
            let reply = await request(payload)
            if let error = reply.error { return restore(error) }
            if reply.wasDropped { return restore("The connection dropped before this was sent.") }
            // Clear the one-shot target override once applied to the thread.
            sideTargets[sideKey(session, thread: thread)] = nil
            return (thread, nil)
        }
    }

    /// Start a brand-new `/btw` thread directly from `/btw <argument>` typed in the main composer.
    func askSideDirect(
        in session: String,
        argument: String,
        files: [Attachment] = [],
        quotes: [MessageQuote] = []
    ) async -> (thread: String?, error: String?) {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !files.isEmpty || !trimmed.isEmpty else { return (nil, nil) }
        let startKey = sideKey(session, thread: "")
        guard !submittingSide.contains(startKey) else { return (nil, nil) }
        submittingSide.insert(startKey)
        deliveries += 1
        sideProblems[startKey] = nil
        defer {
            submittingSide.remove(startKey)
            submittingSide.remove(sideKey(session, thread: ""))
            delivered()
        }

        func restore(_ error: String) -> (String?, String?) {
            let currentKey = sideKey(session, thread: "")
            if (sideDrafts[currentKey] ?? "").isEmpty,
               (sideAttachments[currentKey] ?? []).isEmpty,
               (sideQuotes[currentKey] ?? []).isEmpty {
                sideDrafts[currentKey] = trimmed
                sideAttachments[currentKey] = files
                sideQuotes[currentKey] = quotes
            }
            sideProblems[currentKey] = error
            return (nil, error)
        }

        let composedText: String
        if !files.isEmpty {
            let (uploaded, problem) = await upload(files, with: trimmed)
            guard let uploaded else { return restore(problem ?? "Could not upload attachments.") }
            composedText = uploaded
        } else {
            composedText = trimmed
        }
        let body = MessageQuote.prompt(composedText, about: quotes)
        let reply = await request(["type": "ask_aside", "session": session, "text": body])
        if let error = reply.error { return restore(error) }
        if reply.wasDropped { return restore("The connection dropped before this was sent.") }
        if let newThread = reply.thread, !newThread.isEmpty {
            sideSelectedThread[key(session)] = newThread
            return (newThread, nil)
        }
        return (nil, nil)
    }

    /// Summarize or merge a settled side thread into the main conversation.
    func keepSide(
        in session: String, thread: String, action: String, instructions: String = ""
    ) async -> String? {
        var payload: [String: Any] = [
            "type": "keep_aside", "session": session, "thread": thread, "action": action,
        ]
        if !instructions.isEmpty { payload["instructions"] = instructions }
        deliveries += 1
        defer { delivered() }
        let reply = await request(payload)
        let error = reply.error ?? (reply.wasDropped ? "The connection dropped." : nil)
        sideProblems[sideKey(session, thread: thread)] = error
        return error
    }

    /// Stop the running side answer in `thread` (or all side answers when nil).
    func stopSide(in session: String, thread: String? = nil) async -> String? {
        var payload: [String: Any] = ["type": "stop_aside", "session": session]
        if let thread, !thread.isEmpty { payload["thread"] = thread }
        let reply = await request(payload)
        return reply.error ?? (reply.wasDropped ? "The connection dropped." : nil)
    }

    /// Tell the Mac the user viewed `thread`'s finished answers so badges clear everywhere.
    func markSideThreadRead(_ thread: String, in session: String) {
        guard !thread.isEmpty, var current = transcript, key(current.session) == key(session) else { return }
        let unreadIDs = current.sideThread(thread)
            .filter { !$0.isRunning && !$0.read }
            .map(\.id)
        guard !unreadIDs.isEmpty else { return }
        current.markAsidesRead(Set(unreadIDs))
        transcript = current
        if sideReadyNotice?.thread == thread { sideReadyNotice = nil }
        send(["type": "asides_read", "session": session, "ids": unreadIDs])
    }

    func promptEdit(for session: String) -> PromptEdit? { editing[key(session)] }

    func isSubmittingEdit(for session: String) -> Bool { submittingEdit.contains(key(session)) }

    /// Load a sent prompt back into the composer to edit, saving any unsent draft to restore
    /// on cancel or after sending.
    func beginEdit(turn: String, prompt: String, in session: String) {
        let key = key(session)
        if editing[key] != nil { cancelEdit(in: key) }
        editing[key] = PromptEdit(
            turn: turn, original: prompt, savedDraft: drafts[key] ?? "",
            savedAttachments: attachments[key] ?? [], savedQuotes: quotes[key] ?? [])
        drafts[key] = prompt
        attachments[key] = []
        quotes[key] = []
        problems[key] = nil
    }

    /// Leave edit mode and put back whatever was in the composer before.
    func cancelEdit(in session: String) {
        let key = key(session)
        guard let edit = editing.removeValue(forKey: key) else { return }
        drafts[key] = edit.savedDraft
        attachments[key] = edit.savedAttachments
        quotes[key] = edit.savedQuotes
        problems[key] = nil
    }

    /// Submit the prompt edit in `session`'s composer. Restores the edit if the Mac refuses it
    /// and nothing else was typed since.
    func submitEdit(in session: String) async -> Bool {
        let startKey = key(session)
        guard let edit = editing[startKey], !submittingEdit.contains(startKey) else { return false }
        let text = drafts[startKey] ?? ""
        let files = attachments[startKey] ?? []
        let editQuotes = quotes[startKey] ?? []
        guard !files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        editing.removeValue(forKey: startKey)
        drafts[startKey] = edit.savedDraft
        attachments[startKey] = edit.savedAttachments
        quotes[startKey] = edit.savedQuotes
        problems[startKey] = nil
        submittingEdit.insert(startKey)
        deliveries += 1
        defer {
            submittingEdit.remove(startKey)
            submittingEdit.remove(key(session))
            delivered()
        }

        let prompt = MessageQuote.prompt(text, about: editQuotes)
        let (message, uploadProblem) = await upload(files, with: prompt)
        let error: String?
        if let message {
            error = await request([
                "type": "edit", "session": key(session), "turn": edit.turn, "text": message,
            ]).error
        } else {
            error = uploadProblem ?? "The prompt could not be edited."
        }
        guard let error else { return true }

        // Re-resolve after awaiting: a new session's host ID may have migrated to its session ID.
        let current = key(session)
        let untouched = editing[current] == nil
            && (drafts[current] ?? "") == edit.savedDraft
            && (attachments[current] ?? []) == edit.savedAttachments
            && (quotes[current] ?? []) == edit.savedQuotes
        if untouched {
            editing[current] = edit
            drafts[current] = text
            attachments[current] = files
            quotes[current] = editQuotes
        }
        problems[current] = error
        return false
    }

    private func questionKey(_ pending: PendingQuestion, in session: String) -> String {
        let sessionKey = key(session)
        let id = pending.id.isEmpty ? "question:\(sessionKey)" : pending.id
        return "\(sessionKey)|\(id)"
    }

    /// The active `ask_user` question waiting on `session`, if any and not already settled here.
    func question(for session: String) -> PendingQuestion? {
        let pending: PendingQuestion?
        if let transcript, key(transcript.session) == key(session), transcript.hasQuestionSync {
            pending = transcript.question
        } else {
            pending = sessions.first { $0.isNamed(session) }?.question
        }
        guard let pending, !pending.questions.isEmpty else { return nil }
        let settledKey = questionKey(pending, in: session)
        guard settledQuestions[settledKey] == nil else { return nil }
        return pending
    }

    /// The open question on a listed session row, hiding ones already settled on this phone.
    func sessionQuestion(_ session: Session) -> PendingQuestion? {
        guard let pending = session.question, !pending.questions.isEmpty else { return nil }
        let settledKey = questionKey(pending, in: session.id)
        guard settledQuestions[settledKey] == nil else { return nil }
        return pending
    }

    /// True when `session`'s listed question was already answered or dismissed on this phone
    /// and we're waiting for the next `sessions` poll to move it out of `Needs You`.
    func isQuestionSettled(_ session: Session) -> Bool {
        guard let pending = session.question, !pending.questions.isEmpty else { return false }
        return settledQuestions[questionKey(pending, in: session.id)] != nil
    }

    /// Shared in-progress draft for `pending` in `session`.
    func questionDraft(
        for pending: PendingQuestion, in session: String, startFolded: Bool = false
    ) -> MobileQuestionDraft {
        let sessionKey = key(session)
        let draftKey = questionKey(pending, in: sessionKey)
        if let existing = questionDrafts[draftKey] { return existing }
        // Cancel and drop drafts for older questions on the same session.
        let prefix = "\(sessionKey)|"
        for (existingKey, existingDraft) in questionDrafts where existingKey.hasPrefix(prefix) {
            existingDraft.cancelAdvance()
            questionDrafts.removeValue(forKey: existingKey)
        }
        let draft = MobileQuestionDraft(pending, folded: startFolded)
        questionDrafts[draftKey] = draft
        return draft
    }

    /// Fold any open question card in `session` (e.g. when starting Edit Prompt or quoting).
    func foldQuestion(in session: String) {
        let prefix = "\(key(session))|"
        for (draftKey, draft) in questionDrafts where draftKey.hasPrefix(prefix) {
            draft.cancelAdvance()
            draft.folded = true
        }
    }

    /// Send a formatted `ask_user` answer via `outbox` without touching the regular composer draft.
    func answerQuestion(_ text: String, questionID: String, in session: String) {
        let sessionKey = key(session)
        let canonicalID = questionID.isEmpty ? "question:\(sessionKey)" : questionID
        let settledKey = "\(sessionKey)|\(canonicalID)"
        guard settledQuestions[settledKey] == nil else { return }
        settledQuestions[settledKey] = .now
        questionDrafts.removeValue(forKey: settledKey)?.cancelAdvance()
        outbox[sessionKey, default: []].append(Outgoing(
            text: text, files: [], server: server?.id, quotes: [], questionID: canonicalID))
        problems[sessionKey] = nil
        deliver(to: sessionKey)
    }

    /// Dismiss an open `ask_user` question without answering, syncing to the Mac.
    /// Rolls back optimistic hiding if the Mac refuses or the connection drops.
    func dismissQuestion(_ questionID: String, in session: String) {
        let sessionKey = key(session)
        let canonicalID = questionID.isEmpty ? "question:\(sessionKey)" : questionID
        let settledKey = "\(sessionKey)|\(canonicalID)"
        guard hasQuestions, status == .connected else {
            problems[sessionKey] = "Connect to your Mac to dismiss this question."
            return
        }
        settledQuestions[settledKey] = .now
        pendingDismissals.insert(settledKey)
        questionDrafts.removeValue(forKey: settledKey)?.cancelAdvance()
        deliveries += 1
        Task {
            defer {
                pendingDismissals.remove(settledKey)
                delivered()
            }
            let reply = await request([
                "type": "dismiss_question", "session": sessionKey, "id": canonicalID,
            ])
            if let error = reply.error {
                settledQuestions.removeValue(forKey: settledKey)
                problems[key(session)] = error
            }
        }
    }

    /// Send `session` its draft and what is attached to it. Returns at once: the message is
    /// in `outbox` until the conversation has it.
    func sendDraft(to session: String) {
        let key = key(session)
        post(
            drafts[key] ?? "", files: attachments[key] ?? [], quotes: quotes.removeValue(forKey: key) ?? [],
            to: session, answering: question(for: session))
        drafts[key] = ""
        attachments[key] = []
    }

    @discardableResult
    private func post(
        _ text: String, files: [Attachment] = [], quotes: [MessageQuote] = [], to session: String,
        answering question: PendingQuestion?
    ) -> Outgoing {
        let key = key(session)
        // An ordinary reply closes the whole group, even after a partial send.
        var answeredQuestionID: String?
        if let pending = question {
            let settledKey = questionKey(pending, in: key)
            let canonicalID = pending.id.isEmpty ? "question:\(key)" : pending.id
            settledQuestions[settledKey] = .now
            questionDrafts.removeValue(forKey: settledKey)?.cancelAdvance()
            answeredQuestionID = canonicalID
        }
        let item = Outgoing(
            text: text, files: files, server: server?.id, quotes: quotes, questionID: answeredQuestionID)
        outbox[key, default: []].append(item)
        problems[key] = nil
        deliver(to: key)
        return item
    }

    enum Sent: Equatable {
        case sent
        /// For one before it, for the session to start or for the connection to come back.
        case waiting
        /// The Mac may have it, but has yet to say so: it first resumes a session that is stopped.
        case sending
        /// It was not taken on at all.
        case unreachable
        case failed(String)
    }

    /// Send `text` to `session` for someone who waits to be told. What is typed there stays.
    func send(_ text: String, to session: String, on server: Server, within seconds: Double) async -> Sent {
        await stayingConnected {
            // The list says what the session asks now. What the open conversation had from before
            // the connection can have been answered on the Mac since.
            guard await reach(server, within: seconds / 2, until: { isListCurrent }) else { return .unreachable }
            let asking = sessions.first { $0.isNamed(key(session)) }.flatMap(sessionQuestion)
            let item = post(text, to: session, answering: asking)
            var sent = Sent.waiting
            await wait(seconds / 2) {
                // It goes from the list once the conversation shows it.
                switch outbox.values.joined().first(where: { $0.id == item.id })?.state {
                case nil, .sent: sent = .sent
                case .failed(let problem): sent = .failed(problem)
                case .waiting: sent = .waiting
                case .sending: sent = .sending
                }
                if sent == .waiting || sent == .sending { return false }
                return true
            }
            return sent
        }
    }

    func title(of session: String) -> String? {
        let title = sessions.first { $0.isNamed(key(session)) }?.title ?? origin(of: session)?.title
        return title?.isEmpty == true ? nil : title
    }

    /// What is on its way to `session` and not in its conversation yet.
    func outgoing(to session: String) -> [Outgoing] {
        let transcript = key(transcript?.session ?? "") == key(session) ? transcript : nil
        return (outbox[key(session)] ?? []).filter { !$0.isShown(in: transcript) }
    }

    /// Why nothing goes out to `session`: a message that comes after another makes no sense
    /// without it.
    func hold(on session: String) -> String? {
        if status != .connected { return "Sends when connected" }
        if launches.contains(where: { $0.id == session && $0.problem == nil }) { return "Sends once it has started" }
        let isStuck = outbox[key(session)]?.contains { if case .failed = $0.state { true } else { false } }
        return isStuck == true ? "Waits for the one above" : nil
    }

    /// Forget messages the conversation has by now: one can arrive though its answer was lost.
    private func settle() {
        guard let transcript else { return }
        let key = key(transcript.session)
        guard let items = outbox[key], items.contains(where: { $0.isShown(in: transcript) }) else { return }
        outbox[key] = items.filter { $0.state == .sending || !$0.isShown(in: transcript) }
        deliver(to: key)
    }

    func resend(_ item: Outgoing, to session: String) {
        update(item.id) { $0.state = .waiting }
        deliver(to: key(session))
    }

    /// Take a message that isn't on its way back into the draft, before anything typed since.
    func edit(_ item: Outgoing, to session: String) {
        let key = key(session)
        let isLeft = outbox[key]?.contains { $0.id == item.id && $0.state != .sending && $0.state != .sent }
        guard isLeft == true else { return }
        if editing[key] != nil { cancelEdit(in: key) }
        outbox[key]?.removeAll { $0.id == item.id }
        drafts[key] = [item.text, drafts[key] ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments[key] = item.files + (attachments[key] ?? [])
        quotes[key] = item.quotes + (quotes[key] ?? [])
        // It may have held up others.
        deliver(to: key)
    }

    /// Wherever it is: a session that just started can be known by another name by now.
    private func update(_ id: UUID, _ change: (inout Outgoing) -> Void) {
        for (key, items) in outbox {
            guard let index = items.firstIndex(where: { $0.id == id }) else { continue }
            change(&outbox[key]![index])
        }
    }

    /// Send what waits for `session`, one after another so it arrives in the order it was
    /// written. Without a connection it waits for the next one.
    private func deliver(to session: String) {
        func next() -> Outgoing? {
            guard status == .connected, !launches.contains(where: { $0.id == session }), let first = outbox[key(session)]?.first(where: { $0.state != .sent }),
                  first.state == .waiting, first.server == server?.id else { return nil }
            return first
        }
        guard let first = next() else { return }
        // Now, not once the task runs: another call must find it under way.
        update(first.id) { $0.state = .sending }
        deliveries += 1
        Task {
            var item: Outgoing? = first
            while let current = item {
                await deliver(current, to: session)
                item = next()
            }
            delivered()
        }
    }

    private func deliver(_ item: Outgoing, to session: String) async {
        update(item.id) { $0.state = .sending }
        let (message, problem) = await upload(item.files, with: item.prompt)
        guard status == .connected else {
            // The message itself has not gone out, so it can go again.
            return update(item.id) { $0.state = .waiting }
        }
        guard let message else {
            return update(item.id) { $0.state = .failed(problem ?? "") }
        }
        var shown: Int?
        // A copy can lack some that say the same.
        if let transcript, transcript.isLoaded, !isCopy, key(transcript.session) == key(session) {
            shown = transcript.count(of: message)
        }
        update(item.id) { item in
            item.message = message
            item.shownBefore = shown
        }
        var payload = ["type": "send", "session": key(session), "text": message]
        payload["question_id"] = item.questionID
        if let error = await request(payload).error {
            update(item.id) { $0.state = .failed(error) }
            return settle()
        }
        update(item.id) { $0.state = .sent }
        settle()
        Task {
            // The conversation shows it within moments, if it is open.
            try? await Task.sleep(for: .seconds(3))
            for key in outbox.keys { outbox[key]?.removeAll { $0.id == item.id } }
        }
    }

    /// The diff of one of `session`'s changed files.
    func diff(of file: String, in session: String) async -> Reply {
        await request(["type": "diff", "session": session, "file": file])
    }

    /// The next piece of a file an answer shows. While there is no connection it waits for
    /// one: the Mac only answers for the session it was told is open.
    private func piece(of file: MediaFile, from offset: Int) async -> MediaStore.Piece {
        while !Task.isCancelled, let session = transcript?.session {
            // Nobody tries again after these.
            if status == .failed(.refused) || status == .failed(.incompatible) { return .refused(MediaStore.stopped) }
            if status == .connected, isTranscriptCurrent {
                let reply = await request([
                    "type": "file", "session": session, "path": file.path, "offset": offset, "stamp": file.stamp ?? "",
                ])
                if let piece = reply.piece { return .data(piece.data, total: piece.total) }
                if !reply.wasDropped { return .refused(reply.error ?? "Your Mac did not send this file.", now: reply.media) }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return .refused(MediaStore.stopped)
    }

    /// The file of the project that the open session calls `path`, as it is now.
    func source(_ path: String, in session: String) async -> Result<SourceFile, SourceProblem> {
        let key = "\(key(session))|\(path)"
        var kept = sourceCopies.first { $0.key == key }?.file
        var data = Data(), stamp = kept?.info.stamp ?? "", restarts = 0
        while !Task.isCancelled, transcript?.session == session {
            if status == .failed(.refused) || status == .failed(.incompatible) { break }
            guard status == .connected, isTranscriptCurrent else {
                try? await Task.sleep(for: .milliseconds(300))
                continue
            }
            let reply = await request([
                "type": "source", "session": session, "path": path, "offset": data.count, "stamp": stamp,
            ])
            if reply.wasDropped {
                try? await Task.sleep(for: .milliseconds(300))
                continue
            }
            guard let info = reply.source else {
                return .failure(SourceProblem(reply.error ?? "Your Mac did not send this file."))
            }
            if info.same == true, let file = kept {
                return .success(keep(SourceFile(info: info, text: file.text, colors: file.colors), as: key))
            }
            guard info.changed != true, let piece = reply.piece, !piece.data.isEmpty || piece.total == 0 else {
                // Being written to. Begin again, but not forever.
                restarts += 1
                guard restarts < 5 else { break }
                (data, stamp, kept) = (Data(), "", nil)
                continue
            }
            data += piece.data
            stamp = info.stamp
            if data.count >= piece.total {
                return .success(keep(SourceFile(
                    info: info, text: String(decoding: data, as: UTF8.self), colors: info.colors ?? []), as: key))
            }
        }
        return .failure(SourceProblem("Your Mac did not send this file."))
    }

    private func keep(_ file: SourceFile, as key: String) -> SourceFile {
        sourceCopies.removeAll { $0.key == key }
        sourceCopies.append((key, file))
        if sourceCopies.count > Self.sourceCopiesKept { sourceCopies.removeFirst() }
        return file
    }

    /// A picture of a video, before it is here. Nil when there is none to have, or none now.
    private func poster(of file: MediaFile) async -> Data? {
        while !Task.isCancelled, let session = transcript?.session {
            if status == .failed(.refused) || status == .failed(.incompatible) { return nil }
            if status == .connected, isTranscriptCurrent {
                guard hasPosters else { return nil }
                let reply = await request([
                    "type": "poster", "session": session, "path": file.path, "stamp": file.stamp ?? "",
                ])
                if !reply.wasDropped { return reply.piece?.data }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }

    /// Give the Mac `files`: `text` with their names there, or why it doesn't have them.
    private func upload(_ files: [Attachment], with text: String) async -> (String?, problem: String?) {
        guard !files.isEmpty else { return (text, nil) }
        guard uploadLimit != nil else { return (nil, "Update pcode on this computer to send attachments.") }
        var names: [String] = []
        for file in files {
            let id = UUID().uuidString
            var start = 0
            while start < file.data.count {
                let end = min(start + Self.pieceBytes, file.data.count)
                var piece = ["type": "upload", "file": id, "data": file.data[start..<end].base64EncodedString()]
                if end == file.data.count { piece["name"] = file.name }
                let reply = await request(piece)
                if let error = reply.error {
                    // Nothing was sent yet, so there is nothing to check for on the Mac.
                    return (nil, status == .connected
                        ? error : "The connection dropped before this was sent. Try again.")
                }
                if let name = reply.file, !name.isEmpty { names.append(name) }
                start = end
            }
        }
        return (SentMessage.compose(text, files: names), nil)
    }

    /// Stop what `session` is doing. Nil once it was told to, else why not.
    func stop(_ session: String) async -> String? {
        await request(["type": "stop", "session": session]).error
    }

    /// Change what `session` runs on, from its next request. Empty parts stay as they
    /// are. Nil once done, else why not.
    func tune(_ session: String, to choice: ModelChoice) async -> String? {
        await request([
            "type": "tune", "session": session, "model": choice.model, "effort": choice.effort,
        ]).error
    }

    /// Whether `profile` has received a usage response on this connection.
    func hasLoadedUsage(for profile: String?) -> Bool {
        plansByProfile[profile ?? ""] != nil
    }

    /// Switch the profile shown in Usage.
    func selectUsageProfile(_ id: String) {
        guard selectedUsageProfile != id else { return }
        selectedUsageProfile = id
        usageSelectionVersion += 1
    }

    private static func sameProfile(_ a: String, _ b: String) -> Bool {
        a.caseInsensitiveCompare(b) == .orderedSame
    }

    /// Update cached plans for `profile` (or the default profile when nil): what the Mac last
    /// read, or with `refresh` what the providers say now, which can take half a minute.
    /// Nil once done, else why not.
    func loadUsage(profile: String? = nil, refresh: Bool) async -> String? {
        let mac = server?.id
        var message: [String: Any] = ["type": "usage", "refresh": refresh]
        if let profile { message["profile"] = profile }
        let reply = await request(message)
        // Another computer or profile may have been picked while this one was asking.
        guard !Task.isCancelled, server?.id == mac else { return nil }
        if let profile, let current = selectedUsageProfile, !Self.sameProfile(current, profile) {
            return nil
        }
        return applyUsageReply(reply, requested: profile)
    }

    /// Apply a decoded `usage` reply to the per-profile cache and reconcile profile selection.
    func applyUsageReply(_ reply: Reply, requested: String?) -> String? {
        if reply.wasDropped { return "The connection dropped." }
        var reconciledToFallback = false
        if let profiles = reply.profiles {
            usageProfiles = profiles
            let valid = Set(profiles.map(\.id))
            plansByProfile = plansByProfile.filter { valid.contains($0.key) }
            if let current = selectedUsageProfile {
                if !valid.contains(current) {
                    selectedUsageProfile = profiles.first?.id
                    usageSelectionVersion += 1
                    reconciledToFallback = true
                }
            } else if let returned = reply.profile, !returned.isEmpty, valid.contains(returned) {
                selectedUsageProfile = returned
            } else {
                selectedUsageProfile = profiles.first?.id
            }
        }
        let isProfileAware = reply.profiles != nil || reply.profile != nil
        if !isProfileAware {
            // An error-only reply without profile metadata shouldn't wipe known profiles.
            if let error = reply.error {
                if let requested, let current = selectedUsageProfile, !Self.sameProfile(current, requested) {
                    return nil
                }
                return error
            }
            // An older Mac doesn't support profiles: never file its answer under a named profile.
            if requested != nil || !usageProfiles.isEmpty {
                usageProfiles = []
                plansByProfile = [:]
                if selectedUsageProfile != nil {
                    selectedUsageProfile = nil
                    usageSelectionVersion += 1
                }
            }
            if let plans = reply.plans {
                plansByProfile[""] = plans
            }
            return nil
        }
        if let error = reply.error {
            if reconciledToFallback { return nil }
            if let requested, let current = selectedUsageProfile, !Self.sameProfile(current, requested) {
                return nil
            }
            return error
        }
        if let plans = reply.plans {
            let returned = (reply.profile?.isEmpty == false ? reply.profile : nil) ?? selectedUsageProfile ?? ""
            if let requested, !returned.isEmpty, !Self.sameProfile(returned, requested) {
                return nil
            }
            if selectedUsageProfile == nil, !returned.isEmpty {
                selectedUsageProfile = returned
            }
            plansByProfile[returned] = plans
        }
        return nil
    }

    /// Start or fork a session. Returns at once: `Launch.id` names it from here on, also once the
    /// Mac has made it (`launched`). `replacing` is one that failed and was edited since.
    func launch(_ launch: Launch, replacing old: String? = nil) {
        // Tried again meanwhile: a second one would do the same work beside it.
        if let old, !launches.contains(where: { $0.id == old && $0.problem != nil }) { return }
        var launch = launch
        launch.server = server?.id
        launch.problem = nil
        launches.insert(launch, at: 0)
        if launch.hasMessage {
            outbox[launch.id] = [Outgoing(
                text: launch.text, files: launch.files, server: launch.server, opens: true, state: .sending)]
        }
        if let old {
            outbox[old]?.removeAll(where: \.opens)
            rename(old, to: launch.id)
            launches.removeAll { $0.id == old }
        }
        run(launch)
    }

    enum Started: Equatable {
        case started
        /// The Mac has yet to answer. What becomes of it is in the list.
        case starting
        case failed(String)
    }

    /// `launch` for someone who waits to be told. One that can't go out stays in the list, to
    /// try again, like any other that failed.
    func start(_ launch: Launch, on server: Server, within seconds: Double) async -> Started {
        await stayingConnected {
            _ = await reach(server, within: seconds / 2) { status == .connected }
            guard self.server?.id == server.id else {
                // Another was picked meanwhile. The prompt is not for that one.
                var launch = launch
                (launch.server, launch.problem) = (server.id, "Pcode switched to another computer.")
                addFailed(launch)
                return .failed("Pcode switched to another computer.")
            }
            self.launch(launch)
            var state = Started.starting
            await wait(seconds / 2) {
                let item = launches.first { $0.id == launch.id }
                // A session that runs without its message has the reason on the message.
                let sent = launched[launch.id].flatMap { opening(of: $0.session) }?.state
                if let problem = item?.problem {
                    state = .failed(problem)
                } else if case .failed(let problem) = sent {
                    state = .failed(problem)
                } else if item == nil {
                    state = .started
                }
                return state != .starting
            }
            return state
        }
    }

    /// Ask `server` where a session can start. Nil when it can't be reached.
    func loadProjects(of server: Server, within seconds: Double) async -> [Project]? {
        await stayingConnected {
            await reach(server, within: seconds) { areProjectsCurrent } ? projects : nil
        }
    }

    /// Where a session could start when `server` last said: known at once, and without a connection.
    func knownProjects(of server: Server) -> [Project] {
        if areProjectsCurrent, server.id == self.server?.id { return projects }
        guard let data = defaults.data(forKey: Self.projectsKey(server.id)) else { return [] }
        return (try? JSONDecoder().decode([Project].self, from: data)) ?? []
    }

    /// Drop what is kept for a computer that was removed: nothing shows it any more.
    func forgetKept(for server: UUID) {
        for launch in launches where launch.server == server { outbox[launch.id] = nil }
        launches.removeAll { $0.server == server }
        defaults.removeObject(forKey: Self.projectsKey(server))
    }

    nonisolated static func projectsKey(_ server: UUID) -> String { "projects.\(server.uuidString)" }

    private func saveProjects() {
        guard let server, let data = try? JSONEncoder().encode(projects) else { return }
        let key = Self.projectsKey(server.id)
        let old = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Project].self, from: $0) }
        guard old != projects else { return }
        defaults.set(data, forKey: key)
        if Set(old ?? []) != Set(projects) { onProjects() }
    }

    /// Keep the connection for `work`, and no longer if nobody is looking: an action for Siri
    /// runs while the app is out of sight.
    private func stayingConnected<Result>(_ work: () async -> Result) async -> Result {
        deliveries += 1
        defer { delivered() }
        if UIApplication.shared.applicationState == .background { leave() }
        return await work()
    }

    private func addFailed(_ launch: Launch) {
        launches.append(launch)
        outbox[launch.id] = [Outgoing(
            text: launch.text, files: launch.files, server: launch.server, opens: true,
            state: .failed(launch.problem ?? ""))]
    }

    /// A first message that didn't go out, for the next time the app runs. One from Siri may
    /// not have been on screen yet.
    private struct SavedLaunch: Codable, Equatable {
        let server: UUID
        let project: Project
        let text: String
        let model: String
        let effort: String
        var contextLimit: Int?
        let problem: String
    }
    private static let failedLaunchesKey = "failedLaunches"

    private func saveFailedLaunches() {
        let failed = launches.compactMap { launch -> SavedLaunch? in
            // Files are too large to keep here, and without them the message may make no sense.
            guard case .new(let project) = launch.source, launch.files.isEmpty,
                  let server = launch.server, let problem = launch.problem else { return nil }
            return SavedLaunch(
                server: server, project: project, text: launch.text, model: launch.choice.model,
                effort: launch.choice.effort, contextLimit: launch.settings.contextLimit, problem: problem)
        }
        guard !failed.isEmpty || defaults.object(forKey: Self.failedLaunchesKey) != nil else { return }
        defaults.set(failed.isEmpty ? nil : try? JSONEncoder().encode(failed), forKey: Self.failedLaunchesKey)
    }

    private func restoreFailedLaunches() {
        guard let data = defaults.data(forKey: Self.failedLaunchesKey),
              let failed = try? JSONDecoder().decode([SavedLaunch].self, from: data) else { return }
        for saved in failed {
            addFailed(Launch(
                source: .new(saved.project), text: saved.text,
                choice: ModelChoice(model: saved.model, effort: saved.effort),
                settings: StartSettings(contextLimit: saved.contextLimit),
                server: saved.server, problem: saved.problem))
        }
    }

    /// Connect to `server`, or wait for the connection on its way, until `isDone`. False too when
    /// another computer is picked meanwhile.
    private func reach(_ server: Server, within seconds: Double, until isDone: () -> Bool) async -> Bool {
        if self.server?.id != server.id || status == .disconnected { connect(to: server) } else { retry() }
        await wait(seconds) {
            isDone() || self.server?.id != server.id
                || status == .failed(.refused) || status == .failed(.incompatible)
        }
        return self.server?.id == server.id && isDone()
    }

    /// Look a few times a second until `isDone`. False when it took too long.
    @discardableResult
    private func wait(_ seconds: Double, until isDone: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !isDone() {
            guard ContinuousClock.now < deadline, (try? await Task.sleep(for: .milliseconds(50))) != nil else { return false }
        }
        return true
    }

    /// What a fork of `target` starts with, if that conversation is the one open.
    func rows(for target: ForkTarget, hasMessage: Bool) -> [Row] {
        guard let transcript, transcript.isLoaded, key(transcript.session) == key(target.session) else { return [] }
        return Launch.rows(of: target, in: transcript.rows, hasMessage: hasMessage)
    }

    /// Try one that failed again.
    func relaunch(_ id: String) {
        guard let index = launches.firstIndex(where: { $0.id == id && $0.problem != nil }) else { return }
        launches[index].problem = nil
        if let item = opening(of: id) { update(item.id) { $0.state = .sending } }
        showAgain(launches[index])
        run(launches[index])
    }

    /// Forget one that failed, with its message.
    func discard(_ launch: Launch) {
        guard launches.contains(where: { $0.id == launch.id && $0.problem != nil }) else { return }
        launches.removeAll { $0.id == launch.id }
        outbox[launch.id] = nil
        drafts[launch.id] = nil
        attachments[launch.id] = nil
        quotes[launch.id] = nil
        problems[launch.id] = nil
    }

    /// Those of the computer it is connected to.
    var launchesHere: [Launch] { launches.filter { $0.server == server?.id } }

    /// The first message of `session`, until its conversation has it.
    func opening(of session: String) -> Outgoing? { outgoing(to: session).first(where: \.opens) }

    /// The name of the project it is in: a fork's is the one it goes on from.
    func project(of launch: Launch) -> String? {
        switch launch.source {
        case .new(let project): project.name
        case .fork(let target, _): sessions.first { $0.isNamed(target.session) }?.project
        }
    }

    /// What `session` was started as from here, if it was since this app opened.
    func origin(of session: String) -> Launch? {
        launches.first { $0.id == session } ?? launched.values.first { key($0.session) == key(session) }?.launch
    }

    private func run(_ launch: Launch) {
        deliveries += 1
        Task {
            defer { delivered() }
            let start = ContinuousClock.now
            let reply = await ask(for: launch)
            let outcome = reply.session ?? (reply.wasDropped ? "dropped" : "failed")
            trail.note("\(launch.progress.lowercased()) gave \(outcome) after \(Self.seconds(since: start))")
            finish(launch, reply)
        }
    }

    /// What a session started in `project` on `model` gets, or nil if the Mac can't say.
    func startOptions(project: String, model: String) async -> StartOptions? {
        guard hasStartOptions, !project.isEmpty else { return nil }
        return await request(["type": "options", "project": project, "model": model]).options
    }

    private func ask(for launch: Launch) async -> Reply {
        let (message, problem) = await upload(launch.files, with: launch.text)
        guard let message else { return Reply(error: problem) }
        if let item = opening(of: launch.id) {
            let wanted = message.trimmingCharacters(in: .whitespacesAndNewlines)
            update(item.id) { item in
                item.message = message
                item.shownBefore = launch.rows.count {
                    $0.kind == "prompt" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == wanted
                }
            }
        }
        var payload: [String: Any]
        switch launch.source {
        case .new(let project):
            payload = [
                "type": "start", "project": project.path, "text": message,
                "model": launch.choice.model, "effort": launch.choice.effort,
            ]
            if let limit = launch.settings.contextLimit { payload["context_limit"] = limit }
        case .fork(let target, _):
            let choice = ForkTarget.modelDelta(from: target.choice, to: launch.choice)
            payload = ["type": "fork", "session": key(target.session)]
            if let turn = target.turn, !turn.isEmpty { payload["turn"] = turn }
            if launch.hasMessage { payload["text"] = message }
            if !choice.model.isEmpty { payload["model"] = choice.model }
            if !choice.effort.isEmpty { payload["effort"] = choice.effort }
        }
        return await request(payload)
    }

    private func finish(_ launch: Launch, _ reply: Reply) {
        guard let index = launches.firstIndex(where: { $0.id == launch.id }) else { return }
        let item = opening(of: launch.id)
        guard let session = reply.session else {
            let problem = reply.error ?? "Your Mac did not say what became of it."
            launches[index].problem = problem
            if let item { update(item.id) { $0.state = .failed(problem) } }
            return showAgain(launches[index])
        }
        launches.remove(at: index)
        launched[launch.id] = (session, launch)
        let name = key(session)
        rename(launch.id, to: name)
        if let draft = reply.draft, !launch.hasMessage {
            // Before anything typed since.
            drafts[name] = [draft, drafts[name] ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        if let item {
            // With an error it is running, only without the message, which can be sent again.
            update(item.id) { $0.state = reply.error.map(Outgoing.State.failed) ?? .sent }
            if reply.error == nil { Task { await letGo(of: item.id, in: session) } }
        } else if let error = reply.error {
            problems[name] = error
        }
        if transcript?.session == launch.id {
            transcript?.session = session
            open(session)
        }
        deliver(to: name)
    }

    /// Its conversation, if it is the one on screen, after it failed or was tried again.
    private func showAgain(_ launch: Launch) {
        if transcript?.session == launch.id { transcript = Transcript(of: launch) }
    }

    /// Drop a first message the Mac has and shows in other words. It stays while the conversation
    /// comes in and the session has yet to take it.
    private func letGo(of item: UUID, in session: String) async {
        var seconds = 0
        while seconds < 3, outbox.values.contains(where: { $0.contains { $0.id == item } }) {
            try? await Task.sleep(for: .seconds(1))
            guard let transcript, key(transcript.session) == key(session) else { break }
            if transcript.preview == nil, transcript.queued.isEmpty { seconds += 1 }
        }
        for key in outbox.keys { outbox[key]?.removeAll { $0.id == item } }
    }

    /// Give the Mac what iOS said about crashes, once what the user waits for is here.
    private func offerReports() {
        guard takesReports, !hasOfferedReports, !isSendingReports, status == .connected, isListCurrent,
              transcript == nil || isTranscriptCurrent else { return }
        hasOfferedReports = true
        isSendingReports = true
        Task {
            for report in reports.pending() where await send(report) { reports.remove(report) }
            isSendingReports = false
        }
    }

    /// Whether the Mac has it now. Else it goes the next time.
    private func send(_ report: URL) async -> Bool {
        let read = Task.detached { try? Data(contentsOf: report) }
        guard let data = await read.value else { return false }
        let id = UUID().uuidString
        for start in stride(from: 0, to: data.count, by: Self.reportPieceBytes) {
            let piece = data[start..<min(start + Self.reportPieceBytes, data.count)]
            let reply = await request(["type": "upload", "file": id, "data": piece.base64EncodedString()])
            guard reply.error == nil else { return false }
        }
        let name = report.deletingPathExtension().lastPathComponent
        return await request(["type": "report", "file": id, "name": name]).error == nil
    }

    private func request(_ message: [String: Any]) async -> Reply {
        guard status == .connected else { return Reply(error: "Not connected to your Mac.", wasDropped: true) }
        let tag = UUID().uuidString
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting[tag] = continuation
                send(message.merging(["tag": tag]) { $1 })
            }
        } onCancel: {
            // Whoever asked no longer waits, even if the Mac never answers.
            Task { @MainActor [weak self] in
                self?.waiting.removeValue(forKey: tag)?.resume(returning: Reply(error: "This was stopped.", wasDropped: true))
            }
        }
    }

    private func dropped() {
        isListCurrent = false
        areProjectsCurrent = false
        isTranscriptCurrent = false
        stopReading()
        // The Mac may not have heard that the open session was read: read it again once back.
        if let transcript, pendingUnread[key(transcript.session)]?.value == false { openReadMark = nil }
        let dropped = waiting.values
        waiting = [:]
        for continuation in dropped {
            continuation.resume(returning: Reply(
                error: "The connection dropped. Check whether it arrived before trying again.", wasDropped: true))
        }
    }

    /// One connection, start to end. False when trying again would end the same way.
    private func run() async -> Bool {
        guard let server else { return false }
        // While retrying, keep saying what went wrong.
        if case .failed = status {} else { status = .connecting }
        guard let key = phoneKey() else {
            status = .failed(.unreachable("This device's key can't be read. Unlock it and try again."))
            return true
        }
        let dialer = Dialer(
            to: server, as: key, name: UIDevice.current.name, limit: answerSeconds, headStart: headStart,
            relayFirst: directStalls)
        self.dialer = dialer
        channel = nil
        answersPings = false
        wentSilent = false
        var watch: Task<Void, Never>?
        defer { watch?.cancel() }
        do {
            let opened = try await dialer.open()
            let (socket, channel) = (opened.socket, opened.channel)
            defer { socket.cancel(with: .goingAway, reason: nil) }
            self.socket = socket
            self.channel = channel
            address = opened.address
            if !isRelayed { foundNoWay = false }
            watch = Task { [weak self] in await self?.watch(socket) }
            if server.access.code != nil { forgetCode(of: server) }
            while true {
                let message = try await channel.receive()
                guard !Task.isCancelled else { return false }
                guard receive(try JSONDecoder().decode(ServerMessage.self, from: message)) else { return false }
            }
        } catch let refusal as SecureChannel.Refusal {
            guard !Task.isCancelled else { return false }
            status = .failed(refusal == .incompatible ? .incompatible : .refused)
            dropped()
            return false
        } catch {
            guard !Task.isCancelled else { return false }
            if status == .connected {
                status = .failed(.lost)
            } else {
                let unreachable = error as? Dialer.Unreachable
                let isSilent = wentSilent || unreachable?.isSilent == true
                status = .failed(.unreachable(NoAnswer.reason(
                    for: isSilent ? URLError(.timedOut) : unreachable?.error ?? error, hasRelay: server.hasRelay)))
            }
            dropped()
            return true
        }
    }

    private func watch(_ socket: URLSessionWebSocketTask) async {
        try? await Task.sleep(for: .seconds(answerSeconds))
        while !Task.isCancelled, self.socket === socket {
            guard status == .connected else { return giveUp(on: socket) }
            await pingSocket()
            if isRelayed { Task { await goDirect() } }
            try? await Task.sleep(for: .seconds(Self.pingSeconds))
        }
    }

    /// Leave the relay once the computer can be reached without it.
    private func goDirect() async {
        guard let server, let socket, !foundNoWay, !directStalls, !isLookingForWay else { return }
        isLookingForWay = true
        defer { isLookingForWay = false }
        let direct = server.addresses.filter { !Server.isRelay($0) }
        for address in direct {
            guard await Machines.ask(address, of: server).0 == .answered else { continue }
            // Not under a request, which would fail, nor in place of a connection made since.
            guard self.socket === socket, status == .connected, waiting.isEmpty, deliveries == 0 else { return }
            // If it ends at the relay again, not before the network changes.
            foundNoWay = true
            return connect(to: server, again: true)
        }
    }

    /// The phone has another network, or its VPN went on or off.
    func networkChanged() {
        (foundNoWay, directStalls) = (false, false)
        guard status == .connected else { return retry() }
        Task {
            await pingSocket()
            if isRelayed { await goDirect() }
        }
    }

    /// It works once, and from now on this phone's key is enough.
    private func forgetCode(of server: Server) {
        guard var changed = self.server, changed.id == server.id else { return }
        changed.access.code = nil
        // Not used unless it is saved: the next launch would come with the one before.
        if onAccess(changed) { self.server = changed }
    }

    /// Where the computer says it is, for the next time: a relay that was turned on, say.
    private func learn(_ addresses: [String]) {
        guard var changed = server else { return }
        changed.learn(addresses, over: address)
        if changed != server, onAccess(changed) { server = changed }
    }

    private func giveUp(on socket: URLSessionWebSocketTask) {
        guard self.socket === socket else { return }
        wentSilent = true
        directStalls = address != nil && !isRelayed && server?.hasRelay == true
        // `receive` ends with it, which reports it and reconnects.
        socket.cancel(with: .goingAway, reason: nil)
    }

    /// An open socket proves nothing: it stays open when the computer goes to sleep.
    private func pingSocket() async {
        guard let socket, let server else { return }
        let start = ContinuousClock.now
        let isLoading = !isListCurrent || (transcript != nil && !isTranscriptCurrent)
        let deadline = isLoading ? loadingSeconds : answerSeconds
        let answered = answersPings
            ? await isAnswered(within: deadline) : await Self.isAnswered(over: socket, within: deadline)
        guard self.socket === socket else { return }
        if answered {
            machines.heard(from: server.id, after: Machines.milliseconds(since: start))
        } else {
            giveUp(on: socket)
        }
    }

    /// Ask the computer, in the encrypted channel: a relay can't answer in its place.
    private func isAnswered(within seconds: Double) async -> Bool {
        let asking = Task { await request(["type": "ping"]) }
        let limit = Task {
            try await Task.sleep(for: .seconds(seconds))
            asking.cancel()
        }
        defer { limit.cancel() }
        return await asking.value.error == nil
    }

    /// Ask with the socket's own ping, for a pcode from before the other.
    private static func isAnswered(over socket: URLSessionWebSocketTask, within seconds: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            socket.sendPing { once.resume($0 == nil) }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.resume(false)
            }
        }
    }

    /// Keep what was typed for and sent to a session that has another name now.
    private func rename(_ old: String, to new: String) {
        if let draft = drafts.removeValue(forKey: old) { drafts[new] = draft }
        if let picked = quotes.removeValue(forKey: old) { quotes[new] = picked }
        if let items = outbox.removeValue(forKey: old) { outbox[new, default: []] += items }
        if let files = attachments.removeValue(forKey: old) { attachments[new] = files }
        if let edit = editing.removeValue(forKey: old) { editing[new] = edit }
        if submittingEdit.remove(old) != nil { submittingEdit.insert(new) }
        if let problem = problems.removeValue(forKey: old) { problems[new] = problem }
        if let selected = sideSelectedThread.removeValue(forKey: old) { sideSelectedThread[new] = selected }
        if let notice = sideReadyNotice, notice.session == old {
            sideReadyNotice = SideReadyNotice(session: new, thread: notice.thread, asideID: notice.asideID)
        }
        let prefix = "\(old)|"
        for (draftKey, draft) in sideDrafts where draftKey.hasPrefix(prefix) {
            sideDrafts.removeValue(forKey: draftKey)
            sideDrafts["\(new)|\(draftKey.dropFirst(prefix.count))"] = draft
        }
        for (attachKey, files) in sideAttachments where attachKey.hasPrefix(prefix) {
            sideAttachments.removeValue(forKey: attachKey)
            sideAttachments["\(new)|\(attachKey.dropFirst(prefix.count))"] = files
        }
        for (quoteKey, picked) in sideQuotes where quoteKey.hasPrefix(prefix) {
            sideQuotes.removeValue(forKey: quoteKey)
            sideQuotes["\(new)|\(quoteKey.dropFirst(prefix.count))"] = picked
        }
        for (targetKey, choice) in sideTargets where targetKey.hasPrefix(prefix) {
            sideTargets.removeValue(forKey: targetKey)
            sideTargets["\(new)|\(targetKey.dropFirst(prefix.count))"] = choice
        }
        for (probKey, prob) in sideProblems where probKey.hasPrefix(prefix) {
            sideProblems.removeValue(forKey: probKey)
            sideProblems["\(new)|\(probKey.dropFirst(prefix.count))"] = prob
        }
        for subKey in submittingSide where subKey.hasPrefix(prefix) {
            submittingSide.remove(subKey)
            submittingSide.insert("\(new)|\(subKey.dropFirst(prefix.count))")
        }
        for (draftKey, draft) in questionDrafts where draftKey.hasPrefix(prefix) {
            questionDrafts.removeValue(forKey: draftKey)
            questionDrafts["\(new)|\(draftKey.dropFirst(prefix.count))"] = draft
        }
        for (settledKey, when) in settledQuestions where settledKey.hasPrefix(prefix) {
            settledQuestions.removeValue(forKey: settledKey)
            settledQuestions["\(new)|\(settledKey.dropFirst(prefix.count))"] = when
        }
    }

    /// Not private, so tests can say what the Mac would.
    @discardableResult
    func receive(_ message: ServerMessage) -> Bool {
        switch message {
        case .hello(let version, let uploadLimit, let pings, let usage, let fork, let edit, let readSync, let pinSync, let doneSync, let reports, let questions, let posters, let options, let asides, let addresses):
            guard version == Self.version else {
                status = .failed(.incompatible)
                return false
            }
            status = .connected
            self.uploadLimit = uploadLimit
            answersPings = pings
            hasUsage = usage
            canFork = fork
            hasStartOptions = options
            canEdit = edit
            syncsRead = readSync
            syncsPins = pinSync
            syncsDone = doneSync
            takesReports = reports
            hasQuestions = questions
            hasAsides = asides
            hasPosters = posters
            hasOfferedReports = false
            learn(addresses)
            for session in outbox.keys { deliver(to: session) }
            if let server { machines.heard(from: server.id) }
            // Back after a drop: the Mac no longer knows what was open.
            if let session = transcript?.session { open(session) }
        case .sessions(let sessions, let spaces):
            let watched = sessionOnScreen.map { (session: $0, wasUnread: hasUnread($0)) }
            self.sessions = sessions
            self.spaces = spaces
            isListCurrent = true
            // One opened as it started went by its host, and now has an ID of its own.
            for session in sessions {
                guard let host = session.host, !host.isEmpty, host != session.id else { continue }
                rename(host, to: session.id)
            }
        var liveKeys = Set(sessions.compactMap { session -> String? in
            guard let pending = session.question, !pending.questions.isEmpty else { return nil }
            return questionKey(pending, in: session.id)
        })
        if let transcript, let pending = transcript.question, !pending.questions.isEmpty {
            liveKeys.insert(questionKey(pending, in: transcript.session))
        }
        let inFlightKeys = Set(outbox.flatMap { sessionKey, items in
            items.compactMap { $0.questionID.map { "\(sessionKey)|\($0)" } }
        }).union(pendingDismissals)
        let now = ContinuousClock.now
        if !settledQuestions.isEmpty {
            settledQuestions = settledQuestions.filter { key, settledAt in
                liveKeys.contains(key)
                    || inFlightKeys.contains(key)
                    || settledAt.duration(to: now) < .seconds(5)
            }
        }
        if !questionDrafts.isEmpty {
            for (draftKey, draft) in questionDrafts where !liveKeys.contains(draftKey) {
                draft.cancelAdvance()
                questionDrafts.removeValue(forKey: draftKey)
            }
        }
            updateReading(after: watched)
            offerReports()
        case .projects(let projects):
            self.projects = projects
            areProjectsCurrent = true
            saveProjects()
        case .models(let models, let efforts, let frequent):
            frequentModels = frequent
            // Weakest first, after the model's own.
            self.efforts = efforts.filter { $0 == "default" } + efforts.filter { $0 != "default" }
            self.models = models
        case .done(let tag, let error, let session, let file, let diff, let piece, let media, let plans, let draft, let profile, let profiles, let options, let source, let thread):
            waiting.removeValue(forKey: tag)?.resume(returning: Reply(
                error: error.isEmpty ? nil : error,
                session: session?.isEmpty == false ? session : nil, file: file,
                patch: diff?.patch, cut: diff?.cut ?? false, colors: diff?.colors ?? [], piece: piece, media: media,
                plans: plans, draft: draft?.isEmpty == false ? draft : nil,
                profile: profile, profiles: profiles, options: options, source: source,
                thread: thread?.isEmpty == false ? thread : nil))
        default:
            if case .transcript(let session, let rows, _) = message, session == transcript?.session {
                if !isTranscriptCurrent { trail.note("transcript \(session) \(rows.count) rows\(sinceOpened)") }
                isTranscriptCurrent = true
                isCopy = false
                // One started here is laid out already.
                if transcript?.preview != nil { shown(session) }
            } else if case .ended(let session, _) = message, session == transcript?.session {
                isTranscriptCurrent = true
            } else if case .question(let session, let pending) = message, pending == nil {
                let prefix = "\(key(session))|"
                for (draftKey, draft) in questionDrafts where draftKey.hasPrefix(prefix) {
                    draft.cancelAdvance()
                    questionDrafts.removeValue(forKey: draftKey)
                }
            } else if case .asideChanged(let session, let aside) = message, session == transcript?.session {
                let wasRunning = transcript?.asides.first(where: { $0.id == aside.id })?.isRunning == true
                if wasRunning, aside.status == "answered", !aside.read {
                    sideReadyNotice = SideReadyNotice(
                        session: key(session), thread: aside.effectiveThread, asideID: aside.id)
                }
            }
            transcript?.apply(message)
            updateReading()
            settle()
            offerReports()
        }
        return true
    }

    func refreshModelOrder() { send(["type": "models"]) }

    private func send(_ message: [String: Any]) {
        guard status == .connected else { return }
        channel?.send(message)
    }
}

/// Resumes a continuation the first time only: a ping's answer and its deadline race, and
/// closing the socket can report a ping twice.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    func resume(_ value: Bool) {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
