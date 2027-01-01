import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// One session shown in the workspace: its native transcript and composer, and its
/// optional bottom shell.
final class SessionPane: ObservableObject, Identifiable {
    let id = UUID()
    /// The native composer's connection to the session host. The host is spawned
    /// headless and the composer talks to it over its socket; the pane runs no terminal
    /// for the session (the bottom shell split is the only Ghostty surface).
    let composer: ComposerSession
    /// Kept by the transcript below, for the model pill's logo.
    let headingSight = LiveHeadingSight()
    let questions = InlineQuestions()
    /// The most recently mounted transcript, so a live peek scrolls this pane's.
    weak var transcriptScrollView: TranscriptScrollView? {
        didSet {
            guard let scrollView = transcriptScrollView else { return }
            // Set from `makeNSView` and view updates: publish after them, not inside.
            // A transcript this pane has since replaced is ignored.
            let publish: (Bool) -> Void = { [weak self, weak scrollView] shown in
                DispatchQueue.main.async {
                    guard let self, let scrollView, self.transcriptScrollView === scrollView,
                          self.showsThinking != shown else { return }
                    self.showsThinking = shown
                }
            }
            let publishAssets: ([SessionAsset]) -> Void = { [weak self, weak scrollView] assets in
                DispatchQueue.main.async {
                    guard let self, let scrollView, self.transcriptScrollView === scrollView,
                          self.sessionAssets != assets else { return }
                    self.sessionAssets = assets
                }
            }
            MainActor.assumeIsolated {
                let document = scrollView.transcriptDocumentView
                publish(document.showThinking)
                document.onShowThinkingChange = publish
                document.onSessionAssetsChange = publishAssets
                publishAssets(document.sessionAssets)
            }
        }
    }
    /// How many mounted rows above the editor hold this transcript's jump control
    /// (`TranscriptLatestReader`). With none, the transcript floats an arrow instead.
    @MainActor var jumpControlRows = 0 {
        didSet { transcriptScrollView?.jumpControlInRow = jumpControlRows > 0 }
    }
    /// The native transcript's thinking visibility, published for the composer's toggle.
    @Published private(set) var showsThinking = ThinkingVisibility.loadDefaultFromPreferences()
    /// What the thinking toggle goes back to from showing every thought.
    @MainActor var thinkingBeforeShown: ThinkingDisplay {
        transcriptScrollView?.transcriptDocumentView.thinkingBeforeShown
            ?? TranscriptPreferences.shared.thinkingBeforeShown
    }
    /// All readable media assets and attachments in this session's transcript.
    @Published private(set) var sessionAssets: [SessionAsset] = []

    /// Open all of this session's assets in the full-window slideshow viewer,
    /// or close the overlay if it is already open.
    @MainActor
    func openSessionAssets(at index: Int = 0) {
        guard let scrollView = transcriptScrollView else { return }
        if WorkspacePreview.dismissActive(in: scrollView.window) { return }
        let document = scrollView.transcriptDocumentView
        let assets = sessionAssets
        let theme = document.theme
        guard !assets.isEmpty else { return }
        let hasDrawings = assets.contains { $0.drawing != nil }
        let present: ([SessionAsset]) -> Void = { [weak scrollView, weak document] resolved in
            guard let scrollView, let document, !resolved.isEmpty else { return }
            _ = WorkspacePreview.showAssets(
                resolved,
                at: index,
                ask: document.onAskAbout,
                reveal: { [weak document] rowID in
                    document?.revealRow(id: rowID)
                },
                from: scrollView)
        }
        if !hasDrawings {
            present(assets)
            return
        }
        let colors = ThemedDrawing.colors(theme)
        Task { @MainActor in
            var resolved: [SessionAsset] = []
            for asset in assets {
                if let ready = await asset.resolved(colors: colors) {
                    resolved.append(ready)
                }
            }
            present(resolved)
        }
    }
    /// The transcript this pane has on screen.
    var shownTranscript: TranscriptScrollView? { transcriptScrollView }
    /// Where the pane was opened. The session can run elsewhere (a worktree): the host
    /// reports that as `composer.state.workspace`, which the Inspector stores follow.
    let directory: String

    /// This pane's slice of the GUI Sandbox (`GUISandbox`); one per pane, so a
    /// relaunched pane starts with a clean allowlist.
    var guiSandboxKey: String { id.uuidString }
    /// The apps its agent has open there, for the sidebar row.
    @Published private(set) var guiSandboxUse: GUISandboxUse?
    private var guiSandboxUseObserver: AnyCancellable?
    private var leavingApps: Task<Void, Never>?

    /// The hidden Chrome this session shares with its agent (`/browser`).
    @Published private(set) var liveBrowser: LiveBrowser?
    /// Why the browser isn't there yet, once the user has asked for it.
    @Published private(set) var liveBrowserFailure: String?
    @Published private(set) var liveBrowserStarting = false
    private var liveBrowserPrompts: AnyCancellable?

    /// The host's browser to show. The same one again (a reconnect) keeps the page as it is.
    @MainActor
    func openLiveBrowser(_ params: [String: Any]) -> [String: Any] {
        guard let chrome = (params["chrome"] as? String).flatMap(URL.init(string:)),
              let control = (params["control"] as? String).flatMap(URL.init(string:)),
              [chrome, control].allSatisfy({ $0.scheme == "ws" && $0.host() == "127.0.0.1" }) else {
            return ["ok": false, "error": "Not a live browser on this Mac."]
        }
        if liveBrowser?.matches(chrome: chrome, control: control) != true {
            liveBrowser?.close()
            let browser = LiveBrowser(
                chrome: chrome, control: control, front: params["front"] as? String ?? "",
                tabs: params["tabs"] as? [String] ?? [])
            browser.onPicked = { [weak self] draft in self?.composer.insert(draft) }
            browser.onHandedBack = { [weak self] in MainActor.assumeIsolated { self?.onLiveHandedBack?() } }
            browser.onLastTabClosed = { [weak self] in self?.quitLiveBrowser() }
            liveBrowserPrompts = composer.$state.map(\.busy).removeDuplicates().filter { $0 }
                .sink { [weak browser] _ in MainActor.assumeIsolated { browser?.offerShownTab() } }
            liveBrowser = browser
            browser.open()
        }
        // Not if the user opened it and put it away again before it was ready.
        let putAway = liveBrowserStarting && !(inspectorState.isOpen && inspectorState.activeTab == .live)
        if params["reveal"] as? Bool == true, !putAway { inspectorState.selectTab(.live) }
        return ["ok": true]
    }

    /// Show the agent's apps as it opens the first, but not over a page the user is in the middle of.
    @MainActor
    func introduceApps(_ introduce: (_ isShown: @escaping () -> Bool, _ show: () -> Void) -> Void) {
        let state = inspectorState
        if state.isOpen, state.activeTab == .live, liveBrowser?.userDriving == true { return }
        introduce({ [weak state] in state?.isOpen == true && state?.activeTab == .gui }) { state.selectTab(.gui) }
    }

    /// Put the Apps tab away once the agent's last app is gone, so it doesn't hold its space
    /// for nothing. It waits a moment, since the agent may be relaunching the app.
    @MainActor
    func appsChanged(anyOpen: Bool, grace: Duration = .seconds(2), isLaunching: @escaping () -> Bool) {
        leavingApps?.cancel()
        leavingApps = nil
        guard !anyOpen else { return }
        leavingApps = Task { [weak self] in
            repeat {
                try? await Task.sleep(for: grace)
                if Task.isCancelled { return }
            } while isLaunching()
            guard let self else { return }
            inspectorState.leaveApps()
            GUISandbox.shared.sessions[guiSandboxKey]?.forgetLastClosed()
        }
    }

    /// Show the live browser, starting it when there is none.
    @MainActor
    func showLiveBrowser() {
        inspectorState.selectTab(.live)
        if let liveBrowser, liveBrowser.status != .closed {
            liveBrowser.takeKeyboard()
        } else {
            startLiveBrowser()
        }
    }

    @MainActor
    func startLiveBrowser() {
        guard !liveBrowserStarting else { return }
        liveBrowserStarting = true
        liveBrowserFailure = nil
        // Take the keyboard once it opens only if the user is still waiting for it.
        let editor = composer.textView
        let (window, draft) = (editor?.window, editor?.string)
        let responder = window?.firstResponder
        Task { @MainActor in
            // A new session's host may still be coming up.
            for _ in 0..<60 where composer.connection != .attached { try? await Task.sleep(for: .milliseconds(250)) }
            composer.setLiveBrowser(true) { [weak self] failure in
                self?.liveBrowserStarting = false
                guard let self else { return }
                liveBrowserFailure = failure
                if failure == nil, inspectorState.isOpen, inspectorState.activeTab == .live,
                   window?.firstResponder === responder, editor?.string == draft {
                    liveBrowser?.takeKeyboard()
                }
            }
        }
    }

    /// Close Chrome and everything in it. Closing the panel only hides it.
    @MainActor
    func quitLiveBrowser() {
        inspectorState.leaveLive()
        liveBrowser?.close()
        liveBrowser = nil
        composer.setLiveBrowser(false) { [weak self] failure in
            if let failure { self?.composer.showToast(failure) }
        }
    }

    /// Go on from the shown page in an ordinary browser window, which can do what a hidden one
    /// can't. The shared browser closes once that window is open.
    @MainActor
    func openBrowserInWindow() {
        guard let browser = liveBrowser else { return }
        composer.openBrowserWindow(at: browser.shownPage?.url ?? "") { [weak self] failure in
            guard let self else { return }
            if let failure { return composer.showToast(failure, seconds: 5) }
            if liveBrowser === browser {
                inspectorState.leaveLive()
                browser.close()
                liveBrowser = nil
            }
            composer.showToast("The agent uses the browser window now. /browser off closes it.", seconds: 5)
        }
    }

    /// The pane is going away: stop answering its host's browser and GUI requests, and
    /// quit (or rescue) the apps it launched on the GUI Sandbox.
    func detachAgentHandlers() {
        composer.onBrowserAction = nil
        composer.onGUIAction = nil
        MainActor.assumeIsolated { liveBrowser?.close() }
        let key = guiSandboxKey
        MainActor.assumeIsolated { GUISandbox.shared.endSession(key) }
    }

    /// The project folder this pane is grouped under (main checkout for worktrees).
    let projectPath: String
    /// Whether this pane was opened to resume an existing saved session.
    private(set) var resuming: Bool
    /// A new native session nothing has been sent from yet (`BlankPane`): it shows
    /// the empty-pane block and is listed as a draft. Once false, it stays false.
    @Published private(set) var isBlank = false
    /// Its unread reply was read since it was opened (`Workspace.settleReadSessions`).
    var readThisVisit = false
    private var blankSubscription: AnyCancellable?
    /// Called when `isBlank` turns false, so the sidebar regroups the row.
    var onBlankEnded: (() -> Void)?
    /// The session pcode reports (`pcode;session;<id>`), once it has.
    @Published var sessionID: String?
    /// The session this pane was forked from (`/fork`, `--fork`), seeded immediately on
    /// fork so the sidebar nests it beneath its parent before the host finishes booting.
    @Published var forkedFrom: String?
    /// The saved label of the session this pane was opened to resume, so the
    /// sidebar names it straight away rather than as a new session until pcode
    /// boots and reports a title or the saved-session list catches up.
    var openedLabel: String?
    /// The backlog task this pane was started for, so the sidebar hides that task's row the
    /// moment the pane exists rather than when the host binds it seconds later.
    var launchedTaskID: String?
    /// `launchedTaskID` only while the start animation runs: the session row shares the
    /// backlog row's matched-geometry id just long enough to glide in. Kept longer, it would
    /// pair the transition planner's remove/insert copies on every later section move.
    var launchGlideTaskID: String?
    /// The session host pcode attaches to (`pcode;host;<id>`), even before turn 1 creates a session id.
    @Published var hostID: String?
    /// Last non-empty host id seen for this pane, kept across client teardown so closing stops the host.
    var lastHostID: String?
    /// The id the app asked pcode to start this pane's host with (`PCODE_HOST_ID`),
    /// so closing the pane stops that host even before it has reported itself.
    var launchHostID: String?
    /// When this pane was last on screen (shown or peeked); hibernation counts from here.
    var lastShownAt = Date()
    /// A `release` request for hibernating this pane is in flight.
    var hibernating = false

    /// What stopping this pane's pcode would lose; nil when it can't tell.
    var work: PaneWork? {
        guard case .attached = composer.connection else { return nil }
        let state = composer.state
        return PaneWork(
            // Starting with nothing sent loses nothing, as the strip shows.
            busy: state.busy, starting: state.startupPending && state.busy,
            draft: !(composer.textView?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            queued: state.queuedPrompts.count + composer.outbox.count, jobs: state.jobCount,
            asidesRunning: state.asidesRunning, asidesReady: state.asidesReady)
    }
    /// True once the pane can take input (set as soon as its composer is observed).
    @Published private(set) var isReady = false
    /// The session's title, for the sidebar: its host's while one holds the session,
    /// else the terminal's (`PaneStateResolver`). Copied out so the sidebar does
    /// not observe the whole surface, which publishes on every resize and focus change.
    @Published private(set) var title = ""
    /// Active model (`provider:name`), effort, and context usage (`used/limit`)
    /// streamed from the session host for the native window titlebar.
    @Published private(set) var modelName = ""
    @Published private(set) var rateLimitFallbackFrom = ""
    @Published private(set) var team: ModelTeamInfo? = nil
    @Published private(set) var modelEffort = ""
    @Published private(set) var contextUsage = ""
    /// What the session started with (instruction files, skills, MCP servers, sandbox,
    /// branch), as its host last reported it (`session_context`).
    @Published var sessionContext = SessionContext()
    /// The session host's entry while one holds this pane's session.
    @Published private(set) var hostStatus: HostStatus?
    private var resolver = PaneStateResolver()
    private var turnCycle = PaneStateResolver.TurnCycle()
    private var isWaitingForTrust = false

    private var titleSubscription: AnyCancellable?
    private var metadataSubscription: AnyCancellable?
    private var workspaceSubscription: AnyCancellable?
    private var hostSubscription: AnyCancellable?
    private var progressSubscription: AnyCancellable?
    private var inspectorOpenSubscription: AnyCancellable?

    /// What the session is doing, from its host while hosted and the native composer
    /// or terminal (OSC 9;4): waiting on user input, a turn running, a failed/incomplete
    /// state, or idle.
    enum Activity: Equatable { case idle, running, waiting, failed }
    @Published private(set) var activity: Activity = .idle
    /// Pane-level host/startup failure message (connection lost/failed or startupError).
    @Published private(set) var liveFailureReason: String?
    /// Explicit dismissal of a pane-level or unhosted failure (Clear Error / Restore Error).
    @Published var paneErrorDismissed = false
    /// Called when the pane's activity state transitions, so collapsed folder headers refresh.
    var onActivityChange: (() -> Void)?
    /// Called when a turn begins running, so the workspace clears any prior failure acknowledgment.
    var onTurnStarted: (() -> Void)?
    /// Called when a turn ends (running/waiting to idle or failed), so the workspace
    /// can mark its response unseen if nobody is looking at it.
    var onTurnFinished: (() -> Void)?
    /// A finished turn's response that hasn't been looked at here yet. Kept
    /// by session ID in the workspace, so it survives restarts.
    @Published var unseen = false
    /// Where unread rows start in the transcript while this pane is shown: what the
    /// user had seen of the session when they selected it with a response unread. Nil
    /// otherwise, and cleared when the pane is left.
    var unreadBoundary: UnreadBoundary.Position?
    /// The viewport before background output moved the tail, including when pinned.
    var previousReadingPosition: TranscriptPosition?
    /// When this pane was opened.
    let createdAt: Date = Date()
    /// Fallback sort key before a saved session's creation time is loaded; refreshed on `/new`.
    private(set) var sessionStartedAt: Date = Date()
    /// When the most recent turn finished in this pane during this app session.
    @Published private(set) var lastResponseDate: Date?
    /// An observed turn failure stays here unless the notification watcher takes it.
    /// A focused session doesn't get an alert, but still needs an Inbox entry.
    var hasUnannouncedFailure = false
    /// Per-session right-hand Inspector state and live stores.
    let inspectorState: InspectorState
    let changesStore: SessionChangesStore
    /// Where this session's changes stand, as Git and GitHub have it.
    let workWatch = WorkWatch()
    let filesStore: InspectorFilesStore
    let agentsStore: InspectorAgentsStore
    let commandsStore: InspectorCommandsStore
    let treeStore: ConversationTreeStore
    /// Whose stream the pane shows (Main or one worker) and whether finished workers are listed.
    let activeAgentsUI = ActiveAgentsUIState()
    weak var workerEditor: ComposerTextView?
    /// The agent no longer waits for the user in the live browser.
    var onLiveHandedBack: (@MainActor () -> Void)?
    /// `PCODE_DEBUG_ACTIVITY_FILE`'s poller (`startDebugActivityFeed`).
    var debugActivityTimer: Timer?
    /// The history the stores above were last rebuilt from (`applyInspectorEvent`).
    var inspectorHistory = InspectorHistoryWatermark()
    /// Events deferred for `filesStore`, `agentsStore`, and `commandsStore` while the Inspector
    /// is closed (non-nil only after a `.history` arrived while closed). Each entry preserves its
    /// arrival time so live elapsed timers stay accurate if flushed mid-run. Flushed on Inspector
    /// open, item inspection, or live background-job activity.
    private var pendingDeferredInspectorEvents: [(event: HostEvent, receivedAt: Date)]?
    /// Fires when `.history` is buffered while the Inspector is closed, so a mounted result
    /// flushes late history/reconnect replays without triggering `pane.objectWillChange`
    /// on every deferred tool or command event.
    let deferredInspectorEventsBuffered = PassthroughSubject<Void, Never>()
    /// Set when `openForWorkerQuestion()` fires before a woken session's agents arrive.
    private var pendingWorkerQuestionSelection = false
    /// Whether `filesStore`, `agentsStore`, and `commandsStore` have a deferred history waiting.
    var hasDeferredInspectorEvents: Bool { pendingDeferredInspectorEvents != nil }
    private static let maxDeferredInspectorLiveEvents = 2_000
    /// Wired by `LiveTranscriptPane` so the conversation tree can scroll the active transcript
    /// to a turn. False when the transcript has no such turn (yet).
    var onScrollToTurn: ((String) -> Bool)?
    var navigationPosition: (() -> TranscriptPosition?)?
    var onRestoreNavigationPosition: ((TranscriptPosition) -> Bool)?
    /// Wired by `LiveTranscriptPane` so the Activity tab can reveal and highlight a tool call
    /// (auto-expanding its collapsed tool group if needed).
    var onRevealTranscriptItem: ((String) -> Bool)?
    /// Mount and history can arrive in either order. Keep the offset through both.
    private var pendingPosition: (position: TranscriptPosition, until: Date)?
    /// How long a pending reveal waits for history: past that, a later redraw (a relaunch,
    /// a reconnect) must not jump to an old search hit, nor must a turn this pane never
    /// shows (another branch).
    static let revealTurnPatience: TimeInterval = 10

    /// Something is about to be shown in this session (a search hit, a new picture in its draft).
    /// Keep side-by-side tools and worker drafts, but move anything covering it out of the way.
    @MainActor
    func uncover(width: CGFloat) {
        if agentsStore.overview.mode == .expanded { agentsStore.overview.toggleExpanded() }
        if composer.btwDrawer.isOpen, BtwSideChatLayout.shouldUseOverlay(totalWidth: width) {
            composer.closeBtw()
        }
        guard inspectorState.isOpen else { return }
        if InspectorState.shouldUseOverlay(containerWidth: width) {
            inspectorState.close()
        } else {
            inspectorState.isExpanded = false
            inspectorState.dismissTransientOverlays()
        }
    }

    /// Scroll to `turnID` now, or once the history holding it loads (soon).
    func revealTurn(_ turnID: String) {
        showActivityForReveal()
        restoreNavigationPosition(.turn(turnID, offset: -12))
    }

    /// Unfold and scroll to a session search's match now, or once its history loads (soon).
    func revealMatch(_ match: SearchMatch) {
        showActivityForReveal()
        restoreNavigationPosition(.match(match))
    }

    func restoreNavigationPosition(_ position: TranscriptPosition) {
        pendingPosition = (position, Date().addingTimeInterval(Self.revealTurnPatience))
        retryPendingPosition()
    }

    func retryPendingPosition() {
        guard let pending = pendingPosition else { return }
        if pending.until <= Date() || onRestoreNavigationPosition?(pending.position) == true {
            pendingPosition = nil
        }
    }

    @MainActor
    func applyInspectorEvent(_ event: HostEvent) {
        if case .history = event, pendingPosition != nil {
            DispatchQueue.main.async { [weak self] in self?.retryPendingPosition() }
        }
        if case .sessionMetadata(let model, let effort, let context, let fallbackFrom, let team) = event {
            if modelName != model { modelName = model }
            if rateLimitFallbackFrom != fallbackFrom { rateLimitFallbackFrom = fallbackFrom }
            if self.team != team { self.team = team }
            if modelEffort != effort { modelEffort = effort }
            if contextUsage != context { contextUsage = context }
            return
        }
        if case .sessionContext(let context) = event {
            if sessionContext != context { sessionContext = context }
            return
        }
        guard inspectorHistory.shouldApply(event, sessionID: sessionID) else {
            // The tree rereads every branch from disk (off the main thread) on `.history`,
            // which can hold branches the active history doesn't show: keep doing that.
            treeStore.apply(event)
            return
        }
        changesStore.setDefersHunkParsing(!inspectorState.isOpen)
        changesStore.apply(event, sessionID: sessionID)
        if inspectorState.isOpen || agentsStore.overview.mode != .hidden {
            flushDeferredInspectorEvents()
            filesStore.apply(event)
            agentsStore.apply(event)
            commandsStore.apply(event)
        } else {
            applyOrDeferClosedInspectorEvent(event)
        }
        resolvePendingWorkerQuestionSelectionIfNeeded()
        treeStore.apply(event)
        if case .conversationReset = event { pendingWorkerQuestionSelection = false }
    }

    /// Answer, message or stop a top-level worker on this pane's host, and keep what the
    /// reader said in the worker's conversation.
    @MainActor
    func manageWorker(
        action: String,
        workerID: String,
        text: String,
        completion: @escaping @MainActor (Result<String, Error>) -> Void
    ) {
        let agentsStore = agentsStore
        let target = agentsStore.agents.first { $0.isActive && $0.workerID == workerID }?.id
        HostControlRPC.manageWorker(
            action: action,
            workerID: workerID,
            text: text,
            sessionID: sessionID,
            hostID: controlHostID,
            completion: { [weak agentsStore] result in
                if case .success = result, let target, action == "message" || action == "answer" {
                    agentsStore?.recordUserMessage(agentID: target, text: text)
                }
                completion(result)
            }
        )
    }

    /// Apply a burst of host events (a connect's catch-up) with each Inspector store
    /// rebuilding its lists once at the end; per event, each rebuild re-sorted everything
    /// and a long busy turn held the main thread for seconds.
    @MainActor
    func coalescingInspectorRebuilds(_ body: () -> Void) {
        changesStore.coalescingRebuilds {
            agentsStore.coalescingRebuilds {
                commandsStore.coalescingRebuilds(body)
            }
        }
    }

    @MainActor
    func flushDeferredInspectorEvents() {
        if inspectorState.isOpen {
            changesStore.setDefersHunkParsing(false)
        }
        guard let queued = pendingDeferredInspectorEvents else { return }
        pendingDeferredInspectorEvents = nil
        agentsStore.coalescingRebuilds {
            commandsStore.coalescingRebuilds {
                for item in queued {
                    filesStore.apply(item.event)
                    agentsStore.apply(item.event, now: item.receivedAt)
                    commandsStore.apply(item.event, now: item.receivedAt)
                }
            }
        }
        resolvePendingWorkerQuestionSelectionIfNeeded()
    }

    @MainActor
    func invalidateDeferredInspectorReplay() {
        inspectorHistory.invalidate()
        pendingDeferredInspectorEvents = nil
    }

    @MainActor
    private func applyOrDeferClosedInspectorEvent(_ event: HostEvent) {
        let now = Date()
        switch event {
        case .history(let events):
            // Applying `.history` resets `commandsStore`, including any post-turn failed job pill.
            commandsStore.clearPostTurnFailedJobs()
            // The team shortcut shows an in-progress turn's sub-agents with the
            // Inspector shut, so a history ending inside an open turn with workers is
            // applied now. Settled histories stay deferred until the Inspector opens.
            if Self.latestOpenTurnHasSubAgents(events) {
                pendingDeferredInspectorEvents = nil
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
                return
            }
            // Replace any older buffered history + live tail; the Inspector only needs the latest.
            pendingDeferredInspectorEvents = [(event, now)]
            deferredInspectorEventsBuffered.send()
        case .conversationReset:
            pendingDeferredInspectorEvents = nil
            filesStore.apply(event)
            agentsStore.apply(event, now: now)
            commandsStore.apply(event, now: now)
        default:
            guard pendingDeferredInspectorEvents != nil else {
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
                return
            }
            if case .turnStarted(_, let isSide, _, _, _) = event, !isSide {
                commandsStore.clearPostTurnFailedJobs()
            }
            if Self.startsTurn(event) && !agentsStore.agents.isEmpty || Self.requiresImmediateInspectorUpdate(event) {
                flushDeferredInspectorEvents()
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
                return
            }
            guard Self.affectsDeferredInspectorStores(event) else { return }
            if (pendingDeferredInspectorEvents?.count ?? 0) >= Self.maxDeferredInspectorLiveEvents {
                flushDeferredInspectorEvents()
                filesStore.apply(event)
                agentsStore.apply(event, now: now)
                commandsStore.apply(event, now: now)
            } else {
                pendingDeferredInspectorEvents?.append((event, now))
            }
        }
    }

    /// A new turn clears the team shortcut (`TeamActivityButton`), so a store
    /// that holds any hears of it at once.
    private static func startsTurn(_ event: HostEvent) -> Bool {
        if case .turnStarted(_, let isSide, _, _, _) = event { return !isSide }
        return false
    }

    /// Whether `events` ends inside an open main turn that delegated to a sub-agent, or has
    /// active/waiting worker status events after the last turn ended (a background worker
    /// still running past turn end). Settled histories stay deferred while the Inspector is
    /// shut; active turns/workers need `agentsStore` hydrated now so the team shortcut
    /// appears right after a relaunch.
    static func latestOpenTurnHasSubAgents(_ events: [HostEvent]) -> Bool {
        var mainOpen = false
        var sideOpen = false
        var mainHasSubAgents = false
        var activeWorkerAfterTurnEnd: Set<String> = []
        for event in events {
            switch event {
            case .turnStarted(_, let isSide, _, _, _):
                if isSide {
                    sideOpen = true
                } else {
                    mainOpen = true
                    mainHasSubAgents = false
                }
            case .turnEnded:
                if sideOpen {
                    sideOpen = false
                } else {
                    mainOpen = false
                    mainHasSubAgents = false
                    activeWorkerAfterTurnEnd.removeAll()
                }
            case .toolStarted(_, _, let name, _, _, _, _, _, _, _, _, _, _, _),
                 .toolSummary(_, _, let name, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                if mainOpen && !sideOpen && ToolGrouper.isDelegateTool(name) {
                    mainHasSubAgents = true
                }
            case .workerStatus(let callID, _, let question, let answered, let status, _, _, _, _, _, _, _):
                guard !callID.isEmpty else { continue }
                let lower = status?.lowercased()
                let isWaitingQuestion = !(question?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) && answered != true
                if lower == "running" || lower == "waiting" || isWaitingQuestion {
                    activeWorkerAfterTurnEnd.insert(callID)
                } else if lower == "done" || lower == "completed" || lower == "failed" || lower == "cancelled" || answered == true {
                    activeWorkerAfterTurnEnd.remove(callID)
                }
            default:
                break
            }
        }
        return (mainOpen && mainHasSubAgents) || !activeWorkerAfterTurnEnd.isEmpty
    }

    /// The overview and the composer's job pills need live data even with the inspector shut.
    private static func requiresImmediateInspectorUpdate(_ event: HostEvent) -> Bool {
        switch event {
        case .workerStatus:
            return true
        case .toolStarted(let callID, _, let name, _, _, _, _, _, _, _, let isBackgroundJob, _, _, _):
            return isBackgroundJob || ToolGrouper.isDelegateTool(name)
                || InspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
        case .toolSummary(
            callID: let callID, parentCallID: let parentCallID, name: let name,
            detail: _, command: _, failed: let failed, elapsedSeconds: _, error: _,
            result: let result, isBackgroundJob: let isBackgroundJob, exitCode: _,
            isJobFinished: let isJobFinished, toolKind: _, mcpServer: _, mcpTool: _,
            outcome: _, purpose: _, picture: _
        ):
            if isBackgroundJob
                || isJobFinished
                || InspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
            {
                return true
            }
            return parentCallID.isEmpty
                && !failed
                && !callID.isEmpty
                && InspectorCommandsStore.runningJobID(in: result) != nil
        case .commandOutput(let callID, _, _):
            return callID.hasPrefix(InspectorCommandsStore.watchedJobPrefix)
        default:
            return false
        }
    }

    /// Whether `filesStore`, `agentsStore`, or `commandsStore` consumes `event`; streaming
    /// text/thinking deltas and UI-only events are skipped so the deferred buffer stays small.
    private static func affectsDeferredInspectorStores(_ event: HostEvent) -> Bool {
        switch event {
        case .textDelta, .thinkingDelta, .message, .thinking, .editPreview,
             .warning, .error, .thinkingMode, .sessionMetadata, .sessionContext, .sessionState:
            return false
        default:
            return true
        }
    }

    @MainActor
    private func makeRoomForAgentOverview(in workspace: Workspace?) {
        workspace?.prepareForAgentOverview(self)
        if composer.btwDrawer.isOpen { composer.closeBtw() }
        if inspectorState.isExpanded || inspectorState.activeTab == .activity || agentsStore.overview.inspectorOverlays {
            inspectorState.close()
        }
        showActivityForReveal()
    }

    /// Open a sub-agent's card below the conversation, beside any already there, or close it.
    /// False when nothing is known about the worker (its delegation never started).
    @MainActor
    func toggleAgentCard(_ callID: String, in workspace: Workspace?) -> Bool {
        flushDeferredInspectorEvents()
        guard agentsStore.agent(for: callID) != nil else { return false }
        let overview = agentsStore.overview
        // Putting a card away needs no room, so the Inspector and side chat stay as they are.
        if !overview.isOpened(callID) { makeRoomForAgentOverview(in: workspace) }
        overview.toggle(callID)
        // Docking took the keyboard from the composer; closing gives it back.
        if overview.mode == .collapsed { focusInput() }
        return true
    }

    /// Follow an exchange into its conversation in the agent split.
    @MainActor
    func showAgentThread(worker id: String, in workspace: Workspace?, messageID: String? = nil) -> Bool {
        guard !id.isEmpty else { return false }
        flushDeferredInspectorEvents()
        guard let agent = messageID.flatMap({ agentsStore.agentForExchange($0) })
            ?? agentsStore.agent(for: id) ?? TranscriptEventTarget.worker(id, in: agentsStore.agents)
        else { return false }
        makeRoomForAgentOverview(in: workspace)
        agentsStore.overview.openThread(agent.id, messageID: messageID)
        return true
    }

    @MainActor
    func showAgentOverview(in workspace: Workspace? = nil, callID: String? = nil) {
        flushDeferredInspectorEvents()
        makeRoomForAgentOverview(in: workspace)
        let unfoldFinished = callID.flatMap { agentsStore.agent(for: $0)?.isActive == false } ?? false
        agentsStore.overview.open(callID: callID, unfoldFinished: unfoldFinished)
    }

    @MainActor
    func openFileInInspector(path: String, line: Int? = nil, endLine: Int? = nil, asPage: Bool = false) {
        filesStore.willNavigate?(.source(path, line: line, endLine: endLine))
        if let workspace = WorkspaceController.existing?.workspace.presentation(for: self),
           workspace.selectedPane === self
        {
            workspace.dismissDockedConductorIfNeeded()
        }
        flushDeferredInspectorEvents()
        filesStore.ensureTreeAndIndexLoaded()
        if let buffer = filesStore.openFile(path: path, line: line, endLine: endLine) {
            filesStore.showsPage(asPage, for: buffer.path)
        }
        inspectorState.openSource()
    }

    init(
        composer: ComposerSession,
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        restoringHost: Bool = false,
        forkedFrom: String? = nil
    ) {
        self.composer = composer
        self.directory = directory
        self.projectPath = Paths.normalize(projectPath ?? directory)
        self.resuming = sessionID != nil || restoringHost || forkedFrom != nil
        self.sessionID = sessionID
        self.forkedFrom = forkedFrom.flatMap { $0.isEmpty ? nil : $0 }
        let inspectorBundle = MainActor.assumeIsolated {
            // One sequencer between the two, so the Activity tab can order them together.
            let activitySequencer = ActivitySequencer()
            return (
                InspectorState(),
                SessionChangesStore(sessionDirectory: directory),
                InspectorFilesStore(sessionDirectory: directory),
                InspectorAgentsStore(sequencer: activitySequencer),
                InspectorCommandsStore(sequencer: activitySequencer),
                ConversationTreeStore(sessionID: sessionID)
            )
        }
        self.inspectorState = inspectorBundle.0
        self.changesStore = inspectorBundle.1
        self.filesStore = inspectorBundle.2
        composer.referenceDirectory = { [weak filesStore, directory] in
            MainActor.assumeIsolated { filesStore?.sessionDirectory ?? directory }
        }
        self.agentsStore = inspectorBundle.3
        self.commandsStore = inspectorBundle.4
        self.treeStore = inspectorBundle.5
        hostSubscription = $sessionID
            .combineLatest(HostWatcher.shared.$statuses)
            .map { sessionID, statuses in sessionID.flatMap { statuses[$0] } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                let markChanged = status?.runningCommands != self.hostStatus?.runningCommands
                    || status?.quietSince != self.hostStatus?.quietSince
                self.hostStatus = status
                self.composer.setQuietSince(status?.quietSince)
                if let hostID = status?.hostID { self.lastHostID = hostID }
                if self.forkedFrom == nil, let parent = status?.forkedFrom {
                    self.forkedFrom = parent
                }
                self.resolver.setHost(status)
                self.resolve()
                // Not a turn transition, but it moves the row and its Board card.
                if markChanged { self.onActivityChange?() }
            }
        inspectorOpenSubscription = MainActor.assumeIsolated {
            self.changesStore.setDefersHunkParsing(!self.inspectorState.isOpen)
            return self.inspectorState.$isOpen
                .removeDuplicates()
                .sink { [weak self] isOpen in
                    self?.changesStore.setDefersHunkParsing(!isOpen)
                    if isOpen {
                        self?.flushDeferredInspectorEvents()
                    }
                }
        }
        composer.onBrowserAction = { [weak self] action, params, completion in
            Task { @MainActor in
                guard let self else {
                    completion(["ok": false, "error": "Session closed"])
                    return
                }
                if action == "ask" || action == "ask_end" {
                    let id = params["id"] as? String ?? ""
                    if action == "ask" {
                        self.composer.askForBrowser(id: id, reason: params["reason"] as? String ?? "", completion: completion)
                    } else {
                        let ended = self.composer.endBrowserRequest(id: id)
                        completion(ended ? ["ok": true] : ["ok": false, "error": "That question isn't here."])
                    }
                    return
                }
                // What a pcode from before the built-in browser was removed may still ask for.
                guard action == "live_open" || action == "live_request" else {
                    completion(["ok": false, "error": "This browser was removed. Quit this session and open it again."])
                    return
                }
                let result = self.openLiveBrowser(params)
                guard action == "live_request", result["ok"] as? Bool == true, let browser = self.liveBrowser else {
                    completion(result)
                    return
                }
                browser.whenHandedBack { completion(["ok": true]) }
            }
        }
        composer.onGUIAction = { [weak self, weak composer] action, params, completion in
            Task { @MainActor in
                guard let self, let composer else {
                    completion(["ok": false, "code": "no_app", "error": "Session closed"])
                    return
                }
                let sandbox = GUISandbox.shared.session(self.guiSandboxKey, directory: self.directory)
                sandbox.askInComposer(composer)
                if self.guiSandboxUseObserver == nil {
                    self.guiSandboxUseObserver = GUISandbox.shared.use(by: self.guiSandboxKey)
                        .sink { [weak self] use in
                            guard let self, self.guiSandboxUse != use else { return }
                            self.guiSandboxUse = use
                            MainActor.assumeIsolated {
                                let key = self.guiSandboxKey
                                self.appsChanged(anyOpen: use != nil) {
                                    (GUISandbox.shared.sessions[key]?.pendingLaunches ?? 0) > 0
                                }
                            }
                        }
                }
                let reply = await GUISandbox.shared.perform(action, params: params, session: sandbox)
                if action == "launch", reply["ok"] as? Bool == true, !sandbox.apps.isEmpty {
                    // Known before the panel opens, so it opens at the app's size.
                    let height = composer.textView?.window.map { $0.frame.height - 100 }
                    self.inspectorState.appsWidth = sandbox.measureFit(height: height) ?? self.inspectorState.appsWidth
                    self.introduceApps(sandbox.introduce)
                }
                completion(reply)
            }
        }
        observeComposer(composer)
    }

    /// A native pane: title and activity come from the composer's host state, connection,
    /// and approval/trust prompts; it is ready at once, since its composer takes typing
    /// from the first frame.
    private func observeComposer(_ composer: ComposerSession) {
        isReady = true
        if !composer.state.model.isEmpty { modelName = composer.state.model }
        if !composer.state.rateLimitFallbackFrom.isEmpty {
            rateLimitFallbackFrom = composer.state.rateLimitFallbackFrom
        }
        if let initialTeam = composer.state.team {
            team = initialTeam
        }
        if !composer.state.effort.isEmpty { modelEffort = composer.state.effort }
        if !composer.state.context.isEmpty { contextUsage = composer.state.context }
        observeBlank(composer)
        struct ComposerMetadata: Equatable {
            let model: String
            let rateLimitFallbackFrom: String
            let team: ModelTeamInfo?
            let effort: String
            let context: String
            let startupPending: Bool
        }
        metadataSubscription = composer.$state
            .map {
                ComposerMetadata(
                    model: $0.model,
                    rateLimitFallbackFrom: $0.rateLimitFallbackFrom,
                    team: $0.team,
                    effort: $0.effort,
                    context: $0.context,
                    startupPending: $0.startupPending
                )
            }
            .removeDuplicates()
            .sink { [weak self] meta in
                guard let self else { return }
                if !meta.startupPending || !meta.model.isEmpty {
                    if self.modelName != meta.model { self.modelName = meta.model }
                    if self.rateLimitFallbackFrom != meta.rateLimitFallbackFrom {
                        self.rateLimitFallbackFrom = meta.rateLimitFallbackFrom
                    }
                    if self.team != meta.team {
                        self.team = meta.team
                    }
                }
                if !meta.startupPending || !meta.effort.isEmpty {
                    if self.modelEffort != meta.effort { self.modelEffort = meta.effort }
                }
                if !meta.startupPending || !meta.context.isEmpty {
                    if self.contextUsage != meta.context { self.contextUsage = meta.context }
                }
            }
        workspaceSubscription = composer.$state
            .map(\.workspace)
            .removeDuplicates()
            .filter { !$0.isEmpty }
            .sink { [weak self] workspace in
                MainActor.assumeIsolated {
                    self?.changesStore.setSessionDirectory(workspace)
                    self?.filesStore.updateSessionDirectory(workspace)
                }
            }
        titleSubscription = composer.$state
            .map(\.sessionTitle)
            .removeDuplicates()
            .sink { [weak self] title in
                guard let self else { return }
                self.resolver.oscTitle = title
                self.resolve()
            }
        struct ComposerSignal: Equatable {
            let activity: Activity
            let failureReason: String?
            /// Pre-session board state (`launchingActivity` input); `nil` once a session ID
            /// is bound so steady-state post-session panes do not churn extra refreshes.
            let preSessionRunning: Bool?
            let isTrustPrompt: Bool
        }
        var previousActivity: Activity? = nil
        var previousPreSessionRunning: Bool? = nil
        let core = composer.$state
            .combineLatest(composer.$connection, composer.$pendingApproval)
        let preSessionInputs = composer.$outbox.map { !$0.isEmpty }
            .combineLatest(
                composer.$pendingPromptAfterReset.map { $0 != nil },
                $sessionID.map { $0?.isEmpty ?? true }
            )
            .removeDuplicates { $0 == $1 }
        progressSubscription = core
            .combineLatest(preSessionInputs)
            .map { [weak composer] corePart, preSessionPart -> ComposerSignal in
                let (state, connection, pendingApproval) = corePart
                let (hasOutbox, hasPendingReset, isPreSession) = preSessionPart
                let preSessionRunning: Bool?
                if isPreSession {
                    let isBusy = state.busy || hasOutbox || hasPendingReset
                    switch connection {
                    case .starting, .reconnecting:
                        preSessionRunning = true
                    case .attached:
                        preSessionRunning = isBusy
                    case .needsTrust, .failed:
                        preSessionRunning = false
                    }
                } else {
                    preSessionRunning = nil
                }
                if pendingApproval != nil {
                    return ComposerSignal(
                        activity: .waiting, failureReason: nil,
                        preSessionRunning: preSessionRunning, isTrustPrompt: false)
                }
                if case .needsTrust = connection {
                    return ComposerSignal(
                        activity: .waiting, failureReason: nil,
                        preSessionRunning: preSessionRunning, isTrustPrompt: true)
                }
                if state.hasActiveTurn {
                    return ComposerSignal(
                        activity: .running, failureReason: nil,
                        preSessionRunning: preSessionRunning, isTrustPrompt: false)
                }
                if case .failed(let message) = connection, composer?.stoppedOnRequest != true {
                    let reason = message.isEmpty ? "Session host stopped" : message
                    return ComposerSignal(
                        activity: .failed, failureReason: reason,
                        preSessionRunning: preSessionRunning, isTrustPrompt: false)
                }
                if !state.startupError.isEmpty {
                    return ComposerSignal(
                        activity: .failed, failureReason: "Agent startup failed",
                        preSessionRunning: preSessionRunning, isTrustPrompt: false)
                }
                if state.turnOutcome == "failed" || state.turnOutcome == "interrupted" {
                    let reason = state.failedAuthProvider.isEmpty
                        ? nil
                        : AuthFailurePresentation.title(for: state.failedAuthProvider)
                    return ComposerSignal(
                        activity: .failed, failureReason: reason,
                        preSessionRunning: preSessionRunning, isTrustPrompt: false)
                }
                return ComposerSignal(
                    activity: .idle, failureReason: nil,
                    preSessionRunning: preSessionRunning, isTrustPrompt: false)
            }
            .removeDuplicates()
            .sink { [weak self] signal in
                guard let self else { return }
                let reasonChanged = signal.failureReason != self.liveFailureReason
                if reasonChanged {
                    self.liveFailureReason = signal.failureReason
                }
                let preSessionChanged = previousPreSessionRunning != nil
                    && signal.preSessionRunning != nil
                    && signal.preSessionRunning != previousPreSessionRunning
                // A new failure (or leaving `.failed`, e.g. on Reopen or a new turn) resets
                // manual dismissal, while clearing an auth-specific reason on `/model` while
                // staying `.failed` preserves the dismissal.
                if signal.activity != .failed
                    || previousActivity != .failed
                    || (reasonChanged && signal.failureReason != nil)
                {
                    self.paneErrorDismissed = false
                }
                previousActivity = signal.activity
                previousPreSessionRunning = signal.preSessionRunning
                let activityBefore = self.activity
                self.isWaitingForTrust = signal.isTrustPrompt
                self.resolver.setOSCActivity(signal.activity)
                self.resolve()
                if (reasonChanged || preSessionChanged) && self.activity == activityBefore {
                    self.onActivityChange?()
                }
            }
    }

    /// Keep `isBlank` current until it turns false for good. It starts true for a pane
    /// opened as new, so the first frame already shows it blank.
    private func observeBlank(_ composer: ComposerSession) {
        var inputs = BlankPane.Inputs()
        inputs.openedAsNew = !resuming
        inputs.hasSessionID = sessionID != nil
        isBlank = BlankPane.isBlank(inputs)
        guard isBlank else { return }
        let composerInputs = composer.$hasSentInput
            .combineLatest(composer.$outbox.map { $0.filter(\.marksSent).count }, composer.$state)
        blankSubscription = composerInputs
            .combineLatest($sessionID.map { $0 != nil }, composer.transcript.$hasItems)
            .map { composerPart, hasSessionID, hasItems -> BlankPane.Inputs in
                let (sent, outboxCount, state) = composerPart
                return BlankPane.Inputs(
                    openedAsNew: true,
                    hasSessionID: hasSessionID,
                    hasSentInput: sent,
                    queuedCount: outboxCount + state.queuedPrompts.count,
                    turnRunning: state.hasActiveTurn,
                    transcriptEmpty: !hasItems)
            }
            .removeDuplicates()
            .sink { [weak self] inputs in
                guard let self, self.isBlank else { return }
                guard !BlankPane.isBlank(inputs, wasBlank: true) else { return }
                self.isBlank = false
                self.onBlankEnded?()
                // Sticky: nothing can make it blank again, so stop watching.
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isBlank else { return }
                    self.blankSubscription = nil
                }
            }
    }

    /// Restore blank empty-state tracking after an in-place `/new` conversation reset
    /// (used by Conductor so its empty-state quick actions return on fresh conversations).
    func resetToBlank() {
        blankSubscription = nil
        resuming = false
        sessionID = nil
        observeBlank(composer)
    }

    /// Whether the composer holds unsent text (a pasted image is named in it) or a quote to ask about.
    var hasDraft: Bool {
        !composer.isSubmitting && (!composer.quotes.isEmpty || BlankPane.hasDraft(composer.textView?.string ?? ""))
    }

    /// Explicitly dismiss a failed/interrupted mark on this pane (Clear Error or user submit).
    func dismissFailure() {
        resolver.dismissFailure()
        resolve()
    }

    /// Undo an explicit failure dismissal on this pane (Restore Error).
    func restoreFailure() {
        resolver.restoreFailure()
        resolve()
    }

    /// Publish the title and activity the resolver settles on, and announce a started/finished turn.
    private func resolve() {
        let title = resolver.title
        if title != self.title { self.title = title }
        let activity = resolver.activity
        let isTrustPrompt = isWaitingForTrust && resolver.host?.waitingForUser != true
        guard activity != self.activity
            || (activity == .waiting && !isTrustPrompt && !turnCycle.turnInProgress)
        else { return }
        let transition = turnCycle.advance(to: activity, isTrustPrompt: isTrustPrompt)
        self.activity = activity
        if transition.started {
            hasUnannouncedFailure = false
            paneErrorDismissed = false
            onTurnStarted?()
        }
        if transition.finished {
            hasUnannouncedFailure = activity == .failed
            self.lastResponseDate = Date()
            onTurnFinished?()
        }
        onActivityChange?()
    }

    /// A turn is running or waiting on the user. The host's own startup is not one.
    var isTurnInFlight: Bool { activity == .waiting || (activity == .running && !isStartingUp) }

    private var isStartingUp: Bool { composer.state.startupPending }

    /// Something asked to show a place in the transcript (a search hit, the conversation
    /// tree, an inspector row): show the main stream, or the scroll happens under a worker's.
    func showActivityForReveal() {
        pendingWorkerQuestionSelection = false
        activeAgentsUI.select(ActiveAgents.mainID)
    }

    /// Uncover the main composer before something is put in its draft.
    @MainActor
    func revealComposer() {
        let overview = agentsStore.overview
        if overview.mode == .expanded { overview.toggleExpanded() }
        if overview.hidesComposerWhenDocked { overview.setComposerVisibleWhileDocked(true) }
        if inspectorState.isExpanded { inspectorState.isExpanded = false }
        showActivityForReveal()
    }

    /// Show `agentID`'s stream (e.g. clicking a worker-question cue in the status strip).
    @MainActor
    func showActiveAgent(_ agentID: String) {
        pendingWorkerQuestionSelection = false
        if agentsStore.overview.mode == .docked || agentsStore.overview.mode == .expanded {
            agentsStore.overview.collapse()
        }
        if composer.btwDrawer.isOpen { composer.closeBtw() }
        activeAgentsUI.select(agentID)
        if agentID == ActiveAgents.mainID { composer.focus() }
    }

    /// Main and every worker of this turn, finished or not, as the composer's switcher lists them.
    @MainActor
    var switchableAgents: ActiveAgents {
        ActiveAgents.build(
            agents: agentsStore.agents, currentTurnIndex: agentsStore.currentTurnIndex,
            selection: activeAgentsUI.selectedAgentID, finishedExpanded: true, includeHistoricalSelection: true)
    }

    @MainActor
    func stepAgent(forward: Bool) {
        let agents = switchableAgents
        guard agents.isVisible else { return NSSound.beep() }
        showActiveAgent(agents.adjacentID(forward: forward))
    }

    @MainActor
    var workerActions: InspectorActions {
        InspectorActions(
            prefillWorkerAction: { [weak self] prompt in
                guard let self else { return }
                showActiveAgent(ActiveAgents.mainID)
                // Nested workers are addressed through Main. Never overwrite a selection
                // in its saved draft or submit that draft on the reader's behalf.
                let text = composer.editor.textView
                text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
                composer.insert((text.string.isEmpty ? "" : "\n\n") + prompt)
            },
            manageWorker: { [weak self] action, workerID, message, completion in
                self?.manageWorker(action: action, workerID: workerID, text: message, completion: completion)
            })
    }

    @MainActor
    func submitWorkerDraft(id: String) {
        // A key event can arrive while the editor is being unmounted. Resolve both
        // the destination and the pending question at send time, not at mount.
        guard activeAgentsUI.selectedAgentID == id,
              let agent = agentsStore.agents.first(where: { $0.id == id && $0.isActive }) else { return }
        agentsStore.overview.input(for: id).submit(agent, actions: workerActions)
    }

    /// Opened from a review notification, review sheet, or past PR row: land on the result,
    /// which is the end of the transcript.
    func openForReview() {
        pendingWorkerQuestionSelection = false
        activeAgentsUI.select(ActiveAgents.mainID)
        if let view = transcriptScrollView, view.window != nil {
            view.transcriptDocumentView.scrollToBottomAndPin(byReader: true)
        } else {
            // Not on screen yet: the transcript lands there when it mounts.
            landsAtResultOnMount = true
        }
    }

    /// The next mount of the transcript opens at its end, on the result (`openForReview`).
    private(set) var landsAtResultOnMount = false

    func takeLandsAtResultOnMount() -> Bool {
        defer { landsAtResultOnMount = false }
        return landsAtResultOnMount
    }

    /// Opened from a worker question: select the waiting worker so the reader can answer
    /// inline without opening the Inspector.
    @MainActor
    func openForWorkerQuestion(agentID: String? = nil) {
        flushDeferredInspectorEvents()
        let targetID = agentID ?? firstWaitingWorkerID()
        if let targetID {
            showActiveAgent(targetID)
        } else {
            pendingWorkerQuestionSelection = true
        }
    }

    @MainActor
    private func firstWaitingWorkerID() -> String? {
        agentsStore.agents.first(where: {
            $0.isActive && !($0.pendingQuestion?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        })?.id
    }

    @MainActor
    private func resolvePendingWorkerQuestionSelectionIfNeeded() {
        guard pendingWorkerQuestionSelection else { return }
        if activeAgentsUI.selectedAgentID != nil {
            pendingWorkerQuestionSelection = false
            return
        }
        if let targetID = firstWaitingWorkerID() {
            showActiveAgent(targetID)
        }
    }

    /// Alongside and Peek show the same editor without its overview. Read the mode live
    /// so restoring the conversation can focus it before SwiftUI delivers the change.
    @MainActor
    func setAgentOverviewMounted(_ mounted: Bool) {
        let overview = agentsStore.overview
        composer.mountedOverview = mounted ? overview : nil
        guard mounted else { return }
        if overview.mode == .expanded {
            composer.clearPendingFocus()
            guard let window = composer.textView?.window ?? shownTranscript?.window,
                  ownsFocus(window.firstResponder) else { return }
            window.makeFirstResponder(nil)
        } else if overview.hidesComposerWhenDocked {
            composer.clearPendingFocus()
            guard let textView = composer.textView,
                  let window = textView.window,
                  let responder = window.firstResponder as? NSView,
                  responder === textView || responder.isDescendant(of: textView)
            else { return }
            window.makeFirstResponder(nil)
        }
    }

    /// Give the keyboard to whatever takes this pane's typing: the selected worker's
    /// editor or the composer. Skips focusing while the Inspector covers the conversation
    /// full-width so async focus restorations cannot re-focus the hidden composer underneath.
    func focusInput() {
        let coveredByExpandedInspector = MainActor.assumeIsolated {
            inspectorState.isOpen && inspectorState.isExpanded && !composer.btwDrawer.isOpen
        }
        guard !coveredByExpandedInspector else { return }
        if activeAgentsUI.selectedAgentID != nil, let workerEditor, let window = workerEditor.window {
            window.makeFirstResponder(workerEditor)
        } else {
            composer.focus()
        }
    }

    /// Whether `view` is (inside) one of the views that take this pane's typing.
    func ownsInput(_ view: NSView) -> Bool {
        if let workerEditor, view === workerEditor || view.isDescendant(of: workerEditor) { return true }
        if composer.questionCover.owns(view) { return true }
        guard let text = composer.textView else { return false }
        return view === text || view.isDescendant(of: text)
    }

    /// Whether `editor` is this session's main, sub-agent or `/btw` one.
    func ownsEditor(_ editor: ComposerTextView) -> Bool {
        editor === composer.textView || editor === workerEditor || editor === composer.btwInput.textView
    }

    /// True when `responder` belongs to this pane's input, terminal surface, or live transcript.
    func ownsFocus(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        if ownsInput(view) { return true }
        if let scroll = transcriptScrollView,
           view === scroll || view.isDescendant(of: scroll)
        {
            return true
        }
        return false
    }

    /// Worktree directory name when this pane runs in a worktree under `projectPath`.
    var worktreeName: String? {
        let dir = Paths.normalize(directory)
        return dir != projectPath ? (dir as NSString).lastPathComponent : nil
    }

    func clearLastResponseDate() {
        lastResponseDate = nil
        hasUnannouncedFailure = false
    }
    func resetSessionStartedAt() { sessionStartedAt = Date() }

    /// The saved label to fall back on while the terminal has no title yet.
    func savedLabel(saved: SessionInfo?) -> String? {
        saved?.label ?? openedLabel
    }

    /// Timestamp of the last completed response for this pane (nil for brand-new 0-turn panes).
    func lastResponseDate(saved: SessionInfo?) -> Date? {
        let savedDate = (saved?.turns ?? 0) > 0 ? saved?.updatedDate : nil
        // No session yet means no assistant turn has run (e.g. a `!command` at a fresh prompt).
        let live = sessionID == nil ? nil : lastResponseDate
        switch (live, savedDate) {
        case (let live?, let disk?): return max(live, disk)
        case (let live?, nil): return live
        case (nil, let disk?): return disk
        case (nil, nil): return nil
        }
    }

    /// Sort key for ordering open panes by session creation time (falls back to `sessionStartedAt` for brand-new panes).
    static func sortDate(saved: SessionInfo?, createdAt: Date) -> Date {
        saved?.createdDate ?? createdAt
    }

    func sortDate(saved: SessionInfo?) -> Date {
        Self.sortDate(saved: saved, createdAt: sessionStartedAt)
    }

}

/// A detached session currently held by a live `pcode.host` process.
struct HostedSession: Identifiable, Equatable {
    let info: SessionInfo
    let host: HostStatus

    var id: String { info.id }

    var title: String {
        SidebarRowFacts.displayTitle(paneTitle: host.title, savedLabel: info.label)
    }

    var updatedDate: Date? {
        host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : info.updatedDate
    }

    var activity: SessionPane.Activity {
        if host.waitingForUser { return .waiting }
        if host.isWorking { return .running }
        if host.isFailedOutcome { return .failed }
        return .idle
    }
}

/// What a pane has going that stopping its pcode would lose, from its native
/// composer or its terminal's status strip (`pcode;composer;...`).
struct PaneWork: Equatable {
    var busy = false
    var starting = false
    var draft = false
    var queued = 0
    var jobs = 0
    var asidesRunning = 0
    var asidesReady = 0

    var isQuiet: Bool {
        !busy && !starting && !draft && queued == 0 && jobs == 0 && asidesRunning == 0 && asidesReady == 0
    }

    init(
        busy: Bool = false, starting: Bool = false, draft: Bool = false, queued: Int = 0,
        jobs: Int = 0, asidesRunning: Int = 0, asidesReady: Int = 0
    ) {
        self.busy = busy
        self.starting = starting
        self.draft = draft
        self.queued = queued
        self.jobs = jobs
        self.asidesRunning = asidesRunning
        self.asidesReady = asidesReady
    }
}
