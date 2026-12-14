import AppKit
import Combine
import Darwin
import Foundation
import GhosttyKit
import SwiftUI

/// Drives the live `PCodeTranscriptDocumentView` that renders a workspace session.
///
/// Connects via `PCodeHostSocketClient` (`observe_transcript` v1) to the session's
/// background host (`pcode --host`), preloading settled `transcript.jsonl` history
/// while a resumed session's host boots and publishing `ConnectionState` so the
/// pane can show native error cards (and, in terminal panes, startup and
/// host-stopped ones) instead of tailing the journal.
/// A prompt the native composer showed before the host echoed it.
struct PCodeLocalPrompt: Equatable {
    static let idPrefix = "local-prompt-"
    let id: String
    let text: String
    /// Delivered to the host, so its echo may now arrive.
    var sent = false
}

final class PCodeLiveTranscriptController: ObservableObject {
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

    @Published var paceMode: PCodeStreamingPaceMode = PCodeStreamingPaceMode.loadDefaultFromPreferences()
    /// Busy, prompt state, turn outcome and session id as the session host reports them.
    @Published private(set) var sessionState = PCodeHostSessionState()
    /// Host connection lifecycle state for native startup, error and host-stopped cards.
    @Published private(set) var connectionState: ConnectionState = .starting
    /// Whether the transcript this controller draws into shows any row
    /// (`PCodeBlankPane`: a pane with rows isn't blank).
    @Published private(set) var hasItems = false

    /// Asked when the host does not appear in time (or when the user clicks Reopen).
    /// Receives `(isManual, unavailableDuration)` where `unavailableDuration` is how long
    /// the host has been missing/unreachable in this wait cycle.
    var onRequestRelaunch: ((_ isManual: Bool, _ unavailableDuration: TimeInterval) -> RelaunchOutcome)?
    /// Called once connected so the workspace can reset retry counters for this pane.
    var onConnected: (() -> Void)?
    /// Forwarded every decoded host event (including initial history and catch-up calls)
    /// so the pane's Session Inspector stores stay in sync with the transcript.
    var onHostEvent: ((PCodeHostEvent) -> Void)?
    /// Runs a burst of `onHostEvent` calls (a connect's catch-up) so their receivers can
    /// rebuild once at the end; nil runs them as they come.
    var coalescingHostEvents: ((() -> Void) -> Void)?
    /// Called when `preloadJournal` recovers a settled plan from `transcript.jsonl`
    /// before the session host has attached.
    var onPlanPreloaded: (([PCodePlanItem]) -> Void)?
    var onActiveAgentCount: ((Int) -> Void)?
    var onWorkerActivity: (([PCodeWorkerActivity]) -> Void)?
    /// Live `thinking_mode` already known by an attached composer session (covers hosts
    /// started before `HostEntry.show_thinking` existed, without waiting for `welcome`).
    var liveThinkingMode: (() -> String?)?
    /// Non-zero when this pane was just created by an automatic host relaunch.
    var initialRelaunchAttempt: Int = 0
    var maxRelaunchAttempts: Int = 2

    private let socketClient = PCodeHostSocketClient()
    private let resolveSocketPath: ((String?, String?) -> String?)?
    private let resolveShowThinking: ((String?, String?) -> Bool?)?
    private let retryInterval: TimeInterval
    private let hostStartTimeout: TimeInterval
    private let hostStoppedTimeout: TimeInterval
    private let now: () -> Date
    private var reducer: PCodeTranscriptEventReducer?
    private weak var documentView: PCodeTranscriptDocumentView?
    private var attachedSessionID: String?
    private var attachedHostID: String?
    /// The host id confirmed by `welcome`, even when attached by `sessionID` alone.
    private var connectedHostID: String?
    private var connectedSocketPath: String?
    /// The settled history the transcript shows now and nothing since, so a host's
    /// welcome carrying the same history needs no redraw. Nil once anything else
    /// (a live event, a catch-up replay) has been drawn on top.
    private var shownHistory: [PCodeHostEvent]?
    /// A host's history has been drawn for this attach: a slower disk preload must not replace it.
    private var hostHistoryDrawn = false
    /// Off screen with its rows kept (`park()`): showing the same view again only reconnects.
    private(set) var isParked = false
    /// The session journal's size and mtime when parked: if it changed, the rows are stale.
    private var parkedJournalStamp: PCodeJournalStamp?
    private var isHydratingInspectorFromJournal = false
    private var bufferedInspectorLiveEvents: [PCodeHostEvent] = []
    private var isConnectingSocket = false
    private var attachGeneration: UInt64 = 0
    private var hostRetryTimer: Timer?
    /// When the current host-unavailable wait began (preserved across failed connect retries).
    private var unavailableSince: Date?
    /// When the current timeout window started (reset on `.keepWaiting` / `.relaunched`).
    private var waitStartedAt: Date?
    private var waitingAfterStop = false
    /// Prompts the native composer sent before its host attached (`showLocalPrompt`).
    @Published private var localPrompts: [PCodeLocalPrompt] = []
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

    /// Where saved sessions live: `PCodeSessionInfo.root` unless a test says otherwise.
    private let sessionRoot: URL?
    private var sessionsRoot: URL { sessionRoot ?? PCodeSessionInfo.root }

    private func journalStamp(_ sessionID: String) -> PCodeJournalStamp? {
        PCodeJournalStamp(path: sessionsRoot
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
        guard let target = PCodeSessionInfo.liveHostTarget(forSessionID: sessionID, hostID: hostID) else {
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
        return PCodeThinkingVisibility.resolveInitialVisibility(
            hostEntryMode: hostEntryMode,
            composerMode: liveThinkingMode?(),
            rememberedHostVisibility: PCodeThinkingVisibility.rememberedVisibility(forHostID: hostID))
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
    func canResume(sessionID: String?, hostID: String?) -> Bool {
        guard isParked, reducer != nil,
              let session = Self.normalizedSessionID(sessionID),
              attachedSessionID == session,
              attachedHostID == Self.normalizedHostID(hostID),
              let stamp = parkedJournalStamp
        else { return false }
        return journalStamp(session) == stamp
    }

    func attach(sessionID: String?, hostID: String? = nil, documentView: PCodeTranscriptDocumentView) {
        let normalizedSession = Self.normalizedSessionID(sessionID)
        let normalizedHost = Self.normalizedHostID(hostID)
        if isParked {
            if self.documentView === documentView,
               canResume(sessionID: normalizedSession, hostID: normalizedHost),
               let reducer
            {
                isParked = false
                resume(documentView: documentView, reducer: reducer)
                return
            }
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
        documentView.paceMode = paceMode
        resetSessionState(sessionID: normalizedSession ?? "")
        if wasAttachedToPrevious {
            onHostEvent?(.sessionMetadata(model: "", effort: "", context: "", rateLimitFallbackFrom: "", team: nil))
            onHostEvent?(.sessionContext(PCodeSessionContext()))
        }
        connectionState = initialRelaunchAttempt > 0
            ? .relaunching(attempt: initialRelaunchAttempt, maxAttempts: maxRelaunchAttempts)
            : .starting

        let newReducer = PCodeTranscriptEventReducer(documentView: documentView)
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
        (documentView?.enclosingScrollView as? PCodeTranscriptScrollView)?.isFindBarVisible == true
    }

    /// Hide the transcript's find bar (`⌘F`) if open; returns `true` if it was open.
    @discardableResult
    func dismissFindBar() -> Bool {
        guard let scrollView = documentView?.enclosingScrollView as? PCodeTranscriptScrollView,
              scrollView.isFindBarVisible else { return false }
        scrollView.textFinder.performAction(.hideFindInterface)
        return true
    }

    /// Whether this controller is drawing into `documentView` (nil: into nothing).
    func isAttached(to documentView: PCodeTranscriptDocumentView?) -> Bool {
        self.documentView === documentView
    }

    /// The view left the screen but is kept for coming back to (`PCodeParkedTranscripts`):
    /// stop listening to the host, as `detach()` does, but keep the rows, the reducer and
    /// what they show. Only a view showing a saved session's settled history and nothing
    /// since (`shownHistory`) parks, so the welcome on `resume` finds the same history and
    /// redraws nothing; returns false (nothing changed) otherwise, and the caller detaches.
    @discardableResult
    func park() -> Bool {
        // Still parked: its view was taken back but left again before `attach` resumed it.
        if isParked { return true }
        guard documentView != nil, reducer != nil, shownHistory != nil,
              let sessionID = attachedSessionID,
              let stamp = journalStamp(sessionID)
        else { return false }
        dismissFindBar()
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

    /// A parked view is back: reconnect to its host over the rows already drawn.
    private func resume(documentView: PCodeTranscriptDocumentView, reducer: PCodeTranscriptEventReducer) {
        attachGeneration &+= 1
        let gen = attachGeneration
        connectionState = initialRelaunchAttempt > 0
            ? .relaunching(attempt: initialRelaunchAttempt, maxAttempts: maxRelaunchAttempts)
            : .starting
        if let sockPath = resolveHostTarget(sessionID: attachedSessionID, hostID: attachedHostID).socketPath {
            connectToHost(socketPath: sockPath, generation: gen, documentView: documentView, reducer: reducer)
        } else {
            startHostReconnectTimer(generation: gen, documentView: documentView, reducer: reducer, afterStop: false)
        }
    }

    func detach() {
        isParked = false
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
        shownHistory = nil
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
        shownHistory = nil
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
        let entry = PCodeLocalPrompt(id: "\(PCodeLocalPrompt.idPrefix)\(localPromptCounter)", text: text)
        localPrompts.append(entry)
        guard let documentView else { return }
        documentView.upsertItem(Self.localPromptItem(entry), reveal: true)
        documentView.scrollToBottomAndPin()
    }

    /// The host's pending messages, less those a stand-in row already shows: one sent
    /// while the session was starting is in the conversation, not waiting beside it.
    var visiblePendingPrompts: [PCodePendingPrompt] {
        Self.pending(sessionState.pendingPrompts, shownAs: localPrompts)
    }

    /// `pending` without one entry per sent stand-in with its text (each covers one).
    static func pending(_ pending: [PCodePendingPrompt], shownAs prompts: [PCodeLocalPrompt]) -> [PCodePendingPrompt] {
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

    /// Drop sent prompts the host never echoed (it refused or rewrote them) once it is idle.
    func dropSentLocalPrompts() {
        for entry in localPrompts where entry.sent { documentView?.removeItem(id: entry.id) }
        localPrompts.removeAll { $0.sent }
    }

    private static func localPromptItem(_ entry: PCodeLocalPrompt) -> PCodeTranscriptItem {
        PCodeTranscriptItem(
            id: entry.id,
            payload: .prompt(label: "", text: entry.text, isSide: false),
            spacingAfter: 12,
            isMainTurnPrompt: false)
    }

    /// The echoed text of a host event that draws a user row, if any.
    static func echoedPrompt(_ event: PCodeHostEvent) -> String? {
        switch event {
        case .turnStarted(let prompt, let isSide, _, let continuation, let source) where !isSide && continuation == nil && source.isEmpty:
            return prompt
        case .user(let text, let source) where source.isEmpty: return text
        default: return nil
        }
    }

    /// Before `event` is drawn: if it echoes the oldest sent stand-in, remove that row.
    /// By position: the host runs them in the order they were sent, so an echo only ever
    /// answers the oldest, and an older prompt with the same text never takes a newer row.
    private func consumeEcho(_ event: PCodeHostEvent) {
        guard let echoed = Self.echoedPrompt(event),
              let index = Self.echoAnswers(echoed, localPrompts) else { return }
        documentView?.removeItem(id: localPrompts[index].id)
        localPrompts.remove(at: index)
    }

    /// Which stand-in `echoed` answers: the oldest sent one with that text. Not only the
    /// very oldest: the host lets steering messages pass queued ones, so their echoes can
    /// come out of the order they were sent in.
    static func echoAnswers(_ echoed: String, _ prompts: [PCodeLocalPrompt]) -> Int? {
        let text = echoed.trimmingCharacters(in: .whitespacesAndNewlines)
        return prompts.firstIndex { $0.sent && $0.text == text }
    }

    /// After a redraw dropped every row: put back the stand-ins `history` doesn't already
    /// end with (a prompt the host ran before this observer connected).
    private func restoreLocalPrompts(after history: [PCodeHostEvent]) {
        guard !localPrompts.isEmpty else { return }
        let ran = Self.promptsAlreadyRun(history: history, prompts: localPrompts)
        localPrompts.removeFirst(ran)
        guard let documentView else { return }
        for entry in localPrompts { documentView.upsertItem(Self.localPromptItem(entry), reveal: false) }
    }

    /// How many of the oldest stand-ins `history` already holds: the longest run of sent
    /// ones whose texts are the last prompts in it, in order. Unsent ones never are.
    static func promptsAlreadyRun(history: [PCodeHostEvent], prompts: [PCodeLocalPrompt]) -> Int {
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
        var state = PCodeHostSessionState()
        state.sessionID = sessionID
        if state != sessionState {
            sessionState = state
        }
    }

    /// Fold a host event into `sessionState`, publishing only real changes.
    private func applySessionEvent(_ event: PCodeHostEvent) {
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
        documentView: PCodeTranscriptDocumentView,
        reducer: PCodeTranscriptEventReducer
    ) {
        hostRetryTimer?.invalidate()
        hostRetryTimer = nil
        // Keep `unavailableSince` and `waitStartedAt` intact until `onReady` so
        // repeated connect/handshake errors still reach the relaunch timeout.
        connectedSocketPath = socketPath
        isConnectingSocket = true
        socketClient.connect(
            socketPath: socketPath,
            expectedHistoryCount: shownHistory?.count,
            onReady: { [weak self, weak documentView] welcome in
                guard let self, let documentView, self.attachGeneration == generation else { return }
                self.isConnectingSocket = false
                self.unavailableSince = nil
                self.waitStartedAt = nil
                self.waitingAfterStop = false
                self.initialRelaunchAttempt = 0
                self.connectionState = .connected
                self.onConnected?()
                self.paceMode = welcome.pacedScrollback
                documentView.paceMode = welcome.pacedScrollback
                self.hostHistoryDrawn = true
                let thinking = PCodeThinkingVisibility.isShown(optionalMode: welcome.showThinking)
                if !welcome.hostID.isEmpty {
                    self.connectedHostID = welcome.hostID
                    if let thinking {
                        PCodeThinkingVisibility.remember(thinking, forHostID: welcome.hostID)
                    }
                }
                let historyChanged = self.shownHistory.map {
                    !PCodeHostEvent.history($0, covers: welcome.history)
                } ?? true
                let thinkingChanged = thinking != nil && thinking != documentView.showThinking
                if historyChanged {
                    if let prepared = welcome.preparedHistory {
                        reducer.loadPreparedHistory(prepared, showThinking: thinking)
                    } else {
                        reducer.loadHistory(welcome.history, showThinking: thinking)
                    }
                    self.restoreLocalPrompts(after: welcome.history)
                    self.onHostEvent?(.history(welcome.history))
                } else if thinkingChanged, let thinking {
                    // History already matches the disk preload; re-project existing rows
                    // directly without re-parsing the journal or animating a shift.
                    documentView.setShowThinking(thinking, animate: false)
                }
                let priorShownHistory = self.shownHistory
                let catchUpDrawsRows = welcome.catchUpCalls.contains(where: Self.drawsRows)
                if catchUpDrawsRows {
                    self.shownHistory = nil
                } else if historyChanged {
                    self.shownHistory = welcome.history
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
                var state = PCodeHostSessionState(welcome: welcome)
                // Catch-up replays the whole unsettled turn (thousands of calls in a long busy
                // one): project its rows once rather than once per call.
                let replayCatchUp = {
                    documentView.coalescingProjection {
                        for event in welcome.catchUpCalls {
                            state.apply(event)
                            self.consumeEcho(event)
                            reducer.apply(event, reveal: false, isLive: true)
                            self.onHostEvent?(event)
                        }
                    }
                }
                if let coalesce = self.coalescingHostEvents {
                    coalesce(replayCatchUp)
                } else {
                    replayCatchUp()
                }
                if (self.attachedSessionID ?? "").isEmpty, !state.sessionID.isEmpty {
                    self.attachedSessionID = state.sessionID
                }
                if state != self.sessionState {
                    self.sessionState = state
                }
                self.onHostEvent?(.sessionState(PCodeHostSessionDelta(busy: state.busy)))
                // Compatibility with already-running hosts that strip `ToolStarted.arguments`
                // from `observer_history`: hydrate the Inspector from the local journal when
                // edit tool calls arrived without arguments and without `EditCompleted`, unless
                // the disk preload already covered this history with full arguments.
                let needsDiskHydration = historyChanged
                    ? Self.historyNeedsDiskEditArguments(welcome.history)
                    : (priorShownHistory.map(Self.historyNeedsDiskEditArguments) ?? false)
                if needsDiskHydration,
                   let sid = (state.sessionID.isEmpty ? self.attachedSessionID : state.sessionID),
                   !sid.isEmpty {
                    self.hydrateInspectorFromJournal(
                        sessionID: sid,
                        generation: generation,
                        catchUpCalls: welcome.catchUpCalls)
                }
                // Kept rows keep the reader's scroll position; catch-up on top of them
                // follows the bottom only if they were already pinned there.
                if historyChanged {
                    documentView.scrollToBottomAndPin()
                }
                documentView.revealNewDivider(rescroll: historyChanged || catchUpDrawsRows)
            },
            onEvent: { [weak self] event in
                guard let self, self.attachGeneration == generation else { return }
                self.receiveHostEvent(event)
            },
            onError: { [weak self, weak documentView] message in
                guard let self, let documentView, self.attachGeneration == generation else { return }
                self.isConnectingSocket = false
                self.connectedHostID = nil
                self.connectedSocketPath = nil
                self.resetSessionState(sessionID: self.attachedSessionID ?? "")
                self.onHostEvent?(.sessionState(PCodeHostSessionDelta(busy: false)))
                let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
                self.connectionState = .error(text.isEmpty ? "Could not connect to the session host." : text)
                self.startHostReconnectTimer(generation: generation, documentView: documentView, reducer: reducer, afterStop: true)
            },
            onClosed: { [weak self, weak documentView] in
                guard let self, let documentView, self.attachGeneration == generation else { return }
                self.isConnectingSocket = false
                self.connectedHostID = nil
                self.connectedSocketPath = nil
                self.resetSessionState(sessionID: self.attachedSessionID ?? "")
                self.onHostEvent?(.sessionState(PCodeHostSessionDelta(busy: false)))
                self.connectionState = .hostStopped("The session host stopped.")
                self.startHostReconnectTimer(generation: generation, documentView: documentView, reducer: reducer, afterStop: true)
            })
    }

    // MARK: - Initial History Preload & Host Reconnection

    /// A boot replay can arrive after the welcome. Keep the richer disk snapshot
    /// when it already covers the replay, just as we do for the welcome itself.
    func receiveHostEvent(_ event: PCodeHostEvent) {
        guard let reducer else { return }
        if case .history(let events) = event {
            if let shownHistory, PCodeHostEvent.history(shownHistory, covers: events) { return }
            shownHistory = events
        } else if Self.drawsRows(event) {
            shownHistory = nil
        }
        if case .thinkingMode(let mode) = event {
            PCodeThinkingVisibility.remember(
                PCodeThinkingVisibility.isShown(mode: mode),
                forHostID: connectedHostID ?? attachedHostID)
        }
        applySessionEvent(event)
        consumeEcho(event)
        reducer.apply(event, reveal: true)
        switch event {
        case .history(let events): restoreLocalPrompts(after: events)
        case .conversationReset: restoreLocalPrompts(after: [])
        default: break
        }
        if isHydratingInspectorFromJournal {
            bufferedInspectorLiveEvents.append(event)
        }
        onHostEvent?(event)
    }

    /// Whether a host's welcome must redraw the transcript. Not when it carries the
    /// history already on screen (the disk preload, or the same host after a
    /// reconnect) with the same thinking visibility: every row, its layout and the
    /// scroll position then stay as they are.
    static func welcomeNeedsRedraw(
        shown: [PCodeHostEvent]?, welcome: [PCodeHostEvent],
        showThinking: Bool?, shownThinking: Bool
    ) -> Bool {
        let historyChanged = shown.map { !PCodeHostEvent.history($0, covers: welcome) } ?? true
        return historyChanged || (showThinking != nil && showThinking != shownThinking)
    }

    /// Whether the reducer draws anything for `event`: one that doesn't (busy state, model
    /// details, sub-agent telemetry) leaves the settled history on screen as it was.
    static func drawsRows(_ event: PCodeHostEvent) -> Bool {
        switch event {
        case .sessionState, .sessionMetadata, .sessionContext, .childText, .childPlan: return false
        default: return true
        }
    }

    /// Draw `sessionID`'s settled journal from disk unless a host's history beats it here.
    private func preloadJournal(
        sessionID: String?,
        generation: UInt64,
        reducer: PCodeTranscriptEventReducer
    ) {
        guard let sessionID else { return }
        let dir = sessionsRoot.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path
        guard Self.isSafeOwnedDirectory(dir.path) else { return }

        // Reuse an already-parsed journal (e.g. from Peek) synchronously so waking
        // a peeked session into a live pane has zero blank frame. Defer `@Published`
        // callbacks one run-loop tick because `attach()` can run during SwiftUI's
        // `makeNSView`/`updateNSView`.
        if let cached = PCodeJournalCache.shared.cachedIfFresh(sessionID: sessionID, path: path) {
            if let prepared = cached.prepared {
                reducer.loadPreparedHistory(prepared)
            } else {
                reducer.loadHistory(cached.events)
            }
            self.shownHistory = cached.events
            DispatchQueue.main.async { [weak self] in
                guard let self, self.attachGeneration == generation, !self.hostHistoryDrawn else { return }
                self.onHostEvent?(.history(cached.events))
                if !cached.plan.isEmpty {
                    self.onPlanPreloaded?(cached.plan)
                }
            }
            return
        }

        PCodeJournalCache.shared.loadAsync(sessionID: sessionID, path: path) { [weak self] initial in
            guard let self, self.attachGeneration == generation, !self.hostHistoryDrawn else { return }
            if let prepared = initial.prepared {
                reducer.loadPreparedHistory(prepared)
            } else {
                reducer.loadHistory(initial.events)
            }
            self.shownHistory = initial.events
            self.onHostEvent?(.history(initial.events))
            if !initial.plan.isEmpty {
                self.onPlanPreloaded?(initial.plan)
            }
        }
    }

    static func historyNeedsDiskEditArguments(_ events: [PCodeHostEvent]) -> Bool {
        var completedIDs: Set<String> = []
        var missingArgEditIDs: [String] = []
        for event in events {
            switch event {
            case .editCompleted(let callID, _, _, _, _, _, _, _):
                if !callID.isEmpty { completedIDs.insert(callID) }
            case .toolStarted(let callID, _, let name, _, _, _, let arguments, _, _, _, _, _, _, _):
                if !callID.isEmpty,
                   PCodeSessionChangesStore.isSynthesizableEditTool(name),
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
        catchUpCalls: [PCodeHostEvent]
    ) {
        let dir = sessionsRoot.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path
        guard Self.isSafeOwnedDirectory(dir.path) else { return }

        isHydratingInspectorFromJournal = true
        bufferedInspectorLiveEvents.removeAll()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let initial = Self.readSettledInitialJournal(atPath: path)
            DispatchQueue.main.async {
                guard let self, self.attachGeneration == generation else { return }
                let buffered = self.bufferedInspectorLiveEvents
                self.isHydratingInspectorFromJournal = false
                self.bufferedInspectorLiveEvents.removeAll()
                guard !initial.events.isEmpty else { return }
                self.onHostEvent?(.history(initial.events))
                for event in catchUpCalls {
                    self.onHostEvent?(event)
                }
                for event in buffered {
                    self.onHostEvent?(event)
                }
            }
        }
    }

    private func startHostReconnectTimer(
        generation: UInt64,
        documentView: PCodeTranscriptDocumentView,
        reducer: PCodeTranscriptEventReducer,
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
            connectionState = .failedToStart(detail)
        }
    }

    fileprivate static func isSafeOwnedDirectory(_ path: String) -> Bool {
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
    ) -> (events: [PCodeHostEvent], plan: [PCodePlanItem], offset: UInt64, inode: UInt64, dev: Int32) {
        guard isSafeOwnedRegularFile(path) else { return ([], [], 0, 0, 0) }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return ([], [], 0, 0, 0) }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid()
        else { return ([], [], 0, 0, 0) }

        let size = max(0, Int(st.st_size))
        guard size > 0 else { return ([], [], 0, st.st_ino, st.st_dev) }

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
        return (settled.events, settled.plan, UInt64(settled.end), st.st_ino, st.st_dev)
    }

    /// The selected branch's drawn events in `data` and the end of its last whole line,
    /// as the host's `observer_history` sends them, so a host's welcome can match it.
    static func settledEvents(inJournal data: Data) -> (events: [PCodeHostEvent], end: Int) {
        let settled = settledJournal(inJournal: data)
        return (settled.events, settled.end)
    }

    /// The selected branch's drawn events plus its latest `PlanUpdated` snapshot (`sessions.latest_plan`).
    static func settledJournal(inJournal data: Data) -> PCodeSettledJournal {
        // Decode settled records only, skipping the deltas and status ticks that are most of a
        // long journal before parsing them (as the host's `observer_history` does).
        var drawn: [(event: PCodeHostEvent, turn: String?)] = []
        var plans: [(items: [PCodePlanItem], turn: String?)] = []
        var branches = PCodeJournalBranches()
        var recording: String?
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
                        plans.append((PCodePlanItem.decode(obj["items"]), turn))
                    }
                }
                continue
            }
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            else { continue }
            branches.consume(obj)
            if PCodeJournalBranches.isMainTurnStart(obj) {
                recording = obj["run_id"] as? String
            }
            if (obj["kind"] as? String) == "PlanUpdated" {
                let turn = (obj["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recording
                plans.append((PCodePlanItem.decode(obj["items"]), turn))
                continue
            }
            guard let event = PCodeHostEventDecoder.decodeJournalRecord(obj) else { continue }
            drawn.append((event, (obj["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recording))
        }
        guard let selected = branches.selectedTurns() else {
            return PCodeSettledJournal(events: drawn.map(\.event), plan: plans.last?.items ?? [], end: scan)
        }
        let filteredEvents = drawn.filter { $0.turn.map(selected.contains) == true }.map(\.event)
        let filteredPlan = plans.last(where: { $0.turn.map(selected.contains) == true })?.items ?? []
        return PCodeSettledJournal(events: filteredEvents, plan: filteredPlan, end: scan)
    }
}

/// Settled events and latest active-branch plan parsed from a session's `transcript.jsonl`,
/// together with a pre-reduced `PCodePreparedHistory` built off the main thread.
struct PCodeSettledJournal: Equatable {
    let id: UUID
    let events: [PCodeHostEvent]
    let plan: [PCodePlanItem]
    let end: Int
    let prepared: PCodePreparedHistory?

    init(
        id: UUID = UUID(),
        events: [PCodeHostEvent],
        plan: [PCodePlanItem],
        end: Int,
        prepared: PCodePreparedHistory? = nil
    ) {
        self.id = id
        self.events = events
        self.plan = plan
        self.end = end
        self.prepared = prepared
    }

    static func == (lhs: PCodeSettledJournal, rhs: PCodeSettledJournal) -> Bool {
        lhs.end == rhs.end && lhs.plan == rhs.plan && lhs.events == rhs.events
    }

    static let empty = PCodeSettledJournal(events: [], plan: [], end: 0)
}

/// Which version of a session's `transcript.jsonl` is on disk: it changes whenever the file does.
struct PCodeJournalStamp: Equatable {
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64
    let inode: UInt64

    /// The regular file at `path`, owned by this user.
    init?(path: String) {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid()
        else { return nil }
        mtimeSec = Int(st.st_mtimespec.tv_sec)
        mtimeNsec = Int(st.st_mtimespec.tv_nsec)
        size = Int64(st.st_size)
        inode = st.st_ino
    }

}

/// Shared mtime/size-keyed LRU cache for parsed `transcript.jsonl` files, shared between
/// sidebar Peek and `PCodeLiveTranscriptController.preloadJournal` so waking a peeked
/// session into a live pane renders synchronously with zero blank frame.
final class PCodeJournalCache {
    static let shared = PCodeJournalCache()

    private typealias Stamp = PCodeJournalStamp

    private struct Entry {
        let stamp: Stamp
        let journal: PCodeSettledJournal
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private var inFlight: [String: [(Result<PCodeSettledJournal, Error>) -> Void]] = [:]
    private var totalBytes: Int64 = 0
    private static let maxEntries = 32
    /// Transcript bytes the cache may hold (its parsed events cost about as much again).
    /// Counting entries alone let a few long sessions with big tool outputs pin ~85 MB.
    private let maxBytes: Int64
    /// Bounded worker queue so sweeping the sidebar across many large transcripts doesn't
    /// fan out unlimited concurrent parses that contend with the main thread.
    private let workQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "pcode.journal-cache"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    init(maxBytes: Int64 = 48 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    /// Return the cached journal if `path`'s parent dir is safe and file stat matches; nil on miss.
    func cachedIfFresh(sessionID: String, path: String) -> PCodeSettledJournal? {
        let dir = (path as NSString).deletingLastPathComponent
        guard PCodeLiveTranscriptController.isSafeOwnedDirectory(dir),
              let stamp = statStamp(path) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[sessionID], entry.stamp == stamp else { return nil }
        order.removeAll { $0 == sessionID }
        order.append(sessionID)
        return entry.journal
    }

    /// Synchronously return cached or freshly parsed settled journal (call off main thread).
    func loadSync(sessionID: String, path: String) -> PCodeSettledJournal {
        if let cached = cachedIfFresh(sessionID: sessionID, path: path) {
            return cached
        }
        let stamp = statStamp(path)
        let initial = PCodeLiveTranscriptController.readSettledInitialJournal(atPath: path)
        let prepared = initial.events.isEmpty
            ? nil
            : PCodeTranscriptEventReducer.prepareHistory(initial.events)
        let journal = PCodeSettledJournal(
            events: initial.events,
            plan: initial.plan,
            end: Int(initial.offset),
            prepared: prepared)
        if let stamp {
            store(sessionID: sessionID, stamp: stamp, journal: journal)
        }
        return journal
    }

    /// Asynchronously load from a specific journal path on the bounded cache queue (delivers on main),
    /// deduplicating against any in-flight `load(sessionID:)` or `loadAsync` for the same path.
    func loadAsync(sessionID: String, path: String, completion: @escaping (PCodeSettledJournal) -> Void) {
        if let cached = cachedIfFresh(sessionID: sessionID, path: path) {
            DispatchQueue.main.async { completion(cached) }
            return
        }
        let key = "\(sessionID)|\(path)"
        let adapter: (Result<PCodeSettledJournal, Error>) -> Void = { result in
            if case .success(let journal) = result {
                completion(journal)
            } else {
                completion(.empty)
            }
        }
        lock.lock()
        if inFlight[key] != nil {
            inFlight[key]?.append(adapter)
            lock.unlock()
            return
        }
        inFlight[key] = [adapter]
        lock.unlock()

        workQueue.addOperation { [weak self] in
            guard let self else { return }
            let journal = self.loadSync(sessionID: sessionID, path: path)
            self.lock.lock()
            let completions = self.inFlight.removeValue(forKey: key) ?? []
            self.lock.unlock()
            DispatchQueue.main.async {
                for callback in completions {
                    callback(.success(journal))
                }
            }
        }
    }

    /// Asynchronous load for Peek (delivers on main).
    func load(sessionID: String, completion: @escaping (Result<PCodeSettledJournal, Error>) -> Void) {
        enum LoadError: LocalizedError {
            case invalidSessionID
            case missingTranscript
            case symlinkedSession

            var errorDescription: String? {
                switch self {
                case .invalidSessionID: return "Invalid session ID."
                case .missingTranscript: return "No transcript file found for this session."
                case .symlinkedSession: return "Refusing to read a symlinked session."
                }
            }
        }
        guard PCode.valid(sessionID, length: 1...64) else {
            completion(.failure(LoadError.invalidSessionID))
            return
        }
        let dir = PCodeSessionInfo.root.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path
        if let cached = cachedIfFresh(sessionID: sessionID, path: path) {
            completion(.success(cached))
            return
        }
        let key = "\(sessionID)|\(path)"
        lock.lock()
        if inFlight[key] != nil {
            inFlight[key]?.append(completion)
            lock.unlock()
            return
        }
        inFlight[key] = [completion]
        lock.unlock()

        workQueue.addOperation { [weak self] in
            guard let self else { return }
            let result: Result<PCodeSettledJournal, Error>
            var dirStat = stat()
            if Darwin.lstat(dir.path, &dirStat) != 0 ||
                (dirStat.st_mode & S_IFMT) != S_IFDIR ||
                dirStat.st_uid != Darwin.getuid() {
                result = .failure(LoadError.symlinkedSession)
            } else {
                var fileStat = stat()
                if Darwin.lstat(path, &fileStat) != 0 {
                    result = .failure(LoadError.missingTranscript)
                } else if (fileStat.st_mode & S_IFMT) != S_IFREG || fileStat.st_uid != Darwin.getuid() {
                    result = .failure(LoadError.symlinkedSession)
                } else {
                    result = .success(self.loadSync(sessionID: sessionID, path: path))
                }
            }
            self.lock.lock()
            let completions = self.inFlight.removeValue(forKey: key) ?? []
            self.lock.unlock()
            DispatchQueue.main.async {
                for callback in completions {
                    callback(result)
                }
            }
        }
    }

    private func statStamp(_ path: String) -> Stamp? {
        Stamp(path: path)
    }

    private func store(sessionID: String, stamp: Stamp, journal: PCodeSettledJournal) {
        lock.lock()
        defer { lock.unlock() }
        if let old = entries[sessionID] { totalBytes -= old.stamp.size }
        entries[sessionID] = Entry(stamp: stamp, journal: journal)
        totalBytes += stamp.size
        order.removeAll { $0 == sessionID }
        order.append(sessionID)
        // The newest entry always stays, however large: it is the one about to be shown.
        while order.count > 1, order.count > Self.maxEntries || totalBytes > maxBytes {
            let evicted = order.removeFirst()
            if let entry = entries.removeValue(forKey: evicted) { totalBytes -= entry.stamp.size }
        }
    }

    /// Session IDs held, oldest first (for tests).
    var cachedSessionIDsForTesting: [String] {
        lock.lock()
        defer { lock.unlock() }
        return order
    }
}

/// Which turns a journal's selected `/tree` branch holds: pcode's `ConversationTree`,
/// reduced to the parent links and the active node that `observer_history` filters by.
struct PCodeJournalBranches {
    private var parents: [String: String?] = [:]
    private var active: String?

    /// A turn of the conversation itself, not a `/btw` side question (`side_record`).
    static func isMainTurnStart(_ record: [String: Any]) -> Bool {
        guard record["kind"] as? String == "turn_started" else { return false }
        switch record["side"] {
        case nil, is NSNull: return true
        case let side as [String: Any]: return side.isEmpty
        case let side as Bool: return !side
        case let side as String: return side.isEmpty
        default: return false
        }
    }

    mutating func consume(_ record: [String: Any]) {
        switch record["kind"] as? String {
        case "turn_started":
            guard let id = record["run_id"] as? String, !id.isEmpty else { return }
            // Absent: an old, linear session. Null: a root.
            let parent: String? = record.keys.contains("parent_id") ? record["parent_id"] as? String : active
            parents[id] = parent
            if Self.isMainTurnStart(record) { active = id }
        case "compaction_checkpoint":
            guard let id = record["node_id"] as? String else { return }
            parents[id] = record["parent_id"] as? String
            active = id
        case "tree_selected":
            if let id = record["node_id"] as? String, !id.isEmpty {
                active = id
            } else if record["node_id"] == nil || record["node_id"] is NSNull {
                active = nil
            }
        default:
            break
        }
    }

    /// The selected branch's turns, or nil for a journal with no turns to choose between.
    func selectedTurns() -> Set<String>? {
        guard !parents.isEmpty else { return nil }
        var path: Set<String> = []
        var node = active
        while let id = node, path.insert(id).inserted {
            node = parents[id] ?? nil
        }
        return path
    }
}

private struct PCodeTranscriptPausePolicyKey: EnvironmentKey {
    static let defaultValue: PCodeTranscriptPausePolicy = .focus
}

/// Whether workspace-level surfaces (an overlay Conductor, Peek, modal overlays) cover the main session.
private struct PCodeDetailCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// How live transcripts below decide they are paused (`PCodeTranscriptPausePolicy`).
    var pcodeTranscriptPausePolicy: PCodeTranscriptPausePolicy {
        get { self[PCodeTranscriptPausePolicyKey.self] }
        set { self[PCodeTranscriptPausePolicyKey.self] = newValue }
    }

    /// Set by the workspace on its main session; `PCodeInspectorSplit` folds it into the policy.
    var pcodeDetailCovered: Bool {
        get { self[PCodeDetailCoveredKey.self] }
        set { self[PCodeDetailCoveredKey.self] = newValue }
    }
}

/// The transcripts of the native panes shown most recently, kept off screen with their
/// controllers parked (`PCodeLiveTranscriptController.park()`), so switching back to one
/// reuses its rows instead of re-reducing its whole journal into a new view (over a
/// second for a large one). Out of a window a transcript runs no display link or timer,
/// and a parked controller holds no host connection. Main thread only.
final class PCodeParkedTranscripts {
    static let shared = PCodeParkedTranscripts()
    /// Enough to flip between a working set of sessions; parked views already release
    /// their mounted row views and attributed string caches (`releaseCachesForParking()`).
    static let capacity = 8

    struct Entry {
        weak var pane: PCodeSessionPane?
        weak var controller: PCodeLiveTranscriptController?
        let scrollView: PCodeTranscriptScrollView
        let theme: PCodeTranscriptTheme?
        let typography: PCodeTypographySnapshot?
        let typographyID: ObjectIdentifier?

        /// Still drawn by its controller, and not in any window: safe to show again.
        var isReusable: Bool {
            scrollView.superview == nil
                && controller?.isAttached(to: scrollView.transcriptDocumentView) == true
        }
    }

    /// Oldest first.
    private(set) var entries: [Entry] = []

    /// Park `entry`'s controller and keep its view, dropping the oldest past `capacity`.
    /// False when it can't park (`PCodeLiveTranscriptController.park()`): nothing is kept.
    @discardableResult
    func park(_ entry: Entry) -> Bool {
        guard let pane = entry.pane, entry.isReusable else { return false }
        remove(pane)
        guard entry.controller?.park() == true else { return false }
        entries.append(entry)
        while entries.count > Self.capacity {
            release(entries.removeFirst())
        }
        return true
    }

    /// `pane`'s parked transcript, taken out of the cache, if it can show `sessionID` on
    /// `hostID` as it is. Otherwise (`/resume` aimed at the hidden pane, a host restarted with
    /// a new id, a journal that moved on) it is let go, so the caller starts a blank view
    /// rather than showing the old rows until `attach` notices a run-loop turn later.
    func take(for pane: PCodeSessionPane, sessionID: String?, hostID: String?) -> Entry? {
        let index = entries.firstIndex(where: { $0.pane === pane })
        let entry = index.map { entries.remove(at: $0) }
        remove(nil)
        guard let entry else { return nil }
        guard entry.isReusable, entry.controller?.canResume(sessionID: sessionID, hostID: hostID) == true else {
            release(entry)
            return nil
        }
        return entry
    }

    /// True when `paneID` currently has a reusable parked transcript view.
    func contains(paneID: UUID) -> Bool {
        entries.contains { $0.pane?.id == paneID && $0.isReusable }
    }

    /// Forget `pane`'s transcript (the pane closed; nil: none), and any that can no longer
    /// be shown (their pane gone, or their controller since attached elsewhere).
    func remove(_ pane: PCodeSessionPane?) {
        let drop: (Entry) -> Bool = { $0.pane == nil || (pane != nil && $0.pane === pane) || !$0.isReusable }
        let dropped = entries.filter(drop)
        entries.removeAll(where: drop)
        dropped.forEach(release)
    }

    private func release(_ entry: Entry) {
        if entry.isReusable { entry.controller?.detach() }
    }
}

/// SwiftUI `NSViewRepresentable` hosting `PCodeTranscriptScrollView` connected to
/// `PCodeLiveTranscriptController`.
struct PCodeLiveTranscriptRepresentable: NSViewRepresentable {
    let sessionID: String?
    var hostID: String? = nil
    let theme: PCodeTranscriptTheme
    let typography: PCodeTypography
    let controller: PCodeLiveTranscriptController
    var bottomContentInset: CGFloat = 0
    var extraBottomScrollPadding: CGFloat = 0
    weak var composerSurface: Ghostty.SurfaceView?
    /// A native-composer pane, which has no editor surface to find it by.
    weak var nativePane: PCodeSessionPane?

    /// The pane this transcript belongs to: the native one, else the one running `composerSurface`.
    private func paneResolver() -> () -> PCodeSessionPane? {
        weak var composer = composerSurface
        weak var native = nativePane
        return {
            if let native { return native }
            guard let composer else { return nil }
            return PCodeWorkspaceController.existing?.workspace.pane(for: composer)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PCodeTranscriptScrollView {
        // A native pane shown again picks up its parked transcript, rows and scroll intact;
        // `updateNSView` brings its appearance up to date if that changed meanwhile.
        // A Peek of the pane hosts this same representable, configured the same way here and in
        // `updateNSView`, so a view parked from Peek is as good as one parked from the pane.
        let parked = nativePane.flatMap {
            PCodeParkedTranscripts.shared.take(for: $0, sessionID: sessionID, hostID: hostID)
        }
        let scrollView = parked?.scrollView ?? PCodeTranscriptScrollView(typography: typography, theme: theme)
        scrollView.bottomContentInset = bottomContentInset
        scrollView.extraBottomScrollPadding = extraBottomScrollPadding
        scrollView.transcriptDocumentView.holdsAtAnswers = true
        // So a live peek of this pane scrolls this transcript, not another pane's.
        composerSurface?.pcodeTranscriptScrollView = scrollView
        nativePane?.transcriptScrollView = scrollView
        // Opened with a response unread: mark where the new part starts once history lands.
        let dividerPosition = paneResolver()()?.newDividerPosition
        if dividerPosition != nil || parked != nil {
            // A parked view may still show a divider from before the pane was read: nil clears it.
            scrollView.transcriptDocumentView.showNewDivider(after: dividerPosition, scroll: dividerPosition != nil)
        }
        scrollView.pausePolicy = context.environment.pcodeTranscriptPausePolicy
        wireFocusHandlers(on: scrollView)
        wireWorkspaceRecovery()
        if let parked {
            context.coordinator.lastTheme = parked.theme
            context.coordinator.lastTypographySnapshot = parked.typography
            context.coordinator.lastTypographyObjectID = parked.typographyID
        } else {
            context.coordinator.lastTheme = theme
            context.coordinator.lastTypographySnapshot = typography.snapshot
            context.coordinator.lastTypographyObjectID = ObjectIdentifier(typography)
        }
        context.coordinator.lastRequestedSessionID = sessionID
        context.coordinator.lastRequestedHostID = hostID
        context.coordinator.controller = controller
        context.coordinator.nativePane = nativePane
        let sid = sessionID
        let hid = hostID
        DispatchQueue.main.async { [weak controller, weak doc = scrollView.transcriptDocumentView, weak pane = paneResolver()()] in
            guard let controller, let doc else { return }
            controller.attach(sessionID: sid, hostID: hid, documentView: doc)
            pane?.retryPendingPosition()
        }
        return scrollView
    }

    func updateNSView(_ nsView: PCodeTranscriptScrollView, context: Context) {
        let coord = context.coordinator
        let snap = typography.snapshot
        let typoID = ObjectIdentifier(typography)

        nsView.bottomContentInset = bottomContentInset
        nsView.extraBottomScrollPadding = extraBottomScrollPadding
        nsView.pausePolicy = context.environment.pcodeTranscriptPausePolicy
        wireFocusHandlers(on: nsView)
        wireWorkspaceRecovery()

        if coord.lastTypographyObjectID != typoID {
            coord.lastTypographyObjectID = typoID
            nsView.subscribeTypography(typography)
        }
        if coord.lastTheme != theme || coord.lastTypographySnapshot != snap {
            coord.lastTheme = theme
            coord.lastTypographySnapshot = snap
            nsView.transcriptDocumentView.updateAppearance(typography: snap, theme: theme)
            nsView.applyTheme(theme)
        }
        let sid = sessionID
        let hid = hostID
        if coord.lastRequestedSessionID != sid || coord.lastRequestedHostID != hid {
            coord.lastRequestedSessionID = sid
            coord.lastRequestedHostID = hid
            DispatchQueue.main.async { [weak controller, weak doc = nsView.transcriptDocumentView] in
                guard let controller, let doc else { return }
                controller.attach(sessionID: sid, hostID: hid, documentView: doc)
            }
        }
    }

    private func wireWorkspaceRecovery() {
        weak var composer = composerSurface
        let paneFor = paneResolver()
        controller.initialRelaunchAttempt = composer?.pcodeHostRelaunchAttempt ?? 0
        controller.maxRelaunchAttempts = PCodeWorkspace.maxHostRelaunchAttempts
        if let session = nativePane?.composer {
            // The native composer spawned this host and owns relaunching it.
            controller.onRequestRelaunch = { [weak session] isManual, _ in
                session?.requestRelaunch(isManual: isManual) ?? .keepWaiting
            }
            controller.liveThinkingMode = { [weak session] in
                session?.state.thinkingMode
            }
            controller.onConnected = nil
        } else {
            controller.liveThinkingMode = nil
            wireSurfaceRecovery(composer: composer)
        }
        paneFor()?.startDebugActivityFeed()
        controller.coalescingHostEvents = { body in
            // Catch-up is applied on the main queue (`connectToHost`).
            MainActor.assumeIsolated {
                if let pane = paneFor() {
                    pane.coalescingInspectorRebuilds(body)
                } else {
                    body()
                }
            }
        }
        controller.onHostEvent = { event in
            let forward: @MainActor () -> Void = {
                guard let pane = paneFor() else { return }
                pane.applyInspectorEvent(event)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated(forward)
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated(forward)
                }
            }
        }
    }

    private func wireSurfaceRecovery(composer: Ghostty.SurfaceView?) {
        weak var composer = composer
        controller.onRequestRelaunch = { isManual, unavailableDuration in
            guard let composer, let workspace = PCodeWorkspaceController.existing?.workspace else {
                return .failed("The session host didn't start in time.")
            }
            return workspace.handleHostUnavailable(
                for: composer,
                isManual: isManual,
                unavailableDuration: unavailableDuration)
        }
        controller.onConnected = {
            guard let composer else { return }
            PCodeWorkspaceController.existing?.workspace.noteHostConnected(for: composer)
        }
    }

    private func wireFocusHandlers(on scrollView: PCodeTranscriptScrollView) {
        weak var composer = composerSurface
        let paneFor = paneResolver()
        /// The view that takes typing: the editor surface, or the native composer's text view.
        let input: () -> NSView? = { composer ?? paneFor()?.composer?.textView }
        scrollView.transcriptDocumentView.onReturnFocusToComposer = {
            if let composer {
                Ghostty.moveFocus(to: composer)
            } else {
                paneFor()?.focusInput()
            }
        }
        // A file or image dropped on the scrollback goes to this pane's native composer.
        scrollView.onDropFiles = nativePane?.composer == nil ? nil : { board in
            paneFor()?.composer?.pasteImage(from: board) ?? false
        }
        scrollView.transcriptDocumentView.onUserScrolledToEnd = {
            guard let pane = paneFor() else { return }
            PCodeWorkspaceController.existing?.workspace.userReachedTranscriptEnd(pane)
        }
        scrollView.transcriptDocumentView.onInspectDiff = { callID, path in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.changesStore.setDefersHunkParsing(false)
                pane.flushDeferredInspectorEvents()
                let displayPath: String
                let scope: PCodeDiffScope
                if !callID.isEmpty, let single = pane.changesStore.singleEdit(for: callID) {
                    displayPath = single.path
                    scope = .singleEdit(callID: callID)
                } else {
                    displayPath = PCodePathNormalizer.normalize(
                        rawPath: path,
                        sessionDirectory: pane.changesStore.sessionDirectory
                    ).displayPath
                    scope = .session
                }
                pane.filesStore.willNavigate?(.diff(displayPath, scope: scope))
                if let workspace = PCodeWorkspaceController.existing?.workspace,
                   workspace.selectedPane === pane
                {
                    workspace.dismissDockedConductorIfNeeded()
                }
                pane.inspectorState.openChanges(filePath: displayPath, scope: scope)
            }
        }
        scrollView.transcriptDocumentView.onInspectFile = { path, startLine, endLine in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.openFileInInspector(path: path, line: startLine, endLine: endLine)
            }
        }
        scrollView.transcriptDocumentView.onOpenWebLink = { url in
            guard let pane = paneFor() else { return false }
            return MainActor.assumeIsolated { pane.openWebLink(url) }
        }
        scrollView.transcriptDocumentView.pathLinkBaseDirectoriesProvider = {
            guard let pane = paneFor() else { return [] }
            return MainActor.assumeIsolated { [pane.filesStore.sessionDirectory] }
        }
        // Backlog task IDs in prose (`Backlog task filed (3552b884)`) open the task's detail sheet.
        func boardTask(_ id: String) -> (projectPath: String, task: PCodeTask)? {
            guard let pane = paneFor() else { return nil }
            return MainActor.assumeIsolated {
                guard let workspace = PCodeWorkspaceController.existing?.workspace else { return nil }
                let projectPath = workspace.projectPath(for: pane)
                return workspace.tasks(for: projectPath).first(where: { $0.id == id }).map { (projectPath, $0) }
            }
        }
        scrollView.transcriptDocumentView.taskLinkExists = { id in boardTask(id) != nil }
        scrollView.transcriptDocumentView.onOpenTask = { id in
            guard let found = boardTask(id) else { return }
            MainActor.assumeIsolated {
                PCodeWorkspaceController.existing?.workspace.editingTask =
                    PCodeTaskEditTarget(projectPath: found.projectPath, task: found.task)
            }
        }
        scrollView.transcriptDocumentView.onInspectAgent = { callID in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                if let workspace = PCodeWorkspaceController.existing?.workspace,
                   workspace.selectedPane === pane
                {
                    workspace.dismissDockedConductorIfNeeded()
                }
                pane.flushDeferredInspectorEvents()
                pane.inspectorState.openAgent(callID: callID)
            }
        }
        scrollView.transcriptDocumentView.onInspectCommand = { callID, command in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                if let workspace = PCodeWorkspaceController.existing?.workspace,
                   workspace.selectedPane === pane
                {
                    workspace.dismissDockedConductorIfNeeded()
                }
                pane.flushDeferredInspectorEvents()
                if pane.commandsStore.command(for: callID) != nil {
                    pane.inspectorState.openCommand(callID: callID)
                } else if !command.isEmpty,
                          let matched = pane.commandsStore.commands.first(where: { $0.command == command }) {
                    pane.inspectorState.openCommand(callID: matched.id)
                } else {
                    pane.inspectorState.openCommand(callID: callID)
                }
            }
        }
        scrollView.transcriptDocumentView.onVisibleTurnChanged = { turnID in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                pane.treeStore.visibleTurnID = turnID
            }
        }
        let navigateFromTranscript: (_ nodeID: String, _ edit: Bool, _ focusComposer: Bool) -> Void = { nodeID, edit, focusComposer in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                guard !pane.treeStore.isNavigatingTree, !pane.treeStore.isBusy else { return }
                // From a live Peek: switch to the session first, so the restored context
                // (and any prompt put back for editing) lands where you're looking.
                if let workspace = PCodeWorkspaceController.existing?.workspace,
                   workspace.selected != pane.id,
                   workspace.panes.contains(where: { $0 === pane }) {
                    workspace.select(pane)
                }
                pane.treeStore.isNavigatingTree = true
                PCodeHostControlRPC.navigateTree(
                    nodeID: nodeID,
                    edit: edit,
                    sessionID: pane.sessionID,
                    hostID: pane.controlHostID
                ) { [weak pane] result in
                    guard let pane else { return }
                    pane.treeStore.isNavigatingTree = false
                    switch result {
                    case .success(let draft):
                        if edit, !draft.isEmpty {
                            if let surface = pane.surface {
                                surface.surfaceModel?.sendText(draft)
                                DispatchQueue.main.async { Ghostty.moveFocus(to: surface) }
                            } else {
                                pane.composer?.insert(draft)
                                DispatchQueue.main.async { pane.focusInput() }
                            }
                        } else if focusComposer {
                            if let surface = pane.surface {
                                DispatchQueue.main.async { Ghostty.moveFocus(to: surface) }
                            } else {
                                DispatchQueue.main.async { pane.focusInput() }
                            }
                        }
                    case .failure(let error):
                        if let composer = pane.composer {
                            composer.showToast(error.localizedDescription)
                        } else {
                            NSSound.beep()
                        }
                    }
                }
            }
        }
        scrollView.transcriptDocumentView.onEditAndForkTurn = { turnID in
            navigateFromTranscript(turnID, true, true)
        }
        scrollView.transcriptDocumentView.onBranchFromTurn = { turnID in
            navigateFromTranscript(turnID, false, true)
        }
        scrollView.transcriptDocumentView.onSwitchBranchTarget = { targetID in
            navigateFromTranscript(targetID, false, false)
        }
        scrollView.transcriptDocumentView.onForkSessionFromTurn = { turnID, turnNumber, promptExcerpt in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                guard let workspace = PCodeWorkspaceController.existing?.workspace,
                      let target = workspace.forkTarget(
                          for: pane,
                          turnID: turnID,
                          turnNumber: turnNumber,
                          turnPromptExcerpt: promptExcerpt.isEmpty ? nil : promptExcerpt)
                else { return }
                workspace.presentForkSheet(target)
            }
        }
        scrollView.transcriptDocumentView.onShowTurnInTree = { [weak scrollView] turnID in
            guard let pane = paneFor() else { return }
            MainActor.assumeIsolated {
                let workspace = PCodeWorkspaceController.existing?.workspace
                PCodeConversationTreePopup.present(
                    for: pane,
                    in: scrollView?.window ?? workspace?.window,
                    ghostty: workspace?.ghostty,
                    initialSelectedNodeID: turnID)
            }
        }
        if let pane = paneFor() {
            weak var docView = scrollView.transcriptDocumentView
            pane.navigationPosition = { docView?.navigationPosition() }
            pane.onRestoreNavigationPosition = { position in
                guard let docView else { return false }
                switch position {
                case .bottom:
                    docView.scrollToBottomAndPin()
                    return true
                case .turn(let id, let offset):
                    return docView.scrollToTurn(id, offset: offset)
                }
            }
            pane.onScrollToTurn = { turnID in
                docView?.scrollToTurn(turnID) ?? false
            }
            pane.onRevealTranscriptItem = { callID in
                docView?.revealItem(callID: callID) ?? false
            }
            MainActor.assumeIsolated {
                pane.treeStore.onActivePromptTurnIDsChanged = nil
                pane.treeStore.onTreeSnapshotChanged = { snapshot in
                    docView?.applyTreeSnapshot(snapshot)
                }
                if let sid = sessionID, !sid.isEmpty {
                    pane.treeStore.setSessionID(sid)
                }
                let snapshot = pane.treeStore.currentTranscriptSnapshot()
                if docView?.treeSnapshot != snapshot {
                    docView?.applyTreeSnapshot(snapshot)
                }
            }
        }
        scrollView.composerHasSelection = {
            if let composer { return composer.surface.map(ghostty_surface_has_selection) ?? false }
            guard let text = paneFor()?.composer?.textView else { return false }
            return text.selectedRange().length > 0
        }
        scrollView.canHandleFindShortcut = { [weak scrollView] in
            guard let scrollView,
                  !scrollView.isHiddenOrHasHiddenAncestor,
                  let window = scrollView.window,
                  window.isKeyWindow,
                  let responder = window.firstResponder as? NSView
            else { return false }
            if responder === scrollView || responder.isDescendant(of: scrollView) {
                return true
            }
            if let view = input(), responder === view || responder.isDescendant(of: view) {
                return true
            }
            return false
        }
        scrollView.paneActivityProvider = { [weak scrollView] in
            scrollView?.evaluatePaneActivity(input: input())
                ?? PCodePaneActivity(isActive: false, isOnScreen: false, isCovered: false)
        }
        scrollView.refreshPaneActiveState()
    }

    static func dismantleNSView(_ nsView: PCodeTranscriptScrollView, coordinator: Coordinator) {
        let controller = coordinator.controller
        weak var document = nsView.transcriptDocumentView
        weak var pane = coordinator.nativePane
        // Held until the block below decides whether to park it.
        let view: PCodeTranscriptScrollView? = coordinator.nativePane != nil ? nsView : nil
        let theme = coordinator.lastTheme
        let typography = coordinator.lastTypographySnapshot
        let typographyID = coordinator.lastTypographyObjectID
        if let pane, pane.transcriptScrollView === nsView { pane.transcriptScrollView = nil }
        DispatchQueue.main.async {
            // A native pane's controller outlives its views: a new view (the pane shown
            // again, a live peek) may have attached it already, and must keep it.
            guard let controller, controller.isAttached(to: document) else { return }
            if let pane, pane.transcriptScrollView === view { pane.transcriptScrollView = nil }
            // Still open: keep the transcript for when the pane is shown again.
            if let pane, let view, view.superview == nil,
               PCodeWorkspaceController.existing?.workspace.panes.contains(where: { $0 === pane }) == true
            {
                PCodeParkedTranscripts.shared.park(.init(
                    pane: pane, controller: controller, scrollView: view,
                    theme: theme, typography: typography, typographyID: typographyID))
            }
            if !controller.isParked { controller.detach() }
        }
    }

    final class Coordinator {
        var lastTheme: PCodeTranscriptTheme?
        var lastTypographySnapshot: PCodeTypographySnapshot?
        var lastTypographyObjectID: ObjectIdentifier?
        var lastRequestedSessionID: String?
        var lastRequestedHostID: String?
        weak var controller: PCodeLiveTranscriptController?
        weak var nativePane: PCodeSessionPane?
    }
}

/// Main-window live AppKit transcript layer mounted over the Ghostty scrollback surface
/// and underneath `PCodeDockCard` and the `/btw` drawer.
struct PCodeMainWindowTranscriptView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let sessionID: String?
    var hostID: String? = nil
    let bottomContentInset: CGFloat
    var composerSurface: Ghostty.SurfaceView? = nil
    /// The pane's boot card is showing: it already says the session is starting.
    var booting = false
    /// A native-composer pane: its composer owns the controller (to show prompts sent
    /// before the host attached) and stands in for `composerSurface` everywhere.
    var nativePane: PCodeSessionPane? = nil
    /// Optional background override (e.g. Conductor's lifted side-card surface) so the
    /// transcript scroll view and dissolve gradients stay seamless with their card chrome.
    var surfaceBackground: NSColor? = nil
    @ObservedObject private var typography = PCodeTypography.shared
    @StateObject private var controller: PCodeLiveTranscriptController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        sessionID: String?,
        hostID: String? = nil,
        bottomContentInset: CGFloat,
        composerSurface: Ghostty.SurfaceView? = nil,
        booting: Bool = false,
        nativePane: PCodeSessionPane? = nil,
        surfaceBackground: NSColor? = nil
    ) {
        self.sessionID = sessionID
        self.hostID = hostID
        self.bottomContentInset = bottomContentInset
        self.composerSurface = composerSurface
        self.booting = booting
        self.nativePane = nativePane
        self.surfaceBackground = surfaceBackground
        _controller = StateObject(wrappedValue: nativePane?.composer?.transcript ?? PCodeLiveTranscriptController())
    }
    @State private var pendingOverlayHeight: CGFloat = 0
    /// Fade above the opaque inset band; below the Jump-to-bottom button's 14pt offset.
    static let insetFadeHeight: CGFloat = 12

    /// A native pane says nothing while its host starts, restarts or reconnects: sent
    /// messages wait in the composer, whose strip is the one sign of it. Only a failure,
    /// which needs the user, shows.
    private var showsConnectionCard: Bool {
        let state = controller.connectionState
        if state == .connected { return false }
        if let composer = nativePane?.composer {
            // The native composer renders its own host-failure notice (with Reopen + Dismiss)
            // when `composer.connection` is `.failed`; avoid stacking a second error card.
            if case .failed = composer.connection { return false }
            return state.showsAction
        }
        if nativePane != nil { return state.showsAction }
        return !(booting && state == .starting)
    }

    private var pendingScrollPadding: CGFloat {
        controller.visiblePendingPrompts.isEmpty
            ? 0
            : (pendingOverlayHeight > 0 ? pendingOverlayHeight + 10 : 0)
    }

    /// Extra scrollback clearance beyond the dock's band: pending prompts, plus the fade
    /// above the band so the last line rests fully clear of it at the bottom.
    private var extraScrollPadding: CGFloat {
        pendingScrollPadding + (bottomContentInset > 0 ? Self.insetFadeHeight : 0)
    }

    private var baseBackgroundNSColor: NSColor {
        surfaceBackground ?? NSColor(ghostty.config.backgroundColor)
    }

    private var baseBackgroundColor: Color {
        Color(nsColor: baseBackgroundNSColor)
    }

    private var transcriptTheme: PCodeTranscriptTheme {
        PCodeTranscriptTheme.make(
            background: baseBackgroundNSColor,
            foreground: NSColor(ghostty.config.foregroundColor))
    }

    private var colorScheme: ColorScheme {
        baseBackgroundNSColor.isLightColor ? .light : .dark
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            PCodeLiveTranscriptRepresentable(
                sessionID: sessionID,
                hostID: hostID,
                theme: transcriptTheme,
                typography: typography,
                controller: controller,
                bottomContentInset: bottomContentInset,
                extraBottomScrollPadding: extraScrollPadding,
                composerSurface: composerSurface,
                nativePane: nativePane)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if bottomContentInset > 0 {
                // The whole composer inset band (0..<bottomContentInset) is opaque, so the
                // dock's status strip at its top sits on a solid surface with no text behind it;
                // scrolling lines melt out in a short fade just above the band. The fade stays
                // under the 14pt gap below the Jump-to-bottom button so it never veils it.
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [
                            baseBackgroundColor.opacity(0),
                            baseBackgroundColor,
                        ],
                        startPoint: .top,
                        endPoint: .bottom)
                        .frame(height: Self.insetFadeHeight)
                    baseBackgroundColor
                        .frame(height: bottomContentInset)
                }
                .allowsHitTesting(false)
            }

            VStack(spacing: 8) {
                if !controller.visiblePendingPrompts.isEmpty {
                    PCodePendingPromptsOverlay(
                        prompts: controller.visiblePendingPrompts,
                        theme: transcriptTheme,
                        typography: typography)
                        .background(
                            GeometryReader { proxy in
                                Color.clear
                                    .onAppear { pendingOverlayHeight = proxy.size.height }
                                    .onChange(of: proxy.size.height) { _, newHeight in
                                        pendingOverlayHeight = newHeight
                                    }
                            }
                        )
                        .allowsHitTesting(false)
                }

                if showsConnectionCard {
                    PCodeHostConnectionCard(
                        state: controller.connectionState,
                        onReopen: { controller.reopenHost() })
                        .padding(.horizontal, 18)
                        .allowsHitTesting(controller.connectionState.showsAction)
                        .transition(.opacity)
                }
            }
            .padding(.bottom, max(12, bottomContentInset + 10))
        }
        .animation(
            PCodeMotion.overlay(isOpen: showsConnectionCard, reduceMotion: reduceMotion),
            value: controller.connectionState)
        .animation(PCodeMotion.promptQueue(reduceMotion: reduceMotion), value: controller.visiblePendingPrompts)
        .onChange(of: controller.visiblePendingPrompts.isEmpty) { _, isEmpty in
            if isEmpty { pendingOverlayHeight = 0 }
        }
        .background(baseBackgroundColor)
        .environment(\.colorScheme, colorScheme)
    }
}

/// Pending steering and queued messages, pinned just above the docked editor. Each is
/// framed like a sent prompt in the transcript's prompt style (`PCodePromptRowView`), so
/// it reads as the message it will become: it rises from the editor when submitted and
/// lifts upward into scrollback when delivered.
struct PCodePendingPromptsOverlay: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject private var preferences = PCodeTranscriptPreferences.shared
    let prompts: [PCodePendingPrompt]
    let theme: PCodeTranscriptTheme
    @ObservedObject var typography: PCodeTypography

    private static let maxVisibleBubbles = 3

    var body: some View {
        let style = preferences.promptStyle
        let visible = Array(prompts.prefix(Self.maxVisibleBubbles))
        let overflow = max(0, prompts.count - visible.count)
        let alignment: HorizontalAlignment = style == .rightPill ? .trailing : .leading
        let columnWidth = PCodeTranscriptDocumentView.readingMeasures(for: typography.snapshot).prose

        let bodyWeight = style.bodyWeight(base: typography.snapshot.weight)

        VStack(alignment: alignment, spacing: style == .band ? 0 : 8) {
            ForEach(visible) { item in
                PCodePendingPromptBubble(
                    prompt: item,
                    style: style,
                    theme: theme,
                    bodyFont: Font(typography.snapshot.proseNSFont(weight: bodyWeight)),
                    columnWidth: columnWidth)
                    .transition(Self.transition(for: style))
            }

            if overflow > 0 {
                overflowLabel(count: overflow)
                    .padding(.top, style == .band ? 6 : 0)
                    .padding(.leading, style == .band ? PCodeProseRowView.textInsetX : 0)
                    .modifier(PCodeTranscriptColumn(alignment: style == .rightPill ? .trailing : .leading,
                                                    width: columnWidth, enabled: style == .band))
                    .transition(Self.transition(for: style))
            }
        }
        // A band spans the pane like the transcript's; the rest sit in its text column.
        .modifier(PCodeTranscriptColumn(alignment: style == .rightPill ? .trailing : .leading,
                                        width: columnWidth, enabled: style != .band))
    }

    private func overflowLabel(count: Int) -> some View {
        Text("+\(count) more waiting")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(ghostty.config.foregroundColor.opacity(0.62))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(ghostty.config.backgroundColor)
                    .shadow(color: .black.opacity(theme.isDark ? 0.28 : 0.08), radius: 6, x: 0, y: 2)
            )
            .overlay(
                Capsule()
                    .strokeBorder(ghostty.config.foregroundColor.opacity(theme.isDark ? 0.14 : 0.10), lineWidth: 1)
            )
    }

    private static func transition(for style: PCodePromptStyle) -> AnyTransition {
        // Scaling a full-width band reads as a wobble; it only slides and fades.
        guard style != .band else {
            return .asymmetric(
                insertion: .offset(y: 16).combined(with: .opacity),
                removal: .offset(y: -14).combined(with: .opacity))
        }
        let anchorIn: UnitPoint = style == .rightPill ? .bottomTrailing : .bottomLeading
        let anchorOut: UnitPoint = style == .rightPill ? .topTrailing : .topLeading
        return .asymmetric(
            insertion: .offset(y: 16)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.96, anchor: anchorIn)),
            removal: .offset(y: -14)
                .combined(with: .opacity)
                .combined(with: .scale(scale: 0.97, anchor: anchorOut))
        )
    }
}

/// Confines content to the transcript's centred prose column (`width`, the reading
/// measure), as `PCodeTranscriptDocumentView.columnMetrics` lays out its rows.
private struct PCodeTranscriptColumn: ViewModifier {
    let alignment: Alignment
    let width: CGFloat
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .frame(maxWidth: width, alignment: alignment)
                .padding(.horizontal, PCodeTranscriptDocumentView.horizontalPadding)
                .frame(maxWidth: .infinity, alignment: .center)
        } else {
            content
        }
    }
}

/// One pending user message, framed for `style`. Steering ones carry the accent and a
/// subtle live pulse; queued next-turn ones stay neutral. Every frame is opaque, since
/// it floats over scrolling transcript text.
private struct PCodePendingPromptBubble: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @Environment(\.displayScale) private var displayScale
    @Environment(\.pcodeWindowOnScreen) private var onScreen
    let prompt: PCodePendingPrompt
    let style: PCodePromptStyle
    let theme: PCodeTranscriptTheme
    let bodyFont: Font
    let columnWidth: CGFloat

    private var isSteering: Bool { prompt.mode == .steering }

    private var accentColor: Color {
        Color(nsColor: theme.accent)
    }

    private var foreground: Color { ghostty.config.foregroundColor }

    private var hairlineHeight: CGFloat {
        1.0 / max(1.0, displayScale)
    }

    /// The tint over the opaque backing; a band's matches the transcript band's wash.
    private var surfaceFill: Color {
        switch (style, isSteering) {
        case (.band, true): return accentColor.opacity(theme.isDark ? 0.10 : 0.07)
        case (.band, false): return foreground.opacity(theme.isDark ? 0.035 : 0.036)
        case (.leftWash, false): return foreground.opacity(theme.isDark ? 0.075 : 0.062)
        case (_, true): return accentColor.opacity(theme.isDark ? 0.16 : 0.11)
        case (_, false): return foreground.opacity(theme.isDark ? 0.085 : 0.055)
        }
    }

    private var borderColor: Color {
        if isSteering {
            return accentColor.opacity(theme.isDark ? 0.42 : 0.34)
        }
        return foreground.opacity(theme.isDark ? 0.16 : 0.12)
    }

    /// The transcript band's hairline, accented while steering.
    private var hairlineColor: Color {
        isSteering
            ? accentColor.opacity(theme.isDark ? 0.36 : 0.28)
            : foreground.opacity(theme.isDark ? 0.09 : 0.08)
    }

    private var shadowColor: Color { .black.opacity(theme.isDark ? 0.28 : 0.08) }

    var body: some View {
        switch style {
        case .band: band
        case .bar: bar
        case .rightPill: rounded(cornerRadius: 14, alignment: .trailing)
        case .leftWash: rounded(cornerRadius: 11, alignment: .leading)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            label
            Text(prompt.text)
                .font(bodyFont)
                .foregroundStyle(foreground.opacity(0.92))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var label: some View {
        HStack(spacing: 5) {
            if isSteering {
                PCodePulsingSymbolRepresentable(
                    symbolName: "arrow.turn.up.right",
                    pointSize: 9.5,
                    weight: .semibold,
                    tintColor: theme.accent,
                    minOpacity: 0.45,
                    duration: PCodeMotion.scaled(PCodeMotion.pulseDuration),
                    environmentOnScreen: onScreen
                )
                .fixedSize()
                Text("Steering")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accentColor)
            } else {
                Image(systemName: "clock")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.56))
                Text("Queued")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(foreground.opacity(0.62))
            }
        }
    }

    /// Edge to edge with top and bottom hairlines, text in the transcript's column.
    private var band: some View {
        content
            .padding(.vertical, 10)
            // Inset like the transcript's band and prose, so a landing prompt doesn't shift.
            .padding(.horizontal, PCodeProseRowView.textInsetX)
            .modifier(PCodeTranscriptColumn(alignment: .leading, width: columnWidth, enabled: true))
            .background(
                ZStack {
                    ghostty.config.backgroundColor
                    surfaceFill
                }
            )
            .overlay(alignment: .top) { hairlineColor.frame(height: hairlineHeight) }
            .overlay(alignment: .bottom) { hairlineColor.frame(height: hairlineHeight) }
    }

    /// A slim accent rail beside the text, as the transcript's bar style draws it.
    private var bar: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isSteering ? accentColor : foreground.opacity(0.3))
                .frame(width: 3)
            content
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 6)
        .padding(.trailing, 14)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(ghostty.config.backgroundColor)
                .shadow(color: shadowColor, radius: 6, x: 0, y: 2)
        )
        .frame(maxWidth: 540, alignment: .leading)
    }

    /// The soft pill and wash: a content-hugging rounded surface.
    private func rounded(cornerRadius: CGFloat, alignment: Alignment) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(ghostty.config.backgroundColor)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(surfaceFill)
                }
                .shadow(color: shadowColor, radius: 6, x: 0, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .frame(maxWidth: 540, alignment: alignment)
    }
}

/// Native status card shown in the transcript pane when a session host failed and, in
/// terminal panes only, while it is starting, relaunching or waiting to reconnect.
struct PCodeHostConnectionCard: View {
    @EnvironmentObject var ghostty: Ghostty.App
    let state: PCodeLiveTranscriptController.ConnectionState
    var onReopen: (() -> Void)? = nil

    var body: some View {
        switch state {
        case .connected:
            EmptyView()
        case .starting:
            card(
                title: "Starting session host…",
                detail: nil,
                isError: false,
                showsSpinner: true,
                showsReopen: false)
        case .relaunching(let attempt, _):
            card(
                title: "Restarting session host…",
                detail: attempt > 1 ? "Attempt \(attempt)" : nil,
                isError: false,
                showsSpinner: true,
                showsReopen: false)
        case .hostStopped(let message):
            card(
                title: message,
                detail: "Waiting to reconnect…",
                isError: false,
                showsSpinner: true,
                showsReopen: false)
        case .failedToStart(let message):
            card(
                title: "Session host didn't start",
                detail: message,
                isError: true,
                showsSpinner: false,
                showsReopen: true)
        case .error(let message):
            card(
                title: "Session host error",
                detail: message,
                isError: true,
                showsSpinner: false,
                showsReopen: true)
        }
    }

    private func card(
        title: String,
        detail: String?,
        isError: Bool,
        showsSpinner: Bool,
        showsReopen: Bool
    ) -> some View {
        HStack(spacing: 10) {
            if showsSpinner {
                ProgressView()
                    .controlSize(.small)
            } else if isError {
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isError ? Color.red : ghostty.config.foregroundColor.opacity(0.88))
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(ghostty.config.foregroundColor.opacity(0.58))
                        .lineLimit(4)
                }
            }
            if showsReopen, let onReopen {
                Button("Reopen", action: onReopen)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(ghostty.config.backgroundColor)
                .shadow(color: .black.opacity(0.22), radius: 10, x: 0, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(
                    isError ? Color.red.opacity(0.45) : ghostty.config.splitDividerColor,
                    lineWidth: 1)
        )
    }
}
