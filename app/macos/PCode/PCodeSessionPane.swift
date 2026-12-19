import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// One session shown in the workspace: pcode's terminal and its optional bottom shell.
final class PCodeSessionPane: ObservableObject, Identifiable {
    let id = UUID()
    /// The terminal running pcode's editor-only client, or nil in a native-composer pane.
    ///
    /// Native-composer panes (`native_composer`, step 3b) run no terminal for the session:
    /// the host is spawned headless and `composer` talks to it over its socket. Rather than
    /// keep a hidden terminal so every caller still has a surface, the surface is optional
    /// and the few things that need "the input" go through `focusInput()` and `composer`.
    /// The bottom shell split stays a Ghostty surface either way.
    let surface: Ghostty.SurfaceView?
    /// The native composer's connection to the session host, when this pane has one.
    let composer: PCodeComposerSession?
    /// The most recently mounted transcript of a native pane (a terminal pane's is on its
    /// surface, `pcodeTranscriptScrollView`), so a live peek scrolls this pane's.
    weak var transcriptScrollView: PCodeTranscriptScrollView? {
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
            MainActor.assumeIsolated {
                let document = scrollView.transcriptDocumentView
                publish(document.showThinking)
                document.onShowThinkingChange = publish
            }
        }
    }
    /// The native transcript's thinking visibility, published for the composer's toggle.
    @Published private(set) var showsThinking = PCodeThinkingVisibility.loadDefaultFromPreferences()
    /// The transcript this pane has on screen, native or beside a terminal editor.
    var shownTranscript: PCodeTranscriptScrollView? {
        transcriptScrollView ?? surface?.pcodeTranscriptScrollView
    }
    let directory: String

    /// This pane's slice of the GUI Sandbox (`PCodeGUISandbox`); one per pane, so a
    /// relaunched pane starts with a clean allowlist.
    var guiSandboxKey: String { id.uuidString }

    /// The pane is going away: stop answering its host's browser and GUI requests, and
    /// quit (or rescue) the apps it launched on the GUI Sandbox.
    func detachAgentHandlers() {
        composer?.onBrowserAction = nil
        composer?.onGUIAction = nil
        let key = guiSandboxKey
        MainActor.assumeIsolated { PCodeGUISandbox.shared.endSession(key) }
    }

    /// The project folder this pane is grouped under (main checkout for worktrees).
    let projectPath: String
    /// Whether this pane was opened to resume an existing saved session.
    private(set) var resuming: Bool
    /// A new native session nothing has been sent from yet (`PCodeBlankPane`): it shows
    /// the empty-pane block and is listed as a draft. Once false, it stays false.
    /// Always false in a terminal pane.
    @Published private(set) var isBlank = false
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
    /// Automatic host relaunch attempts already made for this pane without a successful connect.
    var hostRelaunchAttempts = 0
    /// Whether the previous automatic recovery check saw `.lock` held without a host entry
    /// (requiring two consecutive sightings avoids misclassifying a host's own startup/shutdown).
    var sawOpenElsewhere = false
    /// When this pane was last on screen (shown or peeked); hibernation counts from here.
    var lastShownAt = Date()
    /// A `release` request for hibernating this pane is in flight.
    var hibernating = false

    /// What stopping this pane's pcode would lose; nil when it can't tell.
    var work: PCodePaneWork? {
        if let composer {
            guard case .attached = composer.connection else { return nil }
            let state = composer.state
            return PCodePaneWork(
                // Starting with nothing sent loses nothing, as the strip shows.
                busy: state.busy, starting: state.startupPending && state.busy,
                draft: !(composer.textView?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                queued: state.queuedPrompts.count + composer.outbox.count, jobs: state.jobCount,
                asidesRunning: state.asidesRunning, asidesReady: state.asidesReady)
        }
        return PCodePaneWork(status: surface?.pcodeDock.composerStatus)
    }
    /// True once pcode has painted its ready UI (dock ready, or fallback timeout).
    @Published private(set) var isReady = false
    /// The bottom shell's tabs, in order. Only `shell` (the active one) is mounted.
    @Published private(set) var shells: [Ghostty.SurfaceView] = []
    @Published private(set) var activeShellIndex = 0
    /// The active shell tab.
    var shell: Ghostty.SurfaceView? {
        shells.indices.contains(activeShellIndex) ? shells[activeShellIndex] : nil
    }
    @Published var shellVisible = false
    /// The session's title, for the sidebar: its host's while one holds the session,
    /// else the terminal's (`PCodePaneStateResolver`). Copied out so the sidebar does
    /// not observe the whole surface, which publishes on every resize and focus change.
    @Published private(set) var title = ""
    /// Active model (`provider:name`), effort, and context usage (`used/limit`)
    /// streamed from the session host for the native window titlebar.
    @Published private(set) var modelName = ""
    @Published private(set) var rateLimitFallbackFrom = ""
    @Published private(set) var team: PCodeModelTeamInfo? = nil
    @Published private(set) var modelEffort = ""
    @Published private(set) var contextUsage = ""
    /// What the session started with (instruction files, skills, MCP servers, sandbox,
    /// branch), as its host last reported it (`session_context`).
    @Published var sessionContext = PCodeSessionContext()
    /// The session host's entry while one holds this pane's session.
    @Published private(set) var hostStatus: PCodeHostStatus?
    private var resolver = PCodePaneStateResolver()
    private var turnCycle = PCodePaneStateResolver.TurnCycle()
    private var isWaitingForTrust = false
    static let surfaceKeyPressed = Notification.Name("PCodeSessionPaneSurfaceKeyPressed")

    private var titleSubscription: AnyCancellable?
    private var metadataSubscription: AnyCancellable?
    private var hostSubscription: AnyCancellable?
    private var dockReadySubscription: AnyCancellable?
    private var inputSubscription: AnyCancellable?
    private var progressSubscription: AnyCancellable?
    private var browserPauseSubscription: AnyCancellable?
    private var inspectorOpenSubscription: AnyCancellable?
    private var lastBrowserPaused = false
    private var readyFallbackWork: DispatchWorkItem?
    private var readySafetyWork: DispatchWorkItem?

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
    /// Where the transcript draws its "New" divider while this pane is shown: what the
    /// user had seen of the session when they selected it with a response unread. Nil
    /// otherwise, and cleared when the pane is left.
    var newDividerPosition: PCodeNewDivider.Position?
    /// The viewport before background output moved the tail, including when pinned.
    var previousReadingPosition: PCodeTranscriptPosition?
    /// When this pane was opened; used by `reconcilePanes` for its startup grace period.
    let createdAt: Date = Date()
    /// Fallback sort key before a saved session's creation time is loaded; refreshed on `/new`.
    private(set) var sessionStartedAt: Date = Date()
    /// When the most recent turn finished in this pane during this app session.
    @Published private(set) var lastResponseDate: Date?
    /// An observed turn failure stays here unless the notification watcher takes it.
    /// A focused session doesn't get an alert, but still needs an Inbox entry.
    var hasUnannouncedFailure = false
    /// Per-session right-hand Inspector state and live stores.
    let inspectorState: PCodeInspectorState
    let changesStore: PCodeSessionChangesStore
    let filesStore: PCodeInspectorFilesStore
    let agentsStore: PCodeInspectorAgentsStore
    let commandsStore: PCodeInspectorCommandsStore
    let treeStore: PCodeConversationTreeStore
    /// Which of the session's two views is showing (`dev/session-display.md`). Its own
    /// object so the pane's many other publishes do not re-render the views that read it.
    let viewMode = PCodeSessionViewModeState()
    let resultsUI = PCodeSessionResultsUIState()
    /// Whose stream Activity shows (Main or one worker) and whether finished workers are listed.
    let activeAgentsUI = PCodeActiveAgentsUIState()
    private var viewModeSubscriptions: Set<AnyCancellable> = []
    /// A main turn began, so the next unpaired turn end is its end (`noteTurnEventForViewMode`).
    private var viewModeTurnOpen = false
    private var viewModeSideTurnOpen = false
    @Published var browserPreviewID: UUID?
    let browserStore: PCodeInspectorBrowserStore
    /// `PCODE_DEBUG_ACTIVITY_FILE`'s poller (`startDebugActivityFeed`).
    var debugActivityTimer: Timer?
    /// The history the stores above were last rebuilt from (`applyInspectorEvent`).
    var inspectorHistory = PCodeInspectorHistoryWatermark()
    /// Events deferred for `filesStore`, `agentsStore`, and `commandsStore` while the Inspector
    /// is closed (non-nil only after a `.history` arrived while closed). Each entry preserves its
    /// arrival time so live elapsed timers stay accurate if flushed mid-run. Flushed on Inspector
    /// open, item inspection, or live background-job activity.
    private var pendingDeferredInspectorEvents: [(event: PCodeHostEvent, receivedAt: Date)]?
    /// Fires when `.history` is buffered while the Inspector is closed, so a mounted Results
    /// view flushes late history/reconnect replays without triggering `pane.objectWillChange`
    /// on every deferred tool or command event.
    let deferredInspectorEventsBuffered = PassthroughSubject<Void, Never>()
    /// Set when `openForWorkerQuestion()` fires before a woken session's agents arrive.
    private var pendingWorkerQuestionSelection = false
    /// Whether `filesStore`, `agentsStore`, and `commandsStore` have a deferred history waiting.
    var hasDeferredInspectorEvents: Bool { pendingDeferredInspectorEvents != nil }
    private static let maxDeferredInspectorLiveEvents = 2_000
    /// Wired by `PCodeLiveTranscriptPane` so the conversation tree can scroll the active transcript
    /// to a turn. False when the transcript has no such turn (yet).
    var onScrollToTurn: ((String) -> Bool)?
    var navigationPosition: (() -> PCodeTranscriptPosition?)?
    var onRestoreNavigationPosition: ((PCodeTranscriptPosition) -> Bool)?
    /// Wired by `PCodeLiveTranscriptPane` so the Activity tab can reveal and highlight a tool call
    /// (auto-expanding its collapsed tool group if needed).
    var onRevealTranscriptItem: ((String) -> Bool)?
    /// Mount and history can arrive in either order. Keep the offset through both.
    private var pendingPosition: (position: PCodeTranscriptPosition, until: Date)?
    /// How long a pending reveal waits for history: past that, a later redraw (a relaunch,
    /// a reconnect) must not jump to an old search hit, nor must a turn this pane never
    /// shows (another branch).
    static let revealTurnPatience: TimeInterval = 10

    /// A search hit is a request to read the transcript. Keep side-by-side tools and
    /// worker drafts, but move anything covering the answer out of its way first.
    @MainActor
    func uncoverSearchResult(width: CGFloat) {
        if agentsStore.overview.mode == .expanded { agentsStore.overview.toggleExpanded() }
        if composer?.btwDrawer.isOpen == true, PCodeBtwSideChatLayout.shouldUseOverlay(totalWidth: width) {
            composer?.closeBtw()
        }
        guard inspectorState.isOpen else { return }
        if PCodeInspectorState.shouldUseOverlay(containerWidth: width) {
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

    func restoreNavigationPosition(_ position: PCodeTranscriptPosition) {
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
    func applyInspectorEvent(_ event: PCodeHostEvent) {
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
        noteSessionEditsIfAny()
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
        noteTurnEventForViewMode(event)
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
        PCodeHostControlRPC.manageWorker(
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

    @MainActor
    private func noteSessionEditsIfAny() {
        if inspectorState.fileListIsAutomatic, !changesStore.sessionFiles.isEmpty {
            inspectorState.sessionEditsBegan(hasOpenFile: filesStore.activeBuffer != nil)
        }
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
        // `sessionFiles` was stale during the batch.
        noteSessionEditsIfAny()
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
    private func applyOrDeferClosedInspectorEvent(_ event: PCodeHostEvent) {
        let now = Date()
        switch event {
        case .history(let events):
            // Applying `.history` resets `commandsStore`, including any post-turn failed job pill.
            commandsStore.clearPostTurnFailedJobs()
            // Activity's agents strip shows an in-progress turn's sub-agents with the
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
            if Self.requiresImmediateInspectorUpdate(event) {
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

    /// Whether `events` ends inside an open main turn that delegated to a sub-agent, or has
    /// active/waiting worker status events after the last turn ended (a background worker
    /// still running past turn end). Settled histories stay deferred while the Inspector is
    /// shut; active turns/workers need `agentsStore` hydrated now so Activity's agents strip
    /// and waiting-worker badge appear right after a relaunch.
    static func latestOpenTurnHasSubAgents(_ events: [PCodeHostEvent]) -> Bool {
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
                 .toolSummary(_, _, let name, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                if mainOpen && !sideOpen && PCodeToolGrouper.isDelegateTool(name) {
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
    private static func requiresImmediateInspectorUpdate(_ event: PCodeHostEvent) -> Bool {
        switch event {
        case .workerStatus:
            return true
        case .toolStarted(let callID, _, let name, _, _, _, _, _, _, _, let isBackgroundJob, _, _, _):
            return isBackgroundJob || PCodeToolGrouper.isDelegateTool(name)
                || PCodeInspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
        case .toolSummary(
            callID: let callID, parentCallID: let parentCallID, name: let name,
            detail: _, command: _, failed: let failed, elapsedSeconds: _, error: _,
            result: let result, isBackgroundJob: let isBackgroundJob, exitCode: _,
            isJobFinished: let isJobFinished, toolKind: _, mcpServer: _, mcpTool: _,
            outcome: _, purpose: _
        ):
            if isBackgroundJob
                || isJobFinished
                || PCodeInspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
            {
                return true
            }
            return parentCallID.isEmpty
                && !failed
                && !callID.isEmpty
                && PCodeInspectorCommandsStore.runningJobID(in: result) != nil
        case .commandOutput(let callID, _, _):
            return callID.hasPrefix(PCodeInspectorCommandsStore.watchedJobPrefix)
        default:
            return false
        }
    }

    /// Whether `filesStore`, `agentsStore`, or `commandsStore` consumes `event`; streaming
    /// text/thinking deltas and UI-only events are skipped so the deferred buffer stays small.
    private static func affectsDeferredInspectorStores(_ event: PCodeHostEvent) -> Bool {
        switch event {
        case .textDelta, .thinkingDelta, .message, .thinking, .editPreview,
             .warning, .error, .thinkingMode, .sessionMetadata, .sessionContext, .sessionState:
            return false
        default:
            return true
        }
    }

    @MainActor
    func showAgentOverview(in workspace: PCodeWorkspace? = nil, callID: String? = nil) {
        workspace?.prepareForAgentOverview(self)
        flushDeferredInspectorEvents()
        if composer?.btwDrawer.isOpen == true { composer?.closeBtw() }
        if inspectorState.isExpanded || inspectorState.activeTab == .activity || agentsStore.overview.inspectorOverlays {
            inspectorState.close()
        }
        agentsStore.overview.open(callID: callID)
    }

    @MainActor
    func openFileInInspector(path: String, line: Int? = nil, endLine: Int? = nil) {
        filesStore.willNavigate?(.source(path, line: line, endLine: endLine))
        if let workspace = PCodeWorkspaceController.existing?.workspace.presentation(for: self),
           workspace.selectedPane === self
        {
            workspace.dismissDockedConductorIfNeeded()
        }
        flushDeferredInspectorEvents()
        filesStore.ensureTreeAndIndexLoaded()
        _ = filesStore.openFile(path: path, line: line, endLine: endLine)
        inspectorState.openSource()
    }

    /// Opens a web link clicked in this session in a new tab of this session, when
    /// Settings › Browser › Open Links In is Pcode Browser. The tab gets the profile this
    /// session's project uses, so it shares that profile's sign-ins, and shows up where
    /// `disposition` (nil: the Session links setting) and the layout say
    /// (`PCodeWorkspace.openSessionLink`). Returns false (caller uses the system opener) for
    /// non-web URLs or when the setting is Default Browser.
    /// Only a workspace session pane qualifies: the Conductor shares this transcript but
    /// isn't in `panes` and shows no inspector, so selecting it would empty the window.
    /// `checkSetting: false` is for a caller that already checked it.
    @MainActor
    @discardableResult
    func openWebLink(_ url: URL, checkSetting: Bool = true, disposition: PCodeLinkDisposition? = nil) -> Bool {
        guard !checkSetting || PCodeBrowserSettingsStore.shared.opensWebLinksInPcode,
              let workspace = PCodeWorkspaceController.existing?.workspace
        else { return false }
        let owner = workspace.presentation(for: self)
        if owner !== workspace { PCodeWorkspaceController.focus(owner) }
        return owner.openSessionLink(url, from: self, disposition: disposition)
    }

    convenience init(
        surface: Ghostty.SurfaceView,
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        forkedFrom: String? = nil
    ) {
        self.init(
            surface: surface, composer: nil, directory: directory, projectPath: projectPath,
            sessionID: sessionID, forkedFrom: forkedFrom)
    }

    convenience init(
        composer: PCodeComposerSession,
        directory: String,
        projectPath: String? = nil,
        sessionID: String?,
        restoringHost: Bool = false,
        forkedFrom: String? = nil
    ) {
        self.init(
            surface: nil, composer: composer, directory: directory,
            projectPath: projectPath, sessionID: sessionID, restoringHost: restoringHost,
            forkedFrom: forkedFrom)
    }

    private init(
        surface: Ghostty.SurfaceView?,
        composer: PCodeComposerSession?,
        directory: String,
        projectPath: String?,
        sessionID: String?,
        restoringHost: Bool = false,
        forkedFrom: String? = nil
    ) {
        self.surface = surface
        self.composer = composer
        surface?.pcodeIsSessionPane = true
        self.directory = directory
        self.projectPath = PCodeWorkspace.normalizePath(projectPath ?? directory)
        self.resuming = sessionID != nil || restoringHost || forkedFrom != nil
        self.sessionID = sessionID
        self.forkedFrom = forkedFrom.flatMap { $0.isEmpty ? nil : $0 }
        let browserProject = self.projectPath
        let inspectorBundle = MainActor.assumeIsolated {
            // One sequencer between the two, so the Activity tab can order them together.
            let activitySequencer = PCodeActivitySequencer()
            return (
                PCodeInspectorState(),
                PCodeSessionChangesStore(sessionDirectory: directory),
                PCodeInspectorFilesStore(sessionDirectory: directory),
                PCodeInspectorAgentsStore(sequencer: activitySequencer),
                PCodeInspectorCommandsStore(sequencer: activitySequencer),
                PCodeConversationTreeStore(sessionID: sessionID),
                PCodeInspectorBrowserStore(projectPath: browserProject, requiresTabConsent: true)
            )
        }
        self.inspectorState = inspectorBundle.0
        if !resuming {
            // Nothing to list under Session yet: start on the workspace tree.
            MainActor.assumeIsolated { inspectorBundle.0.beginAutomaticFileList() }
        }
        self.changesStore = inspectorBundle.1
        self.filesStore = inspectorBundle.2
        self.agentsStore = inspectorBundle.3
        self.commandsStore = inspectorBundle.4
        self.treeStore = inspectorBundle.5
        self.browserStore = inspectorBundle.6
        hostSubscription = $sessionID
            .combineLatest(PCodeHostWatcher.shared.$statuses)
            .map { sessionID, statuses in sessionID.flatMap { statuses[$0] } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                self.hostStatus = status
                if let hostID = status?.hostID { self.lastHostID = hostID }
                if self.forkedFrom == nil, let parent = status?.forkedFrom {
                    self.forkedFrom = parent
                }
                self.resolver.setHost(status)
                self.resolve()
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
        lastBrowserPaused = MainActor.assumeIsolated { self.browserStore.hasAnyTabPaused }
        if let composer {
            // A follow-up sent mid-turn starts no new turn, so the turn cycle alone misses it.
            composer.userSubmits
                .filter { $0 }
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.viewMode.promptSubmitted(sessionID: self.sessionID)
                }
                .store(in: &viewModeSubscriptions)
            // A session selected before its journal loaded gets its default once it has.
            MainActor.assumeIsolated { self.treeStore.$tree }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] tree in
                    guard let self, self.viewMode.awaitsHistory else { return }
                    self.viewMode.historyChanged(
                        sessionID: self.sessionID, running: self.isTurnInFlight,
                        hasAnswer: PCodeSessionResults.hasAnswer(in: tree))
                }
                .store(in: &viewModeSubscriptions)
        }
        browserPauseSubscription = browserStore.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let paused = MainActor.assumeIsolated { self.browserStore.hasAnyTabPaused }
                guard paused != self.lastBrowserPaused else { return }
                self.lastBrowserPaused = paused
                self.onActivityChange?()
            }
        if let composer {
            composer.onBrowserAction = { [weak self] action, params, completion in
                Task { @MainActor in
                    guard let self else {
                        completion(["ok": false, "error": "Session closed"])
                        return
                    }
                    if action != "open" && action != "cancel_handoff",
                       self.composer?.state.browserPaneEnabled != true
                    {
                        completion(["ok": false, "error": "Side-pane browser control is off."])
                        return
                    }
                    let background = ["new_tab", "switch_tab"].contains(action) && params["background"] as? Bool == true
                    if !background && ["open", "navigate", "request_human", "screenshot", "resize_viewport", "upload", "new_tab", "switch_tab"].contains(action) {
                        self.browserPreviewID = nil
                        self.inspectorState.openBrowser()
                    }
                    let result = await self.browserStore.performRPCAction(action, params: params)
                    completion(result)
                }
            }
            composer.onGUIAction = { [weak self, weak composer] action, params, completion in
                Task { @MainActor in
                    guard let self, let composer else {
                        completion(["ok": false, "code": "no_app", "error": "Session closed"])
                        return
                    }
                    let sandbox = PCodeGUISandbox.shared.session(self.guiSandboxKey, directory: self.directory)
                    sandbox.requestActivation = { [weak composer] decide in
                        // Never replace another prompt (a tool confirm): no answer, ask again later.
                        guard let composer, composer.pendingApproval == nil else { return decide(nil) }
                        composer.pendingApproval = PCodePendingApproval(
                            title: "Let the agent use the GUI Sandbox?",
                            message: "It can launch apps on Pcode's hidden virtual display and click, type and take screenshots in the apps it launches. It can't see or touch anything else.",
                            detail: "Settings > Agents > GUI Sandbox turns this off.",
                            allowLabel: "Allow for This Session", denyLabel: "Don't Allow"
                        ) { choice in
                            switch choice {
                            case .accept: decide(true)
                            case .decline: decide(false)
                            case .cancel: decide(nil)  // Dismissed or replaced, not refused.
                            }
                        }
                    }
                    completion(await PCodeGUISandbox.shared.perform(action, params: params, session: sandbox))
                }
            }
            observeComposer(composer)
        } else if let surface {
            observeSurface(surface)
        }
    }

    /// A native pane: title and activity come from the composer's host state, connection,
    /// and approval/trust prompts; it is ready at once, since its composer takes typing
    /// from the first frame.
    private func observeComposer(_ composer: PCodeComposerSession) {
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
            let team: PCodeModelTeamInfo?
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
            .map { corePart, preSessionPart -> ComposerSignal in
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
                if case .failed(let message) = connection {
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
                        : PCodeAuthFailurePresentation.title(for: state.failedAuthProvider)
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
    private func observeBlank(_ composer: PCodeComposerSession) {
        var inputs = PCodeBlankPane.Inputs()
        inputs.openedAsNew = !resuming
        inputs.hasSessionID = sessionID != nil
        isBlank = PCodeBlankPane.isBlank(inputs)
        guard isBlank else { return }
        let composerInputs = composer.$hasSentInput
            .combineLatest(composer.$outbox.map { $0.filter(\.marksSent).count }, composer.$state)
        blankSubscription = composerInputs
            .combineLatest($sessionID.map { $0 != nil }, composer.transcript.$hasItems)
            .map { composerPart, hasSessionID, hasItems -> PCodeBlankPane.Inputs in
                let (sent, outboxCount, state) = composerPart
                return PCodeBlankPane.Inputs(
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
                guard !PCodeBlankPane.isBlank(inputs, wasBlank: true) else { return }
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
        guard let composer else { return }
        blankSubscription = nil
        resuming = false
        sessionID = nil
        observeBlank(composer)
    }

    /// Whether the composer holds unsent text (a pasted image is named in it).
    var hasDraft: Bool {
        !(composer?.isSubmitting ?? false) && PCodeBlankPane.hasDraft(composer?.textView?.string ?? "")
    }

    private func observeSurface(_ surface: Ghostty.SurfaceView) {
        titleSubscription = surface.$title.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] title in
                guard let self else { return }
                self.resolver.oscTitle = title
                self.resolve()
            }
        progressSubscription = surface.$progressReport
            .map { report -> Activity in
                switch report?.state {
                case .set?, .indeterminate?, .pause?: return .running
                case .error?: return .failed
                default: return .idle
                }
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] activity in
                guard let self else { return }
                self.resolver.setOSCActivity(activity)
                self.resolve()
            }
        dockReadySubscription = surface.pcodeDock.$ready
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.markReady(via: "dock") }
        // pcode asks the user something before its editor starts: show it now.
        inputSubscription = surface.pcodeDock.$needsInput
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.markReady(via: "input") }

        // Safety escape hatch: if pcode errors out or never enables the dock,
        // drop the boot overlay so the terminal output is always visible.
        let safety = DispatchWorkItem { [weak self] in self?.markReady(via: "safety timeout") }
        readySafetyWork = safety
        // A resumed pane shows its transcript meanwhile, and pcode reports a trust
        // prompt or held startup error itself (`startup-input`), so it waits longer
        // before giving up on a slow start and showing the bare terminal.
        let patience: TimeInterval = surface.pcodeDock.bootCovered ? 15 : 4.5
        DispatchQueue.main.asyncAfter(deadline: .now() + patience, execute: safety)
    }

    deinit {
        readyFallbackWork?.cancel()
        readySafetyWork?.cancel()
        let browser = browserStore
        Task { @MainActor in
            browser.teardown()
        }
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

    /// A turn is running or waiting on the user, as the Results view and its defaults see it.
    /// The host's own startup is not one.
    var isTurnInFlight: Bool { activity == .waiting || (activity == .running && !isStartingUp) }

    private var isStartingUp: Bool { composer?.state.startupPending == true }

    /// The session was selected: apply the view mode's default, or the reader's saved choice.
    func noteOpenedForViewMode(onlyIfNew: Bool = false) {
        guard composer != nil else { return }
        let hasAnswer = MainActor.assumeIsolated { PCodeSessionResults.hasAnswer(in: treeStore.tree) }
        // A turn the history showed still open counts before `activity` catches up.
        let running = isTurnInFlight || viewModeTurnOpen
        if onlyIfNew {
            viewMode.openIfNeeded(sessionID: sessionID, running: running, hasAnswer: hasAnswer)
        } else {
            viewMode.opened(sessionID: sessionID, running: running, hasAnswer: hasAnswer)
        }
    }

    /// Feed `viewMode` the session's own model turns, from the host's turn events rather
    /// than `activity`: that also reads as running for a `!command`, a slash command or a
    /// host starting up, none of which is a turn with an answer to switch views for.
    /// Call after the tree store has applied `event`.
    @MainActor
    private func noteTurnEventForViewMode(_ event: PCodeHostEvent) {
        guard composer != nil else { return }
        switch event {
        case .history(let events):
            // Attached mid-turn: the turn's start is in the history, its end will come live.
            var mainOpen = false
            var sideOpen = false
            for item in events {
                switch item {
                case .turnStarted(_, let isSide, _, _, _):
                    if isSide { sideOpen = true } else { mainOpen = true }
                case .turnEnded:
                    if sideOpen { sideOpen = false } else { mainOpen = false }
                default:
                    break
                }
            }
            viewModeTurnOpen = mainOpen
            viewModeSideTurnOpen = sideOpen
            if mainOpen { viewMode.attachedMidTurn(sessionID: sessionID) }
        case .turnStarted(_, let isSide, _, _, _):
            if isSide {
                viewModeSideTurnOpen = true
            } else {
                viewModeTurnOpen = true
                viewMode.turnStarted(sessionID: sessionID)
            }
        case .turnEnded(let status, _):
            // As the transcript pairs them: an open side turn ends first.
            if viewModeSideTurnOpen {
                viewModeSideTurnOpen = false
                return
            }
            guard viewModeTurnOpen else { return }
            viewModeTurnOpen = false
            // Scrolled up means reading earlier activity; anything else (pinned, or the
            // window was away) leaves the reader at the live end.
            let scrolledUp = transcriptScrollView?.transcriptDocumentView.stickyBottom.mode == .userScrolledUp
            let before = viewMode.mode
            viewMode.turnEnded(
                sessionID: sessionID, followingLive: !scrolledUp,
                hasAnswer: PCodeSessionResults.latestTurnHasAnswer(in: treeStore.tree),
                failed: status != .complete)
            // A new answer is read from its start, not from where the last one was left.
            if before != .results || status == .complete { resultsUI.scrollY = 0 }
        case .conversationReset:
            viewModeTurnOpen = false
            viewModeSideTurnOpen = false
            pendingWorkerQuestionSelection = false
            resultsUI.scrollY = 0
        default:
            break
        }
    }

    /// Something asked to show a place in the transcript (a search hit, the conversation
    /// tree, an inspector row): bring Activity forward, or the scroll happens out of sight.
    func showActivityForReveal() {
        guard composer != nil else { return }
        pendingWorkerQuestionSelection = false
        activeAgentsUI.select(PCodeActiveAgents.mainID)
        viewMode.reveal(.activity)
    }

    /// Bring Activity forward with `agentID`'s stream selected (e.g. clicking a worker-question
    /// cue in the status strip).
    func showActiveAgent(_ agentID: String) {
        guard composer != nil else { return }
        pendingWorkerQuestionSelection = false
        activeAgentsUI.select(agentID)
        viewMode.reveal(.activity)
    }

    /// Opened from a review notification, review sheet, or past PR row: land on Results.
    func openForReview() {
        guard composer != nil else { return }
        pendingWorkerQuestionSelection = false
        viewMode.openForReview()
    }

    /// Opened from a worker question (Results "Needs you" or a notification): switch to Activity
    /// with the waiting worker selected so the reader can answer inline without opening Inspector.
    @MainActor
    func openForWorkerQuestion(agentID: String? = nil) {
        guard composer != nil else { return }
        flushDeferredInspectorEvents()
        let targetID = agentID ?? firstWaitingWorkerID()
        if let targetID {
            pendingWorkerQuestionSelection = false
            activeAgentsUI.select(targetID)
        } else {
            pendingWorkerQuestionSelection = true
        }
        viewMode.openForWorkerQuestion()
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
            pendingWorkerQuestionSelection = false
            activeAgentsUI.select(targetID)
        }
    }

    /// Dismiss the startup overlay once pcode is live.
    func markReady(via reason: String = "direct") {
        guard !isReady else { return }
        PCodeStartupTrace.paneReady(via: reason)
        readyFallbackWork?.cancel()
        readyFallbackWork = nil
        readySafetyWork?.cancel()
        readySafetyWork = nil
        isReady = true
        if let surface, surface.pcodeDock.bootCovered { surface.pcodeDock.bootCovered = false }
    }

    /// Called when pcode reports its session or host ID: if `pcode;ready` hasn't
    /// arrived shortly after, dismiss the boot overlay anyway.
    func noteSessionReported() {
        // A resumed pane already shows its transcript under a compact boot card:
        // dropping that early would swap in the full-pane terminal for a moment
        // before the dock card. It waits for the dock (or the safety timeout).
        guard !isReady, readyFallbackWork == nil, let surface, !surface.pcodeDock.bootCovered else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.markReady(via: "session fallback")
        }
        readyFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    /// Every terminal this pane owns: pcode's editor and the bottom shell's tabs.
    var surfaces: [Ghostty.SurfaceView] {
        [surface].compactMap { $0 } + shells
    }

    /// The surface keys should go to: pcode's editor terminal (none in a native pane).
    var keyboardSurface: Ghostty.SurfaceView? {
        surface
    }

    /// Alongside and Peek show the same editor without its overview. Read the mode live
    /// so restoring the conversation can focus it before SwiftUI delivers the change.
    @MainActor
    func setAgentOverviewMounted(_ mounted: Bool) {
        let overview = agentsStore.overview
        composer?.mountedOverview = mounted ? overview : nil
        guard mounted else { return }
        if overview.mode == .expanded {
            composer?.clearPendingFocus()
            guard let window = composer?.textView?.window ?? shownTranscript?.window,
                  ownsFocus(window.firstResponder) else { return }
            window.makeFirstResponder(nil)
        } else if overview.hidesComposerWhenDocked {
            composer?.clearPendingFocus()
            guard let textView = composer?.textView,
                  let window = textView.window,
                  let responder = window.firstResponder as? NSView,
                  responder === textView || responder.isDescendant(of: textView)
            else { return }
            window.makeFirstResponder(nil)
        }
    }

    /// Give the keyboard to whatever takes this pane's typing: the editor terminal or the
    /// native composer.
    func focusInput() {
        if let surface {
            Ghostty.moveFocus(to: surface)
        } else {
            composer?.focus()
        }
    }

    /// Whether `view` is (inside) one of the views that take this pane's typing.
    func ownsInput(_ view: NSView) -> Bool {
        if surfaces.contains(where: { view === $0 || view.isDescendant(of: $0) }) { return true }
        guard let text = composer?.textView else { return false }
        return view === text || view.isDescendant(of: text)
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
        let dir = PCodeWorkspace.normalizePath(directory)
        return dir != projectPath ? (dir as NSString).lastPathComponent : nil
    }

    func clearLastResponseDate() {
        lastResponseDate = nil
        hasUnannouncedFailure = false
    }
    func resetSessionStartedAt() { sessionStartedAt = Date() }

    /// The saved label to fall back on while the terminal has no title yet.
    func savedLabel(saved: PCodeSessionInfo?) -> String? {
        saved?.label ?? openedLabel
    }

    /// Timestamp of the last completed response for this pane (nil for brand-new 0-turn panes).
    func lastResponseDate(saved: PCodeSessionInfo?) -> Date? {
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
    static func sortDate(saved: PCodeSessionInfo?, createdAt: Date) -> Date {
        saved?.createdDate ?? createdAt
    }

    func sortDate(saved: PCodeSessionInfo?) -> Date {
        Self.sortDate(saved: saved, createdAt: sessionStartedAt)
    }

    /// Append a shell tab and make it active.
    func addShell(_ view: Ghostty.SurfaceView) {
        shells.append(view)
        activeShellIndex = shells.count - 1
    }

    func selectShell(at index: Int) {
        guard shells.indices.contains(index) else { return }
        activeShellIndex = index
    }

    /// Drop a shell tab. Closing the active tab activates its right neighbour, else its left.
    func removeShell(_ view: Ghostty.SurfaceView) {
        guard let index = shells.firstIndex(where: { $0 === view }) else { return }
        shells.remove(at: index)
        activeShellIndex = Self.activeShellIndex(afterRemoving: index, active: activeShellIndex, remaining: shells.count)
    }

    static func activeShellIndex(afterRemoving removed: Int, active: Int, remaining: Int) -> Int {
        let next = removed < active || active >= remaining ? active - 1 : active
        return max(0, next)
    }

    /// Hand every shell tab to another pane (a restarted session keeps its terminals).
    func moveShells(to other: PCodeSessionPane) {
        other.shells = shells
        other.activeShellIndex = activeShellIndex
        shells = []
        activeShellIndex = 0
    }
}

/// A detached session currently held by a live `pcode.host` process.
struct PCodeHostedSession: Identifiable, Equatable {
    let info: PCodeSessionInfo
    let host: PCodeHostStatus

    var id: String { info.id }

    var title: String {
        PCodeWorkspace.displayTitle(paneTitle: host.title, savedLabel: info.label)
    }

    var updatedDate: Date? {
        host.updated > 0 ? Date(timeIntervalSince1970: host.updated) : info.updatedDate
    }

    var activity: PCodeSessionPane.Activity {
        if host.waitingForUser { return .waiting }
        if host.isWorking { return .running }
        if host.isFailedOutcome { return .failed }
        return .idle
    }
}

/// What a pane has going that stopping its pcode would lose, from its native
/// composer or its terminal's status strip (`pcode;composer;...`).
struct PCodePaneWork: Equatable {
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

    /// From a terminal pane's status strip; nil from a pcode too old to report a draft.
    init?(status: PCodeComposerStatus?) {
        guard let status, let draft = status.draft else { return nil }
        self.init(
            busy: status.busy, starting: status.starting, draft: draft,
            queued: status.queued + status.steeringPending, jobs: status.jobs,
            asidesRunning: status.btwRunning, asidesReady: status.btwReady)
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
