import AppKit
import Combine
import Darwin
import Foundation
import GhosttyKit
import SwiftUI

/// Drives the live `TranscriptDocumentView` that renders a workspace session.
///
/// Connects via `HostSocketClient` (`observe_transcript` v1) to the session's
/// background host (`pcode --host`), preloading settled `transcript.jsonl` history
/// while a resumed session's host boots and publishing `ConnectionState` so the
/// pane can show native error cards (and, in terminal panes, startup and
/// host-stopped ones) instead of tailing the journal.
/// A prompt the native composer showed before the host echoed it.
struct LocalPrompt: Equatable {
    static let idPrefix = "local-prompt-"
    let id: String
    let text: String
    /// Delivered to the host, so its echo may now arrive.
    var sent = false
}

final class LiveTranscriptController: ObservableObject {
    enum ConnectionState: Equatable {
        /// Waiting for the session host to boot and open its socket.
        case starting
        /// Connected to the session host's `observe_transcript` stream.
        case connected
        /// Automatically relaunching a session host that didn't start or stopped unexpectedly.
        case relaunching(attempt: Int, maxAttempts: Int)
        /// The session host stopped or disconnected; polling to reconnect (e.g. across `/restart`).
        case hostStopped(String)
        /// The session host failed to start even after automatic retries; user can click Reopen.
        case failedToStart(String)
        /// The session host reported a handshake or protocol error.
        case error(String)

        /// Waiting for a host to come up, not yet failed or disconnected.
        var isAwaitingBoot: Bool {
            switch self {
            case .starting, .relaunching: true
            default: false
            }
        }

        var showsAction: Bool {
            switch self {
            case .failedToStart, .error: return true
            case .starting, .connected, .relaunching, .hostStopped: return false
            }
        }
    }

    /// Result of asking the workspace to relaunch a pane's missing or dead host.
    enum RelaunchOutcome: Equatable {
        /// A fresh pane/host was launched; the current controller will be replaced or reconnect.
        case relaunched(attempt: Int, maxAttempts: Int)
        /// The host is still legitimately booting or waiting for user input; keep polling.
        case keepWaiting
        /// Automatic retries are exhausted or relaunch is unsafe (e.g. open in another terminal).
        case failed(String)
    }

    @Published var paceMode: StreamingPaceMode = StreamingPaceMode.loadDefaultFromPreferences()
    /// Busy, prompt state, turn outcome and session id as the session host reports them.
    @Published private(set) var sessionState = HostSessionState()
    /// Host connection lifecycle state for native startup, error and host-stopped cards.
    @Published private(set) var connectionState: ConnectionState = .starting
    /// Whether the transcript this controller draws into shows any row
    /// (`BlankPane`: a pane with rows isn't blank).
    @Published private(set) var hasItems = false
    /// The transcript's find bar is up, as its scroll view reports it.
    @Published var findBarShown = false

    /// Asked when the host does not appear in time (or when the user clicks Reopen).
    /// Receives `(isManual, unavailableDuration)` where `unavailableDuration` is how long
    /// the host has been missing/unreachable in this wait cycle.
    var onRequestRelaunch: ((_ isManual: Bool, _ unavailableDuration: TimeInterval) -> RelaunchOutcome)?
    /// Forwarded every decoded host event (including initial history and catch-up calls)
    /// so the pane's Session Inspector stores stay in sync with the transcript.
    var onHostEvent: ((HostEvent) -> Void)?
    /// A remounted pane can already be showing the live team. A journal alone would
    /// settle those workers before the host sends their outstanding calls.
    var deferInspectorPreload: (() -> Bool)?
    private var deferredInspectorHistory: [HostEvent]?
    /// Apply a history and its catch-up as a single inspector snapshot.
    var coalescingHostEvents: ((() -> Void) -> Void)?
    /// Called when `preloadJournal` recovers a settled plan from `transcript.jsonl`
    /// before the session host has attached.
    var onPlanPreloaded: (([PlanItem]) -> Void)?
    var onActiveAgentCount: ((Int) -> Void)?
    var onWorkerActivity: (([WorkerActivity]) -> Void)?
    /// Live `thinking_mode` already known by an attached composer session (covers hosts
    /// started before `HostEntry.show_thinking` existed, without waiting for `welcome`).
    var liveThinkingMode: (() -> String?)?
    var maxRelaunchAttempts: Int = 2

    private let socketClient = HostSocketClient()
    private let resolveSocketPath: ((String?, String?) -> String?)?
    private let resolveShowThinking: ((String?, String?) -> Bool?)?
    private let retryInterval: TimeInterval
    private let hostStartTimeout: TimeInterval
    private let hostStoppedTimeout: TimeInterval
    private let now: () -> Date
    private var reducer: TranscriptEventReducer?
    private weak var documentView: TranscriptDocumentView?
    private var attachedSessionID: String?
    private var attachedHostID: String?
    /// The host id confirmed by `welcome`, even when attached by `sessionID` alone.
    private var connectedHostID: String?
    private var connectedSocketPath: String?
    /// The settled history the transcript shows now and nothing since, so a host's
    /// welcome carrying the same history needs no redraw. Nil once anything else
    /// (a live event, a catch-up replay) has been drawn on top.
    private var shownHistory: [HostEvent]?
    /// Monotonically incremented on every `shownHistory` write so `onReady` can validate
    /// off-thread `decodeWelcome` checks and `history_unchanged` in O(1) on main.
    private(set) var shownHistoryToken: UInt64 = 0
    /// Complete-line stamp of `transcript.jsonl` corresponding to `shownHistory` (either
    /// from disk preload or echoed as `history_stamp` in a previous welcome).
    private(set) var shownHistoryStamp: HostSocketClient.KnownHistory?
    /// Guards against retrying `connectToHost(allowKnownHistory: false)` more than once
    /// for the same `attachGeneration` if a server spuriously replies `history_unchanged`.
    private var retriedWithoutKnownHistoryGeneration: UInt64?

    private func setShownHistory(
        _ events: [HostEvent]?,
        stamp: HostSocketClient.KnownHistory? = nil
    ) {
        shownHistory = events
        shownHistoryStamp = events != nil ? stamp : nil
        shownHistoryToken &+= 1
        if isConnectingSocket {
            socketClient.updateExpectedHistory(events.map {
                HostSocketClient.ExpectedHistory(token: shownHistoryToken, events: $0)
            })
        }
    }
    /// A host's history has been drawn for this attach: a slower disk preload must not replace it.
    private var hostHistoryDrawn = false
    /// Off screen with its rows kept (`park()`): showing the same view again only reconnects.
    private(set) var isParked = false
    /// Off screen with its rows kept and still connected (`park()`): a session that was working
    /// goes on updating its rows, unmounted, so showing the view again has nothing to load.
    private(set) var isWarm = false
    /// Rows were drawn since it went warm, so the scroll position it left is out of date.
    private(set) var drewWhileWarm = false
    /// The session journal's size and mtime when parked: if it changed, the rows are stale.
    private var parkedJournalStamp: JournalStamp?
    private var isHydratingInspectorFromJournal = false
    private var bufferedInspectorLiveEvents: [HostEvent] = []
    private var isConnectingSocket = false
    private var attachGeneration: UInt64 = 0
    private var hostRetryTimer: Timer?
    /// When the current host-unavailable wait began (preserved across failed connect retries).
    private var unavailableSince: Date?
    /// When the current timeout window started (reset on `.keepWaiting` / `.relaunched`).
    private var waitStartedAt: Date?
    private var waitingAfterStop = false
    /// Prompts the native composer sent before its host attached (`showLocalPrompt`).
    @Published private var localPrompts: [LocalPrompt] = []
    private var localPromptCounter = 0

    init(
        retryInterval: TimeInterval = 0.5,
        hostStartTimeout: TimeInterval = 10.0,
        hostStoppedTimeout: TimeInterval = 6.0,
        now: @escaping () -> Date = Date.init,
        resolveSocketPath: ((String?, String?) -> String?)? = nil,
        resolveShowThinking: ((String?, String?) -> Bool?)? = nil,
        sessionRoot: URL? = nil
    ) {
        self.sessionRoot = sessionRoot
        self.retryInterval = retryInterval
        self.hostStartTimeout = hostStartTimeout
        self.hostStoppedTimeout = hostStoppedTimeout
        self.now = now
        self.resolveSocketPath = resolveSocketPath
        self.resolveShowThinking = resolveShowThinking
    }

    /// Where saved sessions live: `SessionInfo.root` unless a test says otherwise.
    private let sessionRoot: URL?
    private var sessionsRoot: URL { sessionRoot ?? SessionInfo.root }

    private func journalStamp(_ sessionID: String) -> JournalStamp? {
        JournalStamp(path: sessionsRoot
            .appendingPathComponent(sessionID)
            .appendingPathComponent("transcript.jsonl").path)
    }

    private func resolveHostTarget(
        sessionID: String?,
        hostID: String?
    ) -> (hostID: String?, socketPath: String?, showThinking: String?) {
        if let resolveSocketPath {
            return (hostID, resolveSocketPath(sessionID, hostID), nil)
        }
        guard let target = SessionInfo.liveHostTarget(forSessionID: sessionID, hostID: hostID) else {
            return (hostID, nil, nil)
        }
        return (target.hostID, target.socketPath, target.showThinking)
    }

    private func resolveInitialShowThinking(
        sessionID: String?,
        hostID: String?,
        hostEntryMode: String?
    ) -> Bool {
        if let explicit = resolveShowThinking?(sessionID, hostID) {
            return explicit
        }
        return ThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: hostEntryMode,
            composerMode: liveThinkingMode?(),
            rememberedHostVisibility: ThinkingVisibility.rememberedVisibility(forHostID: hostID))
    }

    deinit {
        detach()
    }

    private static func normalizedSessionID(_ id: String?) -> String? {
        guard let id, !id.isEmpty, PCode.valid(id, length: 1...64) else { return nil }
        return id
    }

    private static func normalizedHostID(_ id: String?) -> String? {
        guard let id, !id.isEmpty, PCode.valid(id, length: 8...8, hex: true) else { return nil }
        return id
    }

    /// Whether attaching the parked view to `sessionID`/`hostID` would resume it as it is:
    /// the same session and host, and a journal that hasn't moved on since it parked.
    /// A warm one followed the journal, so it only has to still be connected.
    func canResume(sessionID: String?, hostID: String?) -> Bool {
        if isWarm {
            guard reducer != nil, isConnectedOrConnecting,
                  let session = Self.normalizedSessionID(sessionID), attachedSessionID == session
            else { return false }
            let host = Self.normalizedHostID(hostID)
            return host == attachedHostID || (host != nil && host == connectedHostID)
        }
        guard isParked, reducer != nil,
              let session = Self.normalizedSessionID(sessionID),
              attachedSessionID == session,
              attachedHostID == Self.normalizedHostID(hostID),
              let stamp = parkedJournalStamp
        else { return false }
        return journalStamp(session) == stamp
    }

    func attach(sessionID: String?, hostID: String? = nil, documentView: TranscriptDocumentView) {
        let normalizedSession = Self.normalizedSessionID(sessionID)
        let normalizedHost = Self.normalizedHostID(hostID)
        if isWarm {
            let resumes = self.documentView === documentView
                && canResume(sessionID: normalizedSession, hostID: normalizedHost)
            isWarm = false
            HangWatchdog.shared.record(resumes ? .resumeTranscript : .reloadTranscript)
            if resumes {
                attachedHostID = normalizedHost
                return
            }
            detach()
        }
        if isParked {
            if self.documentView === documentView,
               canResume(sessionID: normalizedSession, hostID: normalizedHost),
               let reducer
            {
                isParked = false
                HangWatchdog.shared.record(.resumeTranscript)
                resume(documentView: documentView, reducer: reducer)
                return
            }
            HangWatchdog.shared.record(.reloadTranscript)
            // Anything else (another view or session, or a journal that moved on while
            // hidden) starts over from disk, as an attach to a new view would.
            detach()
        }
        if attachedSessionID == normalizedSession && attachedHostID == normalizedHost && self.documentView === documentView {
            return
        }
        // If a brand-new session gains its session ID on turn 1 (or `/restart` swaps the host ID)
        // while we are already connected to that same host socket, keep the live stream intact.
        if self.documentView === documentView,
           let currentSocket = connectedSocketPath,
           let targetSocket = resolveHostTarget(sessionID: normalizedSession, hostID: normalizedHost).socketPath,
           currentSocket == targetSocket,
           (connectionState == .connected || isConnectingSocket)
        {
            attachedSessionID = normalizedSession ?? attachedSessionID
            attachedHostID = normalizedHost ?? attachedHostID
            if sessionState.sessionID.isEmpty, let normalizedSession {
                sessionState.sessionID = normalizedSession
            }
            return
        }
        // A saved session drawn from disk while its host boots gains a host ID once
        // the host is up. Keep the drawn rows and just aim the pending connection at
        // it: tearing down here would blank and redraw the transcript (a visible
        // flash), and the welcome already skips redrawing history that matches.
        if self.documentView === documentView,
           let normalizedSession,
           attachedSessionID == normalizedSession,
           !isConnectingSocket,
           connectionState.isAwaitingBoot,
           let reducer
        {
            if attachedHostID != normalizedHost {
                // The new host gets a full start window, as a fresh attach would.
                waitStartedAt = now()
            }
            attachedHostID = normalizedHost
            if let sockPath = resolveHostTarget(sessionID: normalizedSession, hostID: normalizedHost).socketPath {
                connectToHost(
                    socketPath: sockPath, generation: attachGeneration,
                    documentView: documentView, reducer: reducer)
            } else if hostRetryTimer == nil {
                startHostReconnectTimer(
                    generation: attachGeneration, documentView: documentView,
                    reducer: reducer, afterStop: false)
            }
            return
        }
        let wasAttachedToPrevious = (attachedSessionID != nil || attachedHostID != nil)
            && (attachedSessionID != normalizedSession || attachedHostID != normalizedHost)
        detach()
        attachGeneration &+= 1
        let gen = attachGeneration
        self.documentView = documentView
        documentView.onHasItemsChange = { [weak self, weak documentView] hasItems in
            guard let self, let documentView, self.documentView === documentView else { return }
            if self.hasItems != hasItems { self.hasItems = hasItems }
        }
        if self.hasItems != documentView.reportedHasItems {
            self.hasItems = documentView.reportedHasItems
        }
        self.attachedSessionID = normalizedSession
        self.attachedHostID = normalizedHost
        documentView.reveals.paceMode = paceMode
        resetSessionState(sessionID: normalizedSession ?? "")
        if wasAttachedToPrevious {
            onHostEvent?(.sessionMetadata(model: "", effort: "", context: "", rateLimitFallbackFrom: "", team: nil))
            onHostEvent?(.sessionContext(SessionContext()))
        }
        connectionState = .starting

        let newReducer = TranscriptEventReducer(documentView: documentView)
        newReducer.onActiveAgentCount = onActiveAgentCount
        newReducer.onWorkerActivity = onWorkerActivity
        self.reducer = newReducer

        guard normalizedSession != nil || normalizedHost != nil else {
            documentView.setItems([], pinToBottom: true)
            documentView.setShowThinking(
                resolveInitialShowThinking(sessionID: nil, hostID: nil, hostEntryMode: nil),
                animate: false)
            restoreLocalPrompts(after: [])
            // A brand-new 0-turn pane has no session/host id until pcode boots; still
            // watch for startup timeout so it can auto-relaunch if its host never appears.
            if onRequestRelaunch != nil {
                startHostReconnectTimer(generation: gen, documentView: documentView, reducer: newReducer, afterStop: false)
            }
            return
        }

        let target = resolveHostTarget(sessionID: normalizedSession, hostID: normalizedHost)
        let initialShowThinking = resolveInitialShowThinking(
            sessionID: normalizedSession,
            hostID: target.hostID,
            hostEntryMode: target.showThinking)
        documentView.setItems([], pinToBottom: true)
        documentView.setShowThinking(initialShowThinking, animate: false)
        restoreLocalPrompts(after: [])
        // Draw the saved conversation straight from disk, as Peek does, even when
        // a host is up: its welcome takes a round trip and a pass over the journal
        // in Python. When it lands with the same history, nothing is redrawn.
        preloadJournal(sessionID: normalizedSession, generation: gen, reducer: newReducer)
        if let sockPath = target.socketPath {
            connectToHost(socketPath: sockPath, generation: gen, documentView: documentView, reducer: newReducer)
        } else {
            startHostReconnectTimer(generation: gen, documentView: documentView, reducer: newReducer, afterStop: false)
        }
    }

    /// Whether the attached transcript's find bar (`⌘F`) is currently visible.
    var isFindBarVisible: Bool {
        (documentView?.enclosingScrollView as? TranscriptScrollView)?.isFindBarVisible == true
    }

    /// Hide the transcript's find bar (`⌘F`) if open; returns `true` if it was open.
    @discardableResult
    func dismissFindBar() -> Bool {
        guard let scrollView = documentView?.enclosingScrollView as? TranscriptScrollView,
              scrollView.isFindBarVisible else { return false }
        scrollView.textFinder.performAction(.hideFindInterface)
        return true
    }

    /// Mark the prompt of `turnID` as the one being edited in the composer (nil: none is).
    func markEditing(turnID: String?) {
        documentView?.setEditingTurn(turnID)
    }

    /// The edit was sent; what is folded below its prompt stays away until the new branch is here.
    func editWasSent() { documentView?.editWasSent() }

    /// The sent edit came to nothing and is not back in the composer either.
    func releaseSentEdit() { documentView?.releaseSentEdit() }

    /// Whether this controller is drawing into `documentView` (nil: into nothing).
    func isAttached(to documentView: TranscriptDocumentView?) -> Bool {
        self.documentView === documentView
    }

    /// The view left the screen but is kept for coming back to (`ParkedTranscripts`):
    /// stop listening to the host, as `detach()` does, but keep the rows, the reducer and
    /// what they show. A view showing a saved session's settled history and nothing since
    /// (`shownHistory`) does that, so the welcome on `resume` finds the same history and
    /// redraws nothing. One that drew live rows would have to be rebuilt from the journal, so
    /// it stays connected instead (`isWarm`). Returns false (nothing changed) when it can do
    /// neither, and the caller detaches.
    @discardableResult
    func park() -> Bool {
        // Still parked: its view was taken back but left again before `attach` resumed it.
        // Rejoining the window remounted its rows, so let them go again.
        if isParked || isWarm {
            documentView?.releaseCachesForParking()
            return true
        }
        if shownHistory == nil || sessionState.busy, reducer != nil,
           let documentView, !documentView.rawItems.isEmpty, attachedSessionID != nil, isConnectedOrConnecting {
            dismissFindBar()
            HangWatchdog.shared.record(.parkTranscript)
            documentView.releaseCachesForParking()
            drewWhileWarm = false
            isWarm = true
            return true
        }
        guard documentView != nil, reducer != nil, shownHistory != nil,
              let sessionID = attachedSessionID,
              let stamp = journalStamp(sessionID)
        else { return false }
        dismissFindBar()
        HangWatchdog.shared.record(.parkTranscript)
        documentView?.releaseCachesForParking()
        parkedJournalStamp = stamp
        attachGeneration &+= 1
        hostRetryTimer?.invalidate()
        hostRetryTimer = nil
        unavailableSince = nil
        waitStartedAt = nil
        waitingAfterStop = false
        socketClient.close()
        connectedHostID = nil
        connectedSocketPath = nil
        isConnectingSocket = false
        hostHistoryDrawn = false
        isHydratingInspectorFromJournal = false
        bufferedInspectorLiveEvents.removeAll()
        resetSessionState(sessionID: sessionID)
        connectionState = .starting
        isParked = true
        return true
    }

    private var isConnectedOrConnecting: Bool {
        isConnectingSocket || connectionState == .connected
    }

    /// A parked view is back: reconnect to its host over the rows already drawn.
    private func resume(documentView: TranscriptDocumentView, reducer: TranscriptEventReducer) {
        attachGeneration &+= 1
        let gen = attachGeneration
        connectionState = .starting
        if let sockPath = resolveHostTarget(sessionID: attachedSessionID, hostID: attachedHostID).socketPath {
            connectToHost(socketPath: sockPath, generation: gen, documentView: documentView, reducer: reducer)
        } else {
            startHostReconnectTimer(generation: gen, documentView: documentView, reducer: reducer, afterStop: false)
        }
    }

    func detach() {
        isParked = false
        isWarm = false
        parkedJournalStamp = nil
        attachGeneration &+= 1
        hostRetryTimer?.invalidate()
        hostRetryTimer = nil
        unavailableSince = nil
        waitStartedAt = nil
        waitingAfterStop = false
        socketClient.close()
        connectedHostID = nil
        connectedSocketPath = nil
        isConnectingSocket = false
        retriedWithoutKnownHistoryGeneration = nil
        setShownHistory(nil)
        deferredInspectorHistory = nil
        hostHistoryDrawn = false
        isHydratingInspectorFromJournal = false
        bufferedInspectorLiveEvents.removeAll()
        reducer = nil
        onActiveAgentCount?(0)
        onWorkerActivity?([])
        documentView?.onHasItemsChange = nil
        documentView = nil
        if hasItems { hasItems = false }
        attachedSessionID = nil
        attachedHostID = nil
        resetSessionState(sessionID: "")
    }

    /// Synchronously clear transcript rows when the composer receives `conversation_reset`
    /// so blank-state tracking can re-arm immediately without waiting on the observer socket.
    func clearForConversationReset() {
        setShownHistory(nil)
        reducer?.apply(.conversationReset, reveal: false)
        if reducer == nil {
            documentView?.setItems([], pinToBottom: true)
        }
        restoreLocalPrompts(after: [])
        if hasItems, localPrompts.isEmpty { hasItems = false }
        attachedSessionID = nil
        resetSessionState(sessionID: "")
    }

    /// Manually reopen/relaunch the session host from the error card's Reopen button.
    func reopenHost() {
        let outcome = triggerRelaunch(isManual: true)
        applyRelaunchOutcome(outcome, isManual: true)
        if hostRetryTimer == nil, !isConnectingSocket, let documentView, let reducer {
            startHostReconnectTimer(
                generation: attachGeneration,
                documentView: documentView,
                reducer: reducer,
                afterStop: waitingAfterStop)
        }
    }

    // MARK: - Native composer: prompts sent before the host attached

    /// Show `text` as the user's message now, before the host has it. The host's echo
    /// (`turn_started`, or `user` for steering and `!command`s) replaces it, so it shows once.
    func showLocalPrompt(_ text: String) {
        localPromptCounter += 1
        let entry = LocalPrompt(id: "\(LocalPrompt.idPrefix)\(localPromptCounter)", text: text)
        localPrompts.append(entry)
        guard let documentView else { return }
        // Following first: a row the reader is scrolled away from doesn't animate in.
        documentView.scrollToBottomAndPin()
        documentView.upsertItem(Self.localPromptItem(entry), reveal: true)
        documentView.scrollToBottomAndPin()
    }

    /// The host's pending messages, less those a stand-in row already shows: one sent
    /// while the session was starting is in the conversation, not waiting beside it.
    var visiblePendingPrompts: [PendingPrompt] {
        Self.pending(sessionState.pendingPrompts, shownAs: localPrompts)
    }

    /// `pending` without one entry per sent stand-in with its text (each covers one).
    static func pending(_ pending: [PendingPrompt], shownAs prompts: [LocalPrompt]) -> [PendingPrompt] {
        var shown = prompts.filter(\.sent).map(\.text)
        return pending.filter { prompt in
            guard let index = shown.firstIndex(of: prompt.text) else { return true }
            shown.remove(at: index)
            return false
        }
    }

    /// The composer sent every waiting prompt to the host: from now on an echo may answer them.
    func markLocalPromptsSent() {
        for index in localPrompts.indices { localPrompts[index].sent = true }
    }

    /// Drop prompts that will never be echoed (Ctrl+C cleared the queue before attach).
    func dropLocalPrompts() {
        for entry in localPrompts { documentView?.removeItem(id: entry.id) }
        localPrompts.removeAll()
    }

    /// Drop the newest stand-in for `text`, which was taken back before a model had it.
    func dropLocalPrompt(_ text: String) {
        guard let index = localPrompts.lastIndex(where: { $0.text == text }) else { return }
        documentView?.removeItem(id: localPrompts.remove(at: index).id)
    }

    /// Drop sent prompts the host never echoed (it refused or rewrote them) once it is idle.
    func dropSentLocalPrompts() {
        for entry in localPrompts where entry.sent { documentView?.removeItem(id: entry.id) }
        localPrompts.removeAll { $0.sent }
    }

    private static func localPromptItem(_ entry: LocalPrompt) -> TranscriptItem {
        TranscriptItem(
            id: entry.id,
            payload: .prompt(label: "", text: entry.text, isSide: false),
            spacingAfter: 12,
            isMainTurnPrompt: false)
    }

    /// The echoed text of a host event that draws a user row, if any.
    static func echoedPrompt(_ event: HostEvent) -> String? {
        switch event {
        case .turnStarted(let prompt, let isSide, _, let continuation, let source) where !isSide && continuation == nil && source.isEmpty:
            return prompt
        case .user(let text, let source) where source.isEmpty: return text
        default: return nil
        }
    }

    /// Before `event` is drawn: if it echoes the oldest sent stand-in, remove that row
    /// and return `true`. By position: the host runs them in the order they were sent,
    /// so an echo only ever answers the oldest, and an older prompt with the same text
    /// never takes a newer row.
    @discardableResult
    private func consumeEcho(_ event: HostEvent) -> Bool {
        guard let echoed = Self.echoedPrompt(event),
              let index = Self.echoAnswers(echoed, localPrompts) else { return false }
        documentView?.removeStandIn(id: localPrompts[index].id)
        localPrompts.remove(at: index)
        return true
    }

    /// Which stand-in `echoed` answers: the oldest sent one with that text. Not only the
    /// very oldest: the host lets steering messages pass queued ones, so their echoes can
    /// come out of the order they were sent in.
    static func echoAnswers(_ echoed: String, _ prompts: [LocalPrompt]) -> Int? {
        let text = echoed.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompts.firstIndex { $0.sent && $0.text == text }
    }

    /// After a redraw dropped every row: put back the stand-ins `history` doesn't already
    /// end with (a prompt the host ran before this observer connected).
    private func restoreLocalPrompts(after history: [HostEvent]) {
        guard !localPrompts.isEmpty else { return }
        let ran = Self.promptsAlreadyRun(history: history, prompts: localPrompts)
        localPrompts.removeFirst(ran)
        guard let documentView else { return }
        for entry in localPrompts { documentView.upsertItem(Self.localPromptItem(entry), reveal: false) }
    }

    /// How many of the oldest stand-ins `history` already holds: the longest run of sent
    /// ones whose texts are the last prompts in it, in order. Unsent ones never are.
    static func promptsAlreadyRun(history: [HostEvent], prompts: [LocalPrompt]) -> Int {
        let echoes = history.compactMap(echoedPrompt).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let sent = prompts.prefix { $0.sent }.map(\.text)
        for count in stride(from: min(sent.count, echoes.count), through: 1, by: -1)
        where Array(echoes.suffix(count)) == Array(sent.prefix(count)) {
            return count
        }
        return 0
    }

    /// Forget what a host reported, keeping only the attached session id.
    private func resetSessionState(sessionID: String) {
        var state = HostSessionState()
        state.sessionID = sessionID
        if state != sessionState {
            sessionState = state
        }
    }

    /// Fold a host event into `sessionState`, publishing only real changes.
    private func applySessionEvent(_ event: HostEvent) {
        var next = sessionState
        if next.apply(event) {
            sessionState = next
            if (attachedSessionID ?? "").isEmpty, !next.sessionID.isEmpty {
                attachedSessionID = next.sessionID
            }
        }
    }

    // MARK: - Hosted Session (Unix Socket Observer)

    private func connectToHost(
        socketPath: String,
        generation: UInt64,
        documentView: TranscriptDocumentView,
        reducer: TranscriptEventReducer,
        allowKnownHistory: Bool = true
    ) {
        hostRetryTimer?.invalidate()
        hostRetryTimer = nil
        // Keep `unavailableSince` and `waitStartedAt` intact until `onReady` so
        // repeated connect/handshake errors still reach the relaunch timeout.
        connectedSocketPath = socketPath
        isConnectingSocket = true
        let expectedHistory = shownHistory.map {
            HostSocketClient.ExpectedHistory(token: shownHistoryToken, events: $0)
        }
        let knownHistory = (allowKnownHistory && expectedHistory != nil) ? shownHistoryStamp : nil
        socketClient.connect(
            socketPath: socketPath,
            expectedHistory: expectedHistory,
            knownHistory: knownHistory,
            onReady: { [weak self, weak documentView] welcome in
                guard let self, let documentView, self.attachGeneration == generation else { return }
                if welcome.historyUnchanged {
                    let stillMatches = welcome.checkedExpectedHistoryToken == self.shownHistoryToken
                        && self.shownHistory != nil
                    if !stillMatches,
                       allowKnownHistory,
                       self.retriedWithoutKnownHistoryGeneration != generation {
                        // `shownHistory` was cleared or replaced mid-connect (e.g.
                        // `clearForConversationReset`), so the host omitted `history`
                        // against a snapshot we no longer show. Reconnect once without
                        // `known_history` so the pane never gets stuck blank.
                        self.retriedWithoutKnownHistoryGeneration = generation
                        self.connectToHost(
                            socketPath: socketPath,
                            generation: generation,
                            documentView: documentView,
                            reducer: reducer,
                            allowKnownHistory: false)
                        return
                    }
                } else {
                    self.retriedWithoutKnownHistoryGeneration = nil
                }
                self.isConnectingSocket = false
                self.unavailableSince = nil
                self.waitStartedAt = nil
                self.waitingAfterStop = false
                self.connectionState = .connected
                self.paceMode = welcome.pacedScrollback
                documentView.reveals.paceMode = welcome.pacedScrollback
                self.hostHistoryDrawn = true
                let thinking = ThinkingVisibility.isShown(optionalMode: welcome.showThinking)
                if !welcome.hostID.isEmpty {
                    self.connectedHostID = welcome.hostID
                    if let thinking {
                        ThinkingVisibility.remember(thinking, forHostID: welcome.hostID)
                    }
                }
                let historyChanged: Bool
                if welcome.historyUnchanged {
                    historyChanged = !(welcome.checkedExpectedHistoryToken == self.shownHistoryToken
                        && self.shownHistory != nil)
                } else if welcome.checkedExpectedHistoryToken == self.shownHistoryToken,
                          self.shownHistory != nil {
                    historyChanged = !welcome.matchesExpectedHistory
                } else {
                    historyChanged = self.shownHistory.map {
                        !HostEvent.history($0, covers: welcome.history)
                    } ?? true
                }
                let thinkingChanged = thinking != nil && thinking != documentView.showThinking
                if historyChanged {
                    if let prepared = welcome.preparedHistory {
                        reducer.loadPreparedHistory(prepared, showThinking: thinking)
                    } else {
                        reducer.loadHistory(welcome.history, showThinking: thinking)
                    }
                    self.restoreLocalPrompts(after: welcome.history)
                } else if thinkingChanged, let thinking {
                    // History already matches the disk preload; re-project existing rows
                    // directly without re-parsing the journal or animating a shift.
                    documentView.setShowThinking(thinking, animate: false)
                }
                let priorShownHistory = self.shownHistory
                let catchUpDrawsRows = welcome.catchUpCalls.contains(where: Self.drawsRows)
                if catchUpDrawsRows || (welcome.historyUnchanged && historyChanged) {
                    self.setShownHistory(nil)
                } else if historyChanged {
                    self.setShownHistory(welcome.history, stamp: welcome.historyStamp)
                } else if let welcomeStamp = welcome.historyStamp {
                    self.shownHistoryStamp = welcomeStamp
                }
                if !welcome.model.isEmpty || !welcome.effort.isEmpty || !welcome.context.isEmpty
                    || !welcome.rateLimitFallbackFrom.isEmpty || welcome.team != nil {
                    self.onHostEvent?(.sessionMetadata(
                        model: welcome.model,
                        effort: welcome.effort,
                        context: welcome.context,
                        rateLimitFallbackFrom: welcome.rateLimitFallbackFrom,
                        team: welcome.team))
                }
                if !welcome.sessionContext.isEmpty {
                    self.onHostEvent?(.sessionContext(welcome.sessionContext))
                }
                var state = HostSessionState(welcome: welcome)
                // Catch-up replays the whole unsettled turn (thousands of calls in a long busy
                // one): project its rows once rather than once per call.
                let inspectorHistory = historyChanged ? welcome.history : self.deferredInspectorHistory
                self.deferredInspectorHistory = nil
                var finalizedInterrupted = false
                self.replayInspectorEvents {
                    if let inspectorHistory { self.onHostEvent?(.history(inspectorHistory)) }
                    documentView.coalescingProjection(deferringMounts: true) {
                        for event in welcome.catchUpCalls {
                            state.apply(event)
                            self.consumeEcho(event)
                            reducer.apply(event, reveal: false, isLive: true)
                            self.onHostEvent?(event)
                        }
                        if !state.busy && reducer.hasOpenMainTurn {
                            finalizedInterrupted = true
                            reducer.finalizeInterruptedTurn(reveal: false)
                            self.onHostEvent?(.turnEnded(status: .interrupted, error: nil))
                        }
                    }
                }
                if (self.attachedSessionID ?? "").isEmpty, !state.sessionID.isEmpty {
                    self.attachedSessionID = state.sessionID
                }
                if state != self.sessionState {
                    self.sessionState = state
                }
                self.onHostEvent?(.sessionState(HostSessionDelta(busy: state.busy)))
                // Compatibility with already-running hosts that strip `ToolStarted.arguments`
                // from `observer_history`: hydrate the Inspector from the local journal when
                // edit tool calls arrived without arguments and without `EditCompleted`, unless
                // the disk preload already covered this history with full arguments.
                let hydrationHistory = historyChanged ? welcome.history : (priorShownHistory ?? welcome.history)
                let needsDiskHydration = Self.historyNeedsDiskEditArguments(hydrationHistory)
                if needsDiskHydration,
                   let sid = (state.sessionID.isEmpty ? self.attachedSessionID : state.sessionID),
                   !sid.isEmpty {
                    self.hydrateInspectorFromJournal(
                        sessionID: sid,
                        generation: generation,
                        history: hydrationHistory,
                        catchUpCalls: welcome.catchUpCalls,
                        finalizedInterrupted: finalizedInterrupted)
                }
                // Kept rows keep the reader's scroll position; catch-up on top of them
                // follows the bottom only if they were already pinned there.
                if historyChanged {
                    documentView.scrollToBottomAndPin()
                }
                documentView.revealUnread(rescroll: historyChanged || catchUpDrawsRows || finalizedInterrupted)
            },
            onEvent: { [weak self] event in
                guard let self, self.attachGeneration == generation else { return }
                self.receiveHostEvent(event)
            },
            onError: { [weak self, weak documentView] message in
                guard let self, let documentView, self.attachGeneration == generation else { return }
                // Nobody is looking: let go rather than retry or relaunch the host for it.
                if self.isWarm { return self.detach() }
                self.isConnectingSocket = false
                self.connectedHostID = nil
                self.connectedSocketPath = nil
                self.resetSessionState(sessionID: self.attachedSessionID ?? "")
                self.onHostEvent?(.sessionState(HostSessionDelta(busy: false)))
                let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
                self.connectionState = .error(text.isEmpty ? "Could not connect to the session host." : text)
                self.startHostReconnectTimer(generation: generation, documentView: documentView, reducer: reducer, afterStop: true)
            },
            onClosed: { [weak self, weak documentView] in
                guard let self, let documentView, self.attachGeneration == generation else { return }
                if self.isWarm { return self.detach() }
                self.isConnectingSocket = false
                self.connectedHostID = nil
                self.connectedSocketPath = nil
                self.resetSessionState(sessionID: self.attachedSessionID ?? "")
                self.onHostEvent?(.sessionState(HostSessionDelta(busy: false)))
                self.connectionState = .hostStopped("The session host stopped.")
                self.startHostReconnectTimer(generation: generation, documentView: documentView, reducer: reducer, afterStop: true)
            })
    }

    // MARK: - Initial History Preload & Host Reconnection

    /// A boot replay can arrive after the welcome. Keep the richer disk snapshot
    /// when it already covers the replay, just as we do for the welcome itself.
    func receiveHostEvent(_ event: HostEvent) {
        guard let reducer else { return }
        if case .history(let events) = event {
            if let shownHistory, HostEvent.history(shownHistory, covers: events) { return }
            setShownHistory(events)
        } else if Self.drawsRows(event) {
            setShownHistory(nil)
        }
        if case .thinkingMode(let mode) = event {
            ThinkingVisibility.remember(
                ThinkingVisibility.isShown(mode: mode),
                forHostID: connectedHostID ?? attachedHostID)
        }
        if isWarm, Self.drawsRows(event) { drewWhileWarm = true }
        applySessionEvent(event)
        if let documentView {
            documentView.coalescingProjection {
                let matchedEcho = consumeEcho(event)
                // Off screen there is nothing to animate in.
                reducer.apply(event, reveal: !matchedEcho && !isWarm, isLive: true)
                if case .turnStarted(_, isSide: false, _, _, _) = event { documentView.timeMainTurnFromNow() }
            }
        } else {
            _ = consumeEcho(event)
            reducer.apply(event, reveal: true)
        }
        switch event {
        case .history(let events): restoreLocalPrompts(after: events)
        case .conversationReset: restoreLocalPrompts(after: [])
        default: break
        }
        if isHydratingInspectorFromJournal {
            bufferedInspectorLiveEvents.append(event)
        }
        onHostEvent?(event)
        if case .history = event, !sessionState.busy, reducer.hasOpenMainTurn {
            reducer.finalizeInterruptedTurn(reveal: false)
            let ended = HostEvent.turnEnded(status: .interrupted, error: nil)
            if isHydratingInspectorFromJournal {
                bufferedInspectorLiveEvents.append(ended)
            }
            onHostEvent?(ended)
        }
    }

    /// Whether a host's welcome must redraw the transcript. Not when it carries the
    /// history already on screen (the disk preload, or the same host after a
    /// reconnect) with the same thinking visibility: every row, its layout and the
    /// scroll position then stay as they are.
    static func welcomeNeedsRedraw(
        shown: [HostEvent]?, welcome: [HostEvent],
        showThinking: Bool?, shownThinking: Bool
    ) -> Bool {
        let historyChanged = shown.map { !HostEvent.history($0, covers: welcome) } ?? true
        return historyChanged || (showThinking != nil && showThinking != shownThinking)
    }

    /// Whether the reducer draws anything for `event`: one that doesn't (busy state, model
    /// details, sub-agent telemetry) leaves the settled history on screen as it was.
    static func drawsRows(_ event: HostEvent) -> Bool {
        switch event {
        case .sessionState, .sessionMetadata, .sessionContext, .childText, .childPlan: return false
        default: return true
        }
    }

    private func replayInspectorEvents(_ body: () -> Void) {
        if let coalescingHostEvents { coalescingHostEvents(body) } else { body() }
    }

    private func preloadInspector(_ events: [HostEvent]) {
        if deferInspectorPreload?() == true {
            deferredInspectorHistory = events
        } else {
            onHostEvent?(.history(events))
        }
    }

    /// Draw `sessionID`'s settled journal from disk unless a host's history beats it here.
    private func preloadJournal(
        sessionID: String?,
        generation: UInt64,
        reducer: TranscriptEventReducer
    ) {
        guard let sessionID else { return }
        let dir = sessionsRoot.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path
        guard Self.isSafeOwnedDirectory(dir.path) else { return }

        // Reuse an already-parsed journal (e.g. from Peek) synchronously so waking
        // a peeked session into a live pane has zero blank frame. Defer `@Published`
        // callbacks one run-loop tick because `attach()` can run during SwiftUI's
        // `makeNSView`/`updateNSView`.
        if let cached = JournalCache.shared.cachedIfFresh(sessionID: sessionID, path: path) {
            if let prepared = cached.prepared {
                reducer.loadPreparedHistory(prepared)
            } else {
                reducer.loadHistory(cached.events)
            }
            let known = cached.stamp.map {
                HostSocketClient.KnownHistory(sessionID: sessionID, stamp: $0, activeNode: cached.activeNode)
            }
            self.setShownHistory(cached.events, stamp: known)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.attachGeneration == generation, !self.hostHistoryDrawn else { return }
                self.preloadInspector(cached.events)
                if !cached.plan.isEmpty {
                    self.onPlanPreloaded?(cached.plan)
                }
            }
            return
        }

        JournalCache.shared.loadAsync(sessionID: sessionID, path: path) { [weak self] initial in
            guard let self, self.attachGeneration == generation, !self.hostHistoryDrawn else { return }
            if let prepared = initial.prepared {
                reducer.loadPreparedHistory(prepared)
            } else {
                reducer.loadHistory(initial.events)
            }
            let known = initial.stamp.map {
                HostSocketClient.KnownHistory(sessionID: sessionID, stamp: $0, activeNode: initial.activeNode)
            }
            self.setShownHistory(initial.events, stamp: known)
            self.preloadInspector(initial.events)
            if !initial.plan.isEmpty {
                self.onPlanPreloaded?(initial.plan)
            }
        }
    }

    static func historyNeedsDiskEditArguments(_ events: [HostEvent]) -> Bool {
        var completedIDs: Set<String> = []
        var missingArgEditIDs: [String] = []
        for event in events {
            switch event {
            case .editCompleted(let callID, _, _, _, _, _, _, _):
                if !callID.isEmpty { completedIDs.insert(callID) }
            case .toolStarted(let callID, _, let name, _, _, _, let arguments, _, _, _, _, _, _, _):
                if !callID.isEmpty,
                   SessionChangesStore.isSynthesizableEditTool(name),
                   arguments.isEmpty {
                    missingArgEditIDs.append(callID)
                }
            default:
                break
            }
        }
        return missingArgEditIDs.contains { !completedIDs.contains($0) }
    }

    private func hydrateInspectorFromJournal(
        sessionID: String,
        generation: UInt64,
        history: [HostEvent],
        catchUpCalls: [HostEvent],
        finalizedInterrupted: Bool = false
    ) {
        let dir = sessionsRoot.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path
        guard Self.isSafeOwnedDirectory(dir.path) else { return }

        isHydratingInspectorFromJournal = true
        bufferedInspectorLiveEvents.removeAll()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let initial = Self.readSettledInitialJournal(atPath: path)
            // Disk may already contain the live turn. Settling that tail as history
            // would make the following catch-up unable to restore a waiting worker.
            let settled = Array(initial.events.prefix(history.count))
            let covered = HostEvent.history(settled, covers: history)
            DispatchQueue.main.async {
                guard let self, self.attachGeneration == generation else { return }
                let buffered = self.bufferedInspectorLiveEvents
                self.isHydratingInspectorFromJournal = false
                self.bufferedInspectorLiveEvents.removeAll()
                guard covered else { return }
                let startedNewTurn = self.sessionState.busy || buffered.contains {
                    switch $0 {
                    case .turnStarted, .turnEnded, .conversationReset: return true
                    default: return false
                    }
                }
                self.replayInspectorEvents {
                    self.onHostEvent?(.history(settled))
                    for event in catchUpCalls { self.onHostEvent?(event) }
                    for event in buffered { self.onHostEvent?(event) }
                    if finalizedInterrupted && !startedNewTurn {
                        self.onHostEvent?(.turnEnded(status: .interrupted, error: nil))
                    }
                }
            }
        }
    }

    private func startHostReconnectTimer(
        generation: UInt64,
        documentView: TranscriptDocumentView,
        reducer: TranscriptEventReducer,
        afterStop: Bool
    ) {
        hostRetryTimer?.invalidate()
        waitingAfterStop = afterStop
        if case .failedToStart = connectionState {
            waitStartedAt = nil
        } else {
            let current = now()
            if unavailableSince == nil { unavailableSince = current }
            if waitStartedAt == nil { waitStartedAt = current }
        }
        let timer = Timer(timeInterval: retryInterval, repeats: true) { [weak self, weak documentView] t in
            guard let self, let documentView, self.attachGeneration == generation else {
                t.invalidate()
                return
            }
            if let startedAt = self.waitStartedAt {
                let timeout = self.waitingAfterStop ? self.hostStoppedTimeout : self.hostStartTimeout
                if self.now().timeIntervalSince(startedAt) >= timeout {
                    let outcome = self.triggerRelaunch(isManual: false)
                    self.applyRelaunchOutcome(outcome, isManual: false)
                    if case .failed = outcome { return }
                    if case .relaunched = outcome { return }
                }
            }
            if let sockPath = self.resolveHostTarget(
                sessionID: self.attachedSessionID,
                hostID: self.attachedHostID
            ).socketPath {
                t.invalidate()
                self.hostRetryTimer = nil
                self.connectToHost(socketPath: sockPath, generation: generation, documentView: documentView, reducer: reducer)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hostRetryTimer = timer
    }

    private func triggerRelaunch(isManual: Bool) -> RelaunchOutcome {
        if let onRequestRelaunch {
            let duration = unavailableSince.map { max(0, now().timeIntervalSince($0)) } ?? 0
            return onRequestRelaunch(isManual, duration)
        }
        return .failed("The session host didn't start in time.")
    }

    private func applyRelaunchOutcome(_ outcome: RelaunchOutcome, isManual: Bool) {
        switch outcome {
        case .relaunched(let attempt, let maxAttempts):
            waitingAfterStop = false
            let current = now()
            unavailableSince = current
            waitStartedAt = current
            connectionState = .relaunching(attempt: attempt, maxAttempts: maxAttempts)
        case .keepWaiting:
            waitStartedAt = now()
            if isManual {
                waitingAfterStop = false
                connectionState = .starting
            }
        case .failed(let detail):
            waitStartedAt = nil
            if let history = deferredInspectorHistory {
                deferredInspectorHistory = nil
                onHostEvent?(.history(history))
            }
            connectionState = .failedToStart(detail)
        }
    }

    static func isSafeOwnedDirectory(_ path: String) -> Bool {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == Darwin.getuid()
    }

    private static func isSafeOwnedRegularFile(_ path: String) -> Bool {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == Darwin.getuid()
    }

    /// Journal kinds the transcript never draws (the host's `OBSERVER_SKIPPED_KINDS`).
    static let undrawnJournalKinds: Set<String> = [
        "TextDelta", "ThinkingDelta", "RunStatus", "PlanUpdated", "PlanPreview", "ChildText",
        "ChildPlan", "CacheBust", "compaction_checkpoint", "request", "response",
    ]
    private static let journalKindPrefix = Data("\"kind\": \"".utf8)

    /// A journal line's kind without parsing it: pcode writes `"kind": "..."` right after
    /// the version and time, so it is in the first couple of hundred bytes.
    static func sniffJournalKind(_ line: Data) -> String? {
        let window = line.prefix(200)
        guard let start = window.range(of: journalKindPrefix)?.upperBound,
              let end = window[start...].firstIndex(of: 0x22)
        else { return nil }
        return String(data: window[start..<end], encoding: .utf8)
    }

    static func readSettledInitialJournal(
        atPath path: String
    ) -> (
        events: [HostEvent],
        plan: [PlanItem],
        offset: UInt64,
        inode: UInt64,
        dev: Int32,
        stamp: JournalStamp?,
        activeNode: String
    ) {
        guard isSafeOwnedRegularFile(path) else { return ([], [], 0, 0, 0, nil, "") }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return ([], [], 0, 0, 0, nil, "") }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid()
        else { return ([], [], 0, 0, 0, nil, "") }

        let preStamp = JournalStamp(stat: st)
        let size = max(0, Int(st.st_size))
        guard size > 0 else { return ([], [], 0, st.st_ino, st.st_dev, preStamp, "") }

        var data = Data(count: size)
        var totalRead = 0
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while totalRead < size {
                let n = Darwin.read(fd, base.advanced(by: totalRead), size - totalRead)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                totalRead += n
            }
        }
        data.count = totalRead

        // Decode settled records only, skipping the deltas and status ticks that are most of a
        // long journal before parsing them (as the host's `observer_history` does).
        let settled = settledJournal(inJournal: data)
        var afterStat = stat()
        let completeStamp: JournalStamp?
        if Darwin.fstat(fd, &afterStat) == 0,
           JournalStamp(stat: afterStat) == preStamp,
           totalRead == size,
           settled.end == size
        {
            completeStamp = preStamp
        } else {
            completeStamp = nil
        }
        return (
            settled.events,
            settled.plan,
            UInt64(settled.end),
            st.st_ino,
            st.st_dev,
            completeStamp,
            settled.activeNode
        )
    }

    /// The selected branch's drawn events in `data` and the end of its last whole line,
    /// as the host's `observer_history` sends them, so a host's welcome can match it.
    static func settledEvents(inJournal data: Data) -> (events: [HostEvent], end: Int) {
        let settled = settledJournal(inJournal: data)
        return (settled.events, settled.end)
    }

    /// The selected branch's drawn events plus its latest `PlanUpdated` snapshot (`sessions.latest_plan`).
    static func settledJournal(inJournal data: Data) -> SettledJournal {
        // Decode settled records only, skipping the deltas and status ticks that are most of a
        // long journal before parsing them (as the host's `observer_history` does).
        var drawn: [(event: HostEvent, turn: String?)] = []
        var plans: [(items: [PlanItem], turn: String?)] = []
        var branches = JournalBranches()
        var recording: String?
        var clock = JournalTurnClock()
        var scan = 0
        while scan < data.count, let nl = data[scan...].firstIndex(of: 0x0A) {
            let line = data[scan..<nl]
            scan = nl + 1
            let kind = sniffJournalKind(line)
            if let kind, undrawnJournalKinds.contains(kind) {
                // Never drawn, but compaction moves the selected branch and PlanUpdated carries the task list.
                if (kind == "compaction_checkpoint" || kind == "PlanUpdated"),
                   let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    if kind == "compaction_checkpoint" {
                        branches.consume(obj)
                    } else {
                        let turn = (obj["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recording
                        plans.append((PlanItem.decode(obj["items"]), turn))
                    }
                }
                continue
            }
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            branches.consume(obj)
            if JournalBranches.isMainTurnStart(obj) {
                recording = obj["run_id"] as? String
            }
            if (obj["kind"] as? String) == "PlanUpdated" {
                let turn = (obj["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recording
                plans.append((PlanItem.decode(obj["items"]), turn))
                continue
            }
            let turn = (obj["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recording
            for event in [clock.consume(obj), HostEventDecoder.decodeJournalRecord(obj)] {
                if let event { drawn.append((event, turn)) }
            }
        }
        let activeNode = branches.activeNode
        guard let selected = branches.selectedTurns() else {
            return SettledJournal(
                events: drawn.map(\.event),
                plan: plans.last?.items ?? [],
                end: scan,
                activeNode: activeNode)
        }
        let filteredEvents = drawn.filter { $0.turn.map(selected.contains) == true }.map(\.event)
        let filteredPlan = plans.last(where: { $0.turn.map(selected.contains) == true })?.items ?? []
        return SettledJournal(
            events: filteredEvents,
            plan: filteredPlan,
            end: scan,
            activeNode: activeNode)
    }
}
