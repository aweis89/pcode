import AppKit
import Combine
import Foundation

/// Scope for `/allow-writes` grants from the sandbox popover.
enum SandboxGrantScope: String, CaseIterable, Identifiable {
    case session
    case project
    case global

    var id: String { rawValue }
    var label: String {
        switch self {
        case .session: return "Session"
        case .project: return "Project"
        case .global: return "Global"
        }
    }
}

/// MCP distinguishes an explicit decline from dismissal. Ordinary approvals deny both.
struct PendingApproval: Identifiable {
    enum Choice: String { case accept, decline, cancel }

    var mcpServer: String? = nil
    var mcpToken: String? = nil
    let id = UUID()
    let title: String
    /// Prose: why the agent is asking.
    let message: String
    /// A short secondary note under everything else.
    let detail: String
    let allowLabel: String
    let denyLabel: String
    /// Text to show verbatim in monospace (the command that runs on Allow), or empty.
    var code: String = ""
    /// A `SettingsSearch` entry id; adds a "Change in Settings…" link that opens it.
    var settingsEntry: String? = nil
    let resolve: (Choice) -> Void
}

/// One native-composer pane's connection to its session host, and everything the composer
/// shows of it.
///
/// The host is started headless (`pcode --host --spawn-only`, `pcode.app_spawn`) from the
/// same login-shell environment a pane's terminal would get, then this attaches as a full
/// client (`HostRPCClient`). Typing never waits for any of that: what is sent before
/// the host attaches waits in `outbox`, its prompts already shown in the transcript
/// (`LiveTranscriptController.showLocalPrompt`), and goes out in order on attach.
///
/// The transcript keeps its own read-only observer connection (`transcript`), as for
/// terminal panes: it already handles history, catch-up and reconnects.
final class ComposerSession: ObservableObject {
    enum Connection: Equatable {
        /// Spawning the host, or waiting for its socket.
        case starting
        /// The repository ships launch-time code nobody has trusted yet: ask first.
        case needsTrust(key: String, code: [String])
        case attached
        /// The host went away; waiting for it (or its `/restart` successor) to come back.
        case reconnecting(String)
        case failed(String)
    }

    /// Only an unused, newly spawned host is ours to replace. In particular,
    /// `--no-worktree` means *stay here*, not switch out of a linked checkout.
    private lazy var inMainCheckout = Self.isMainCheckout(directory)

    /// The comparison this session was started for or belongs to (`ModelComparison`).
    let comparisonID: String?
    /// Models a new session's first message also goes to, besides its own.
    @Published var comparedModels: [String] = []
    /// Start a comparison with the first message; returns whether it was taken.
    var onCompare: ((String) -> Bool)?
    /// Open an empty new session in this one's project, and return its composer.
    var onNewSession: (() -> ComposerSession?)?
    /// Send the draft to every running session (`sendDraftToEveryone`); false outside the grid.
    var onSendToEveryone: (() -> Bool)?
    var heldNotices = Set<AnyCancellable>()

    @Published private var checkoutChoice: WorktreeChoice = .automatic
    @Published private var checkoutLocked = false
    /// Whether git can give sessions here worktrees of their own (`refreshRepository`).
    @Published private(set) var repository = ProjectRepository.ready
    var canChooseWorktree: Bool { isUnusedDraft && inMainCheckout }
    /// The user chose to stay in a checkout another session is working in (`WorktreeOffer`).
    @Published var declinedWorktree = false

    /// Nothing sent yet, on a host of this pane's own.
    var isUnusedDraft: Bool {
        !stopped && !checkoutLocked && !isConductor && existingHostID == nil
            && resumeSessionID == nil && pendingFork == nil && pendingTaskID == nil
            && state.sessionID.isEmpty && !hasSentInput && !isBusy && state.queuedPrompts.isEmpty
            && !state.hasActiveTurn && !transcript.hasItems && pendingApproval == nil
            && btwThreadCount == 0
    }

    var worktreeChoice: WorktreeChoice {
        get { checkoutChoice }
        set {
            guard newValue != checkoutChoice, canChooseWorktree else { return }
            checkoutChoice = newValue
            replaceUnusedHost()
        }
    }

    private func replaceUnusedHost() {
        guard hostID != nil else { return }
        // start() runs as soon as a pane opens. Invalidate that host synchronously
        // so even a send in the same event queues for the replacement. relaunch()
        // also fences late spawn results and closes the previous RPC connection.
        pendingModel = selectedModel
        pendingEffort = selectedEffort
        pendingSandboxEnabled = selectedSandbox
        triggerManualReopen()
    }

    func repositoryFound(_ found: ProjectRepository) {
        guard found != repository, isUnusedDraft else { return }
        let becameReady = found == .ready
        repository = found
        inMainCheckout = Self.isMainCheckout(directory)
        if becameReady {
            // Its host started in the folder itself; a new one can take a worktree.
            if inMainCheckout { replaceUnusedHost() }
        } else if worktreeChoice == .new {
            worktreeChoice = .automatic  // Carried over from another project's draft.
        }
    }

    // Replay explicit pre-send picks even if the eager host already acknowledged them.
    private var selectedModel: String?
    private var selectedEffort: String?
    private var selectedSandbox: Bool?

    /// Sent before the host attached, delivered in order once it has.
    enum Outgoing: Equatable {
        case submit(text: String, mode: String)
        case command(String, marksSent: Bool = true)

        /// Whether this queued item counts as user input that ends a blank pane.
        var marksSent: Bool {
            switch self {
            case .submit: return true
            case .command(_, let marksSent): return marksSent
            }
        }
    }

    @Published private(set) var connection: Connection = .starting {
        didSet {
            guard connection != oldValue else { return }
            updatePhaseClock()
            if case .failed(let message) = connection {
                pendingPromptAfterReset = nil
                failWaitingRequests(message)
            }
        }
    }
    /// What observers see of the host's state. Its raw `status` can lag `currentState`'s
    /// while the difference is invisible (`setState`); read `status` from `currentState`.
    @Published private(set) var state = HostClientState()
    /// The host's latest state, when it differs from `state` only in a held-back `status`.
    private var heldState: HostClientState?
    /// The host's latest state, including a `status` not yet published.
    var currentState: HostClientState { heldState ?? state }
    @Published private(set) var outbox: [Outgoing] = []
    /// The saved send mode (`send_mode`) and a one-send override from the toggle.
    @Published private(set) var sendMode: String
    @Published private(set) var sendModeOnce: String?
    /// Seeded from preferences before the host reports its live sandbox state.
    private let initialSandbox: SandboxState
    /// Sandbox toggles made before the host attached, flushed via RPC on attach
    /// (kept out of `outbox` so they never mark the pane busy or get dropped by Ctrl+C).
    private var pendingSandboxEnabled: Bool?
    private var pendingSandboxDefault: Bool?
    /// Model and effort picks made before the host attached, flushed ahead of `outbox`.
    private(set) var pendingModel: String?
    private(set) var pendingEffort: String?
    /// Commands for picks made before the host attached that no field above carries: workers,
    /// and saving a choice for new sessions.
    private(set) var pendingChoiceCommands: [String] = []
    /// A model picked before the host attached that new sessions should start on too.
    var pendingSavedModel: String?
    /// Set while ⌥Return's pick is taken, which also becomes the default for new sessions.
    var savesPick = false
    /// Pre-attach or startup-pending model/effort commands already sent to the host; held
    /// briefly across `boot()`'s initial `push_state()` so pills don't flicker back to the
    /// old boot model before `consume_commands()` executes `/model` and `/effort`.
    private var awaitingConfigModel: String?
    /// Expected team when `awaitingConfigModel` is set: `nil` = not tracking team,
    /// `.some(nil)` = expecting plain model (no team), `.some(team)` = expecting `team`.
    private var awaitingConfigTeam: ModelTeamInfo?? = nil
    private var awaitingConfigEffort: String?
    private var awaitingConfigClearWork: DispatchWorkItem?
    /// Reads `<config_dir>/teams.json` if present (`nil` when absent); injectable for tests.
    private let loadDiskTeams: () -> [ModelTeamInfo]?
    /// One-shot popover to open on mount (used when waking a closed Peek session from a toolbar pill).
    enum PendingPopover: Equatable {
        case model
        case file
        case sandbox
        case mcp
        case info
    }
    @Published var pendingPopover: PendingPopover?
    /// Count of SwiftUI toolbar popovers (sandbox, MCP) currently open on this composer.
    var uiPopoverOpenCount = 0
    /// Whether any composer popover, completion menu, or /btw drawer is open (blocks Peek Esc dismissal).
    var hasActivePopoverOrMenu: Bool {
        completion.isOpen
            || modelPopover != nil
            || filePicker != nil
            || btwDrawer.isOpen
            || uiPopoverOpenCount > 0
    }
    /// The host this pane talks to, once spawned or found.
    @Published private(set) var hostID: String?
    @Published private(set) var toast: String?
    /// A button in the toast, for one that says something happened elsewhere.
    struct ToastAction {
        let title: String
        let perform: () -> Void
    }
    private(set) var toastAction: ToastAction?
    /// A fork sent off from here with a prompt, until its first turn has ended and been seen.
    @Published var backgroundFork: BackgroundFork?
    /// Coarse draft indicators for the composer toolbar/border (avoids per-keystroke SwiftUI redraws).
    @Published private(set) var hasDraft = false
    @Published private(set) var draftMode: ComposerDraftMode = .normal
    /// Active Vi editing mode when Vi keybindings are enabled, or nil in default/Emacs mode.
    @Published private(set) var viMode: ViEngine.Mode?
    /// Transcript text the next message asks about, shown above the editor.
    @Published var quotes: [ComposerQuote] = []
    /// The pictures the draft names, shown above the editor.
    @Published var draftImages: [PromptImages.Reference] = []
    /// The lines the draft names and their code, shown above it. Each once.
    @Published var draftLines: [ReferencedLines] = []
    /// What a diff showed of the lines picked in it, for as long as this draft lasts.
    var pickedSnippets: [LineReference: LineSnippet] = [:]
    /// Where the paths in a line reference start from.
    var referenceDirectory: () -> String = { "" }
    /// The sent prompt being changed in the editor, if any (`PromptEdit.swift`).
    @Published var promptEdit: PromptEdit?
    /// The user has sent something from this composer: a prompt, a `!command`, or a
    /// command queued before the host attached (`BlankPane`). Never reset.
    @Published private(set) var hasSentInput = false
    /// True while `perform(.submit)` / `perform(.interruptSubmit)` is running `submit(text)`
    /// before `clearDraft()`, so synchronous pane switches (e.g. `/attach`) don't treat
    /// the command being executed as an unsent draft.
    private(set) var isSubmitting = false
    /// The draft's first line, for a blank pane's sidebar row. Its own object, so typing
    /// redraws only that row rather than everything observing this session.
    let draftTitle = ComposerDraftTitle()
    /// The draft's leading `/word` while `draftMode` is a command one, for the
    /// unknown-command badge. Its own object for the same reason as `draftTitle`.
    let draftCommand = ComposerDraftCommand()
    /// When the busy phase the strip shows began, for its elapsed clock.
    @Published private(set) var phaseStartedAt: Date?
    /// When the running turn's prompt started (`TurnClock`).
    @Published private(set) var turnStartedAt: Date?
    private var turnClock = TurnClock()
    /// When the running turn last showed anything new, while its host calls it quiet.
    @Published private(set) var quietSince: Date?
    /// Stabilized phase text shown by the status strip (debounced on entry, held briefly).
    @Published private(set) var stabilizedPhase: String = ""

    /// The latest raw `session_state` (commands, arguments, models, skills...).
    private(set) var sessionState: [String: Any] = [:]
    /// Called with each `session_state`: where the command catalog snapshot hooks in
    /// (`CommandCatalog.Snapshot(sessionState:)`, `CatalogStore.save`).
    var onSessionState: (([String: Any]) -> Void)?
    /// The session or host id changed: (session id, or nil before turn 1; host id).
    var onSessionReported: ((String?, String?) -> Void)?
    /// `/quit`, or the host ended the session (`session_ended`): close the pane.
    var onCloseRequested: (() -> Void)?
    /// The `/btw` side card is about to appear (`explicit`: the user asked, rather than an
    /// auto-opened answer); return false to leave it closed.
    var onBtwWillOpen: ((_ explicit: Bool) -> Bool)?
    /// Plain Escape when no completion menu, popover, or `/btw` drawer is open
    /// (used by docked Conductor to dismiss itself from composer focus).
    var onEscape: (() -> Bool)?

    /// The pane transcript's controller, owned here so prompts sent before attach show in it.
    let transcript = LiveTranscriptController()
    /// Called when the user sends anything from the composer (the workspace marks the session read).
    /// Whether it was a prompt, as `userSubmits` says.
    var onUserSubmit: ((Bool) -> Void)?
    /// The same moment, for any number of observers. True for a prompt or follow-up meant
    /// for the model, false for a slash or `!` command.
    let userSubmits = PassthroughSubject<Bool, Never>()

    func noteUserSubmit(isPrompt: Bool = true) {
        onUserSubmit?(isPrompt)
        userSubmits.send(isPrompt)
    }
    /// The composer's text view and its scroll view, made on first mount and kept here so
    /// the draft survives pane switches.
    lazy var editor: ComposerEditorView = {
        let editor = ComposerEditorView()
        editorMade = true
        editor.textView.onAction = { [weak self] action in self?.perform(action) ?? false }
        editor.textView.onWindowChange = { [weak self] in
            guard let self else { return }
            self.focusIfWanted()
            // Closing or leaving the pane lands the dictation rather than leaving the mic on.
            // SwiftUI can remount the editor in passing, so only a lasting absence counts.
            if self.editor.textView.window == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.editor.textView.window == nil else { return }
                    MainActor.assumeIsolated { Dictation.shared.composerLeftWindow(self) }
                }
            }
        }
        editor.textView.isInputCovered = { [weak self] in self?.isInputCovered ?? false }
        wireInput(editor.textView)
        return editor
    }()
    /// The text view, once a pane has mounted it (nil before, without making one).
    var textView: ComposerTextView? { editorMade ? editor.textView : nil }
    private var editorMade = false
    /// Focus was asked for before the text view was in a window.
    private var wantsFocus = false

    let directory: String
    /// Where to spawn the host when `directory` is gone: the project's main checkout.
    let projectPath: String?
    /// True when this session hosts Pcode.app's global Conductor agent (no coding tools).
    let isConductor: Bool
    /// Explicit account profile ID for global Conductor sessions (nil falls back to project resolution).
    let conductorProfileID: UUID?

    // Input (`ComposerSession+Input.swift`)

    /// The `/` and `@` menu. Its catalog starts from the saved snapshot so it works
    /// on the first frame, and the host's live `session_state` replaces it.
    let completion: ComposerCompletion
    /// The `/btw` drawer's completion menu: side commands, `$model`/`+effort`, and `@` files.
    let btwCompletion: ComposerCompletion
    let catalogStore: CatalogStore
    /// Up/Down recall and draft files, shared with the terminal editor's `drafts.py`.
    let history: PromptHistory
    /// The `@` file picker while it is open.
    @Published var filePicker: TerminalPicker?
    /// An inline approval card above the composer (e.g. unsandboxed command request).
    @Published var pendingApproval: PendingApproval? {
        didSet { updatePhaseClock() }
    }
    @Published private(set) var workerActivity: [WorkerActivity] = []
    /// Feed the count through the same debounce and elapsed clock as socket phases.
    @Published private(set) var activeAgentCount = 0 {
        didSet { if oldValue != activeAgentCount { updatePhaseClock() } }
    }
    /// Bumped on `session_state` pushes and completed turns so the composer Agents pill
    /// re-reads `agents.json` after `/agents` commands without reading disk during streaming.
    @Published var agentsPolicyRefreshToken = 0
    /// The sub-agent settings on disk, read by the toolbar (`takeAgentsPolicy`).
    @Published var agentsPolicy = SessionAgentPolicySnapshot.default
    /// Workers just picked, shown until the host has saved them.
    @Published var pickedWorkers: WorkerChoice?
    /// The plan's drawer is open (`PlanDrawer.swift`). Only the reader opens or closes
    /// it; it steps aside, still open, while the inspector shows the plan or Find is up.
    @Published var planDrawerOpen = false
    /// Bumped by Cmd+Shift+K: the pane shows or hides the checklist as a click on the
    /// strip's plan meter does (only the pane knows whether the inspector shows it).
    @Published var planToggleToken = 0
    /// `PCODE_DEBUG_PLAN_FILE`'s poller (`startDebugPlanFeed`).
    var debugPlanTimer: Timer?
    var draftTimer: Timer?
    /// Saves the draft when the app quits, which stops no pane (`saveDrafts`).
    var terminateObserver: NSObjectProtocol?
    /// The text the last draft save saw, so an idle composer writes nothing.
    var lastDraftText = ""
    /// Set while the text is replaced in code (history), which must not open the menu.
    var settingText = false

    private(set) var resumeSessionID: String?
    /// One-shot fork configuration used on initial spawn (and trust retries); cleared once
    /// the forked host reports its new session ID so later relaunches resume the fork itself.
    private var pendingFork: ForkSpawnOptions?
    /// One-shot local task ID (`--task ID`) used on initial spawn; cleared once the session
    /// reports its ID so later relaunches resume the session instead of re-claiming the task.
    private(set) var pendingTaskID: String?
    /// A host already running for this pane (reopened after an app restart): attach,
    /// don't spawn.
    let existingHostID: String?
    /// The secret prompt open for this pane's host, if any (`HostRequests.readSecret`).
    var secretPrompt: OpenSecretPrompt?
    /// The pane's `/btw` drawer (`ComposerSession+Btw.swift`, `NativeBtwDrawer`).
    lazy var btwDrawer = Drawer(onFocusInput: { [weak self] in self?.focus() })
    /// The side chat's own composer: its draft, history and model pick.
    private(set) lazy var btwInput = BtwInput(session: self)
    /// The model picker open for this pane's host (`choose_model`), cancelled with the pane.
    var modelPicker: TerminalPicker?
    /// That picker while it shows as a popover off the composer's model pill.
    @Published var modelPopover: TerminalPicker?
    /// Interactive composer toolbars showing a model pill to anchor that popover on.
    var modelPillAnchors = 0
    /// Interactive editors anchoring the file picker popover.
    var filePickerAnchors = 0
    /// False while a picker popover (model, files) closes from outside (a click
    /// elsewhere, its pill going away): the composer must not take the keyboard back.
    var popoverRefocuses = true
    /// When each popover last closed from outside, so the click on its own pill that
    /// closed it doesn't open it again straight away.
    private var modelPopoverDismissedAt = Date.distantPast
    private var filePopoverDismissedAt = Date.distantPast
    /// Fired when the host sends `conversation_reset` (e.g. `/new`).
    var onConversationReset: (() -> Void)?
    /// Prompt waiting to be sent once `conversation_reset` arrives after Conductor `/new <prompt>`.
    @Published private(set) var pendingPromptAfterReset: String?
    /// Handles `browser_action` requests from the session host.
    var onBrowserAction: ((_ action: String, _ params: [String: Any], _ completion: @escaping ([String: Any]) -> Void) -> Void)?
    /// Handles `gui_action` requests (the GUI Sandbox, `GUISandbox`) for this pane's session.
    var onGUIAction: ((_ action: String, _ params: [String: Any], _ completion: @escaping ([String: Any]) -> Void) -> Void)?
    /// Handles `workspace_action` requests from the global Conductor host.
    var onWorkspaceAction: ((_ action: String, _ params: [String: Any], _ completion: @escaping ([String: Any]) -> Void) -> Void)?
    /// Supplies ephemeral active-scope/selection metadata pushed right ahead of each Conductor submit.
    var conductorContextProvider: (() -> [String: Any])?
    /// When busy was set before the host confirmed it; cleared by the host's own `busy`.
    private var optimisticBusySince: Date?
    /// How long a stopped host (or its `/restart` successor) gets to come back.
    static let reconnectWindow: TimeInterval = 60
    /// How long an optimistic busy waits for the host to confirm it.
    static let busyConfirmWindow: TimeInterval = 5
    /// The id the first host is started with (`PCODE_HOST_ID`); relaunches pick new ones.
    let launchHostID: String

    private(set) var client: HostRPCClient?
    private var socketPath: String?
    private var hostPID: Int32?
    /// The side questions (`aside_state` dicts) by id, and their ids oldest first.
    var asides: [String: [String: Any]] = [:]
    var asideOrder: [String] = []
    /// Number of distinct `/btw` threads known for this session (drives the strip toggle pill).
    @Published private(set) var btwThreadCount = 0
    /// Inline refusal or error shown inside the `/btw` side chat card.
    @Published var btwError: String?
    /// Whether one of the side chat's pill popovers is up, so Peek's Esc leaves it to them.
    var btwPopoverOpen = false
    private var successor: String?
    private var connectDeadline = Date.distantFuture
    private var relaunchAttempts = 0
    /// The host was already running when `spawn` found it, not started for this pane.
    private var hostWasRunning = false
    /// A turn or side question was running when the connection was lost, so losing the
    /// host lost work.
    private var lostMidTurn = false
    /// The host said it is going (`host_closed`), and whether because someone asked it to
    /// (`pcode --kill-hosts`, `/stop` elsewhere). Nil until then, and for the next host.
    private var hostClosingOnRequest: Bool?
    /// The host was stopped on purpose with nothing running: Reopen starts another, but
    /// it is neither brought back unasked nor a failure.
    var stoppedOnRequest: Bool { hostClosingOnRequest == true && !lostMidTurn }
    /// When a host that stopped at rest was last replaced without asking.
    private var lastQuietRelaunch: Date?
    /// Bumped per spawn, so a spawn a newer one replaced (Reopen while starting) can't
    /// take the pane over when it finishes late.
    private var spawnGeneration = 0
    private var stopped = false
    private var toastWork: DispatchWorkItem?
    private var phaseStabilizer = StatusPhaseStabilizer()
    private var phaseStabilizerWork: DispatchWorkItem?
    private var phaseStabilizerDeadline: Date?

    deinit {
        phaseStabilizerWork?.cancel()
    }

    static let maxRelaunchAttempts = Workspace.maxHostRelaunchAttempts
    static let sendModes = SendMode.allCases.map(\.rawValue)

    init(
        directory: String, resumeSessionID: String?, launchHostID: String,
        existingHostID: String? = nil,
        fork: ForkSpawnOptions? = nil,
        taskID: String? = nil,
        projectPath: String? = nil,
        seed: SessionSeed? = nil,
        catalogStore: CatalogStore = CatalogStore(),
        history: PromptHistory? = nil,
        isConductor: Bool = false,
        conductorProfileID: UUID? = nil,
        comparisonID: String? = nil,
        loadDiskTeams: (() -> [ModelTeamInfo]?)? = nil
    ) {
        self.directory = directory
        self.projectPath = projectPath
        self.isConductor = isConductor
        self.referenceDirectory = { directory }
        self.conductorProfileID = conductorProfileID
        self.comparisonID = comparisonID
        self.loadDiskTeams = loadDiskTeams ?? { ModelTeamInfo.loadTeamsFromDiskIfPresent() }
        self.resumeSessionID = resumeSessionID
        self.pendingFork = fork
        self.pendingTaskID = taskID
        self.existingHostID = existingHostID
        self.launchHostID = launchHostID
        self.catalogStore = catalogStore
        let defaultDraftStore: DraftStore = isConductor
            ? DraftStore(
                directory: Conductor.draftsDirectoryURL(
                    profileID: conductorProfileID ?? Profile.defaultID
                )
            )
            : DraftStore()
        self.history = history ?? PromptHistory(drafts: defaultDraftStore)
        let excludedCommands = isConductor ? CommandCatalog.conductorExcludedCommands : []
        let initialCatalog = catalogStore.catalog(workspace: directory, excludedCommands: excludedCommands)
        let files = FileIndex.shared(for: directory)
        completion = ComposerCompletion(catalog: initialCatalog, files: files)
        btwCompletion = ComposerCompletion(
            catalog: CommandCatalog.btw(hasThread: false, models: initialCatalog.snapshot.models),
            files: files)
        let resolvedSeed = seed ?? SessionSeed.load(directory: directory, projectPath: projectPath)
        sendMode = Self.sendModes.contains(resolvedSeed.sendMode) ? resolvedSeed.sendMode : "steering"
        initialSandbox = resolvedSeed.sandbox
        viMode = ViSettings.load().enabled ? .insert : nil
        var initialState = HostClientState()
        initialState.model = resolvedSeed.model
        initialState.rateLimitFallbackFrom = resolvedSeed.rateLimitFallbackFrom
        initialState.servedModel = resolvedSeed.servedModel
        initialState.team = isConductor ? nil : resolvedSeed.team
        initialState.auto = isConductor ? nil : resolvedSeed.auto
        initialState.effort = resolvedSeed.effort
        initialState.context = resolvedSeed.context
        initialState.mcp = resolvedSeed.mcp
        if let resumeSessionID, !resumeSessionID.isEmpty {
            initialState.sessionID = resumeSessionID
        }
        state = initialState
        transcript.onActiveAgentCount = { [weak self] count in self?.activeAgentCount = count }
        transcript.onWorkerActivity = { [weak self] workers in self?.workerActivity = workers }
        transcript.onPlanPreloaded = { [weak self] items in
            guard let self, self.connection != .attached, self.state.plan.isEmpty, !items.isEmpty else { return }
            var next = self.currentState
            next.plan = items
            self.setState(next)
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !stopped else { return }
        if let existing = existingHostID {
            // Reopened after an app restart: the host from before is still running.
            hostID = existing
            socketPath = SessionInfo.hostRoot.appendingPathComponent("\(existing).sock").path
            onSessionReported?(resumeSessionID, existing)
            connectDeadline = Date().addingTimeInterval(10)
            connect()
            return
        }
        spawn(trust: nil, hostID: launchHostID)
    }

    /// The pane closed. The workspace stops the host (`Workspace.stopHost`).
    func stop() {
        // Dictation lives on the main thread; headless tests stop sessions elsewhere.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                Dictation.shared.cancel(for: self)
                Dictation.shared.cancel(for: btwInput)
            }
        }
        saveDrafts()
        draftTimer?.invalidate()
        draftTimer = nil
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
        debugPlanTimer?.invalidate()
        debugPlanTimer = nil
        awaitingConfigClearWork?.cancel()
        awaitingConfigClearWork = nil
        phaseStabilizerWork?.cancel()
        phaseStabilizerWork = nil
        phaseStabilizerDeadline = nil
        pendingPromptAfterReset = nil
        // The pane is going: nothing it closes takes the keyboard back.
        popoverRefocuses = false
        filePicker?.cancel()
        stopped = true
        // A secret prompt for this pane must not outlive it: cancelling answers the host nil.
        secretPrompt?.cancel()
        popoverRefocuses = false
        modelPicker?.cancel()
        modelPicker = nil
        resolveApproval(.cancel)
        closeBtw()
        client?.close()
        client = nil
        failWaitingRequests(Self.closedMessage)
    }

    private static let closedMessage = "The pane closed."

    func answerTrust(_ trusted: Bool) {
        guard case .needsTrust = connection else { return }
        spawn(trust: trusted ? "trust" : "skip", hostID: hostID ?? launchHostID)
    }

    /// Decide how `requestRelaunch` should answer the transcript controller.
    /// Returns `.keepWaiting` while a spawn or reconnect is in flight, `.relaunched`
    /// when another spawn should start, or `.failed` once automatic retries are
    /// exhausted so the transcript stops spinning and shows the error card.
    static func relaunchDecision(
        connection: Connection,
        relaunchAttempts: Int,
        maxAttempts: Int = maxRelaunchAttempts,
        isManual: Bool
    ) -> LiveTranscriptController.RelaunchOutcome {
        if isManual {
            return .relaunched(attempt: 1, maxAttempts: maxAttempts)
        }
        switch connection {
        case .starting, .needsTrust, .attached, .reconnecting:
            return .keepWaiting
        case .failed(let message):
            if relaunchAttempts >= maxAttempts {
                return .failed(message)
            }
            return .relaunched(attempt: relaunchAttempts + 1, maxAttempts: maxAttempts)
        }
    }

    /// The transcript's host never showed up, or the user pressed Reopen.
    func requestRelaunch(isManual: Bool) -> LiveTranscriptController.RelaunchOutcome {
        guard !stopped else { return .failed(Self.closedMessage) }
        let outcome = Self.relaunchDecision(
            connection: connection,
            relaunchAttempts: relaunchAttempts,
            maxAttempts: Self.maxRelaunchAttempts,
            isManual: isManual)
        guard case .relaunched(let attempt, _) = outcome else {
            return outcome
        }
        if isManual {
            // Preserve automatic retries after an early manual reopen or `/restart`,
            // while avoiding extra automatic retries when reopening after exhaustion.
            relaunchAttempts = relaunchAttempts >= Self.maxRelaunchAttempts
                ? Self.maxRelaunchAttempts
                : 1
        } else {
            relaunchAttempts = attempt
        }
        relaunch()
        return outcome
    }

    /// Manual reopen triggered by the composer notice or `/restart`: routes through the
    /// transcript controller when wired so `connectionState` enters `.relaunching` before
    /// `spawn` updates `hostID`, preserving rendered transcript rows without flashing.
    func triggerManualReopen() {
        if transcript.onRequestRelaunch != nil {
            transcript.reopenHost()
        } else {
            _ = requestRelaunch(isManual: true)
        }
    }

    private func relaunch() {
        resolveApproval(.cancel)
        client?.close()
        client = nil
        if !state.sessionID.isEmpty {
            resumeSessionID = state.sessionID
            pendingFork = nil
            pendingTaskID = nil
        }
        // The stuck host goes first: left running, it would keep the session, and
        // `--spawn-only -c` would hand it straight back (`existing`).
        let previous = (id: hostID, pid: hostPID)
        hostPID = nil
        // A reconnect retry already queued must not attach to the host being stopped.
        socketPath = nil
        spawn(trust: nil, hostID: Workspace.newHostID(), stopping: previous)
    }

    /// SIGTERM the host `id`/`pid` and wait (off main) up to `wait` seconds for it to go.
    static func stopHost(id: String?, pid: Int32?, wait: TimeInterval) {
        var pids = Workspace.stopHost(hostID: id, sessionID: nil)
        if let pid, pid > 0, !pids.contains(pid), kill(pid, SIGTERM) == 0 { pids.append(pid) }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
            usleep(50_000)
        }
    }

    // MARK: Spawning

    private func spawn(
        trust: String?, hostID: String, stopping: (id: String?, pid: Int32?)? = nil,
        recreateProject: Bool = false
    ) {
        hostClosingOnRequest = nil
        projectMissing = false
        hostRefused = false
        connection = .starting
        spawnGeneration += 1
        let generation = spawnGeneration
        // Reported before the host exists, so closing the pane now still stops it.
        self.hostID = hostID
        onSessionReported?(resumeSessionID, hostID)
        let args = Self.spawnArguments(
            resume: resumeSessionID, trust: trust, fork: pendingFork, taskID: pendingTaskID,
            isConductor: isConductor, worktreeChoice: worktreeChoice,
            comparison: comparisonID.map { ($0, state.model) },
            recreateProject: recreateProject
        )
        let directory = Self.spawnDirectory(self.directory, projectPath: projectPath)
        // The profile follows the pane's own path, or Conductor's explicit profile ID.
        let profilePath = self.directory
        let isConductorSession = self.isConductor
        let conductorProfile = self.conductorProfileID
        let resolvedProjectPath = self.projectPath
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if let stopping { Self.stopHost(id: stopping.id, pid: stopping.pid, wait: 5) }
            // Panes made right after launch take the direct command, not a login shell each.
            WorkspaceMode.awaitLoginShellCache(timeout: 3)
            let launch = WorkspaceMode.launchConfig(args, directory: directory)
            var mergedEnv = launch.env.filter { !ProfileStore.credentialEnvKeys.contains($0.key) }
            let profileEnv = isConductorSession
                ? ProfileStore.resolvedEnvironment(forProfileID: conductorProfile)
                : ProfileStore.resolvedEnvironment(forProject: profilePath)
            mergedEnv.merge(profileEnv) { _, new in new }
            let result = Self.runSpawn(command: launch.command, env: mergedEnv, directory: directory, hostID: hostID)
            DispatchQueue.main.async {
                guard let self else { return Self.abandon(result) }
                self.spawned(result, generation: generation, recreatedProject: recreateProject)
            }
        }
    }

    /// How long `--spawn-only` may take (worktree setup runs in the host, not here).
    static let spawnTimeout: TimeInterval = 60

    private static func runSpawn(command: String, env: [String: String], directory: String, hostID: String) -> SpawnResult {
        var environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("GHOSTTY_")
                && !["PCODE_EDITOR_ONLY", "PCODE_DOCK", "PCODE_NATIVE_TRANSCRIPT", "TERM_PROGRAM",
                     "PCODE_OPEN_SHIM_IN_FLIGHT", "PCODE_OPEN_URL_SOCKET", "PCODE_OPEN_SHIM_DIR",
                     "PCODE_BROWSER_HELPER", "PCODE_OPEN_URL_BIN", "PCODE_PROJECT_PATH", "PCODE_PANE_ID"].contains(key)
                && !ProfileStore.credentialEnvKeys.contains(key)
        }
        environment.merge(env) { _, new in new }
        environment["PCODE_HOST_ID"] = hostID
        environment["PCODE_HUSH_LOGIN"] = "1"
        let stderrURL = FileManager.default.temporaryDirectory.appendingPathComponent("pcode-spawn-\(hostID).err")
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        guard let child = SpawnedChild(
            argv: ["/bin/sh", "-c", command], environment: environment,
            directory: directory, stderrPath: stderrURL.path)
        else { return .error("Could not run pcode.") }
        defer { child.closePipe() }
        // Read until pcode's answer, not to EOF: a child the login shell left behind
        // (direnv, a background job) can hold the pipe open long after pcode exits.
        let data = readAnswer(from: child)
        if child.isRunning {
            // Answered, or timed out: either way nothing more is wanted from it.
            if data.answered { usleep(200_000) }
            // The whole group, so a timeout takes the login shell's children too.
            if child.isRunning { kill(-child.pid, SIGTERM) }
        }
        let errText = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
        if !data.answered, data.timedOut {
            return .error("pcode did not start a session host within \(Int(spawnTimeout))s.")
        }
        return parseSpawnOutput(String(decoding: data.bytes, as: UTF8.self), stderr: errText, status: child.status ?? -1)
    }

    /// Read the child's stdout until a line holds pcode's answer, the pipe closes, the
    /// child has exited and a moment passed with nothing more, or `spawnTimeout` runs out.
    private static func readAnswer(from child: SpawnedChild) -> (bytes: Data, answered: Bool, timedOut: Bool) {
        var bytes = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = Date().addingTimeInterval(spawnTimeout)
        var exitedAt: Date?
        while Date() < deadline {
            var poller = pollfd(fd: child.stdout, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, 100)
            if ready > 0 {
                let n = read(child.stdout, &chunk, chunk.count)
                if n <= 0 { return (bytes, isAnswer(bytes), false) }  // EOF
                bytes.append(contentsOf: chunk[0..<n])
                if isAnswer(bytes) { return (bytes, true, false) }
            } else if ready < 0, errno != EINTR {
                return (bytes, isAnswer(bytes), false)
            }
            if !child.isRunning {
                exitedAt = exitedAt ?? Date()
                if Date().timeIntervalSince(exitedAt!) > 1 { return (bytes, isAnswer(bytes), false) }
            }
        }
        return (bytes, isAnswer(bytes), true)
    }

    /// Whether `bytes` hold a complete line `parseSpawnOutput` takes as pcode's answer.
    static func isAnswer(_ bytes: Data) -> Bool {
        String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
            .dropLast(bytes.last == 0x0A ? 0 : 1)
            .contains { line in
                guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return false }
                return obj["id"] != nil || obj["error"] != nil || obj["trust"] != nil
            }
    }

    /// A host nobody will attach to: stop it, unless it was already running before.
    private static func abandon(_ result: SpawnResult) {
        if case .host(let id, _, _, let pid, let existing) = result, !existing {
            DispatchQueue.global(qos: .utility).async { stopHost(id: id, pid: pid, wait: 0) }
        }
    }

    /// The host failed only because the project folder is gone: reopening can't help,
    /// sending can. Set before `connection`, whose change redraws the notice.
    private(set) var projectMissing = false
    /// The host is alive but wouldn't take this app (another version, say). Reopening
    /// stops it, and any turn it is running, so only the Reopen button does that.
    private(set) var hostRefused = false

    /// Whether the user sent something the host hasn't taken yet.
    private var hasUnsentInput: Bool { outbox.contains(where: \.marksSent) }

    private func spawned(_ result: SpawnResult, generation: Int, recreatedProject: Bool) {
        // The pane closed while its host was starting, or a newer spawn replaced this
        // one: that host is nobody's now.
        guard !stopped, generation == spawnGeneration else { return Self.abandon(result) }
        if recreatedProject, case .host = result {
            showToast("The project folder was deleted. Continuing in a new, empty one at the same path.", seconds: 8)
        }
        switch result {
        case .missingProject(_, let message):
            // Only for something sent: looking at an old session must not create folders.
            guard hasUnsentInput, !recreatedProject else {
                projectMissing = true
                connection = .failed(message)
                return
            }
            spawn(trust: nil, hostID: Workspace.newHostID(), recreateProject: true)
        case .error(let message):
            connection = .failed(message)
        case .trust(let key, let code):
            connection = .needsTrust(key: key, code: code)
        case .host(let id, let socket, _, let pid, let existing):
            hostWasRunning = existing
            hostID = id
            socketPath = socket
            hostPID = pid > 0 ? pid : nil
            onSessionReported?(resumeSessionID, id)
            // Worktree setup can make a host slow to open its socket.
            connectDeadline = Date().addingTimeInterval(120)
            connect()
        }
    }

    // MARK: Connecting

    private func connect() {
        guard !stopped, let socketPath else { return }
        // A closing host can still answer for a moment: attaching again would forget why it
        // went, and what was running. Wait for it to exit.
        if hostClosingOnRequest != nil, hostPID != nil { return retryConnect() }
        guard FileManager.default.fileExists(atPath: socketPath) else { return retryConnect() }
        // Never two connections: a leftover one would keep its host attached forever.
        resolveApproval(.cancel)
        self.client?.close()
        let client = HostRPCClient(notifications: Self.handledNotifications)
        self.client = client
        client.onAttached = { [weak self, weak client] welcome in
            guard let self, let client, self.client === client else { return }
            self.attached(welcome)
        }
        client.onNotify = { [weak self, weak client] method, args, kwargs in
            guard let self, let client, self.client === client else { return }
            self.receive(method, args, kwargs)
        }
        client.onRequest = { [weak self, weak client] id, method, args, kwargs in
            guard let self, let client, self.client === client else { return }
            HostRequests.handle(id: id, method: method, args: args, kwargs: kwargs, session: self, client: client)
        }
        client.onClosed = { [weak self, weak client] ending in
            guard let self, let client, self.client === client else { return }
            self.client = nil
            self.resolveApproval(.cancel)
            switch ending {
            case .lost(let error): self.connectionLost(error)
            case .refused(let message):
                // Asking again gets the same answer: say so now, not after the deadline.
                guard !self.stopped else { return }
                self.hostRefused = true
                self.connection = .failed(message)
            }
        }
        client.connect(socketPath: socketPath)
    }

    private func retryConnect() {
        let alive = hostPID.map { kill($0, 0) == 0 } ?? true
        // Once it is gone its PID can become another process's, which a reopen would signal.
        if !alive { hostPID = nil }
        guard alive, Date() < connectDeadline else {
            var wasAttached = false
            if case .reconnecting = connection { wasAttached = true }
            if Self.shouldRelaunchQuietly(
                hostGone: !alive, hasSession: !(state.sessionID.isEmpty && (resumeSessionID ?? "").isEmpty),
                wasUp: wasAttached || hostWasRunning, midTurn: wasAttached && lostMidTurn,
                askedToStop: hostClosingOnRequest == true,
                lastRelaunch: lastQuietRelaunch, now: Date())
            {
                lastQuietRelaunch = Date()
                return triggerManualReopen()
            }
            if wasAttached {
                connection = .failed("The session host stopped.")
            } else {
                let tail = SessionInfo.hostLogTail(hostID: hostID)
                connection = .failed(tail ?? "The session host didn't start.")
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.connect() }
    }

    /// Whether to replace a host that is gone instead of marking the pane failed.
    ///
    /// A host that stopped with nothing running lost nothing: the conversation is saved.
    /// Restarting Pcode does this to sessions routinely (the old host goes while a pane is
    /// attached, or just as the relaunched app finds it), and only the transcript on screen
    /// relaunches a failed host, so every other row would stay red until opened. A lost
    /// turn, a host that never came up, or one that keeps stopping is still a failure, and
    /// one stopped on purpose stays stopped (`stoppedOnRequest`).
    static func shouldRelaunchQuietly(
        hostGone: Bool, hasSession: Bool, wasUp: Bool, midTurn: Bool, askedToStop: Bool,
        lastRelaunch: Date?, now: Date
    ) -> Bool {
        guard hostGone, hasSession, wasUp, !midTurn, !askedToStop else { return false }
        return lastRelaunch.map { now.timeIntervalSince($0) >= reconnectWindow } ?? true
    }

    private func connectionLost(_ error: String?) {
        guard !stopped else { return }
        guard connection == .attached else {
            // Still booting (or refused us), or not back yet: keep trying until the deadline.
            return retryConnect()
        }
        var next = currentState
        lostMidTurn = next.hasActiveTurn || next.asidesRunning > 0
        next.busy = false
        next.promptState = ""
        next.mcp?.clearTransientBusy()
        setState(next)
        pendingPromptAfterReset = nil
        if let successor {
            // `/restart`: the host handed the session to a successor; follow it.
            self.successor = nil
            hostID = successor
            socketPath = ((socketPath ?? "") as NSString).deletingLastPathComponent + "/\(successor).sock"
            hostPID = nil
            hostClosingOnRequest = nil
            onSessionReported?(state.sessionID.isEmpty ? nil : state.sessionID, successor)
        }
        connection = .reconnecting(error ?? "The session host stopped.")
        // A `/restart` successor boots a whole new pcode before its socket appears.
        connectDeadline = Date().addingTimeInterval(Self.reconnectWindow)
        updatePhaseClock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.connect() }
    }

    private func attached(_ welcome: [String: Any]) {
        // A `/restart` successor's is not known until now, nor a reattached host's.
        if let pid = (welcome["pid"] as? NSNumber)?.int32Value, pid > 0 { hostPID = pid }
        connection = .attached
        relaunchAttempts = 0
        // A new connection starts out counted as watching; say whether it is.
        sentViewing = nil
        syncViewing()
        let welcomeSession = welcome["session"] as? [String: Any]
        let welcomeModel = (welcomeSession?["model"] as? String) ?? ""
        let welcomeFallback = (welcomeSession?["rate_limit_fallback_from"] as? String) ?? ""
        let welcomeTeam = ModelTeamInfo.decode(welcomeSession?["team"])
        if let welcomeSession { applySessionState(welcomeSession) }
        var next = currentState
        next.failedAuthProvider = ""
        if let activity = welcome["activity"] as? [String: Any] { next.applyActivity(activity) }
        let welcomePlan = PlanItem.decode(welcome["plan"])
        if !welcomePlan.isEmpty || !next.startupPending {
            next.plan = welcomePlan
        }
        startDebugPlanFeed()
        asides = [:]
        asideOrder = []
        if !isConductor {
            for aside in (welcome["asides"] as? [[String: Any]]) ?? [] {
                if let id = aside["id"] as? String {
                    asides[id] = aside
                    asideOrder.append(id)
                }
            }
        }
        next.applyAsides(asides)
        btwThreadCount = Self.threads(asideList).count
        setState(next)
        // After `/restart`, reconnect an open `/btw` side chat to the new host socket.
        if btwDrawer.isOpen, let shown = btwDrawer.thread?.thread, let hostID, btwDrawer.thread?.host != hostID {
            openBtw(thread: shown, focusInput: false)
        }
        // The buffered calls: only the session-state ones matter here; the transcript
        // draws the rest from its own observer welcome.
        for call in (welcome["calls"] as? [[Any]]) ?? [] {
            guard call.count >= 2, let method = call[0] as? String else { continue }
            if ["state", "session_state", "plan_changed", "aside_changed"].contains(method) {
                receive(method, (call[1] as? [Any]) ?? [], (call.count > 2 ? call[2] as? [String: Any] : nil) ?? [:])
            }
        }
        offerForkDraft((welcome["draft"] as? String) ?? "")
        flushPendingConfig(welcomeModel: welcomeModel, welcomeFallback: welcomeFallback, welcomeTeam: welcomeTeam)
        flushPendingSandbox()
        if pendingPromptAfterReset != nil, state.busy || !state.startupError.isEmpty {
            pendingPromptAfterReset = nil
            outbox.removeAll { item in
                if case .command(let cmd, _) = item {
                    return cmd == "/new"
                }
                return false
            }
            let message = !state.startupError.isEmpty
                ? "Fix the startup error before starting a new conversation."
                : "Conductor is already busy; wait for it to finish or press Ctrl+C before starting a new conversation."
            showToast(message)
        }
        flushOutbox()
    }

    /// Whether the prompt a fork left unanswered goes into the composer: only an idle one
    /// with nothing typed or waiting to send, so it never replaces the user's own words.
    static func offersForkDraft(_ draft: String, typed: String, waiting: Bool, busy: Bool) -> Bool {
        !draft.isEmpty && typed.isEmpty && !waiting && !busy
    }

    /// A fork made while its original was mid-turn rests before that turn, and its host's
    /// welcome carries the turn's prompt: put it in the composer to edit, re-model and send.
    private func offerForkDraft(_ draft: String) {
        guard !draft.isEmpty else { return }  // Before `editor`: asking for it makes one.
        guard Self.offersForkDraft(
            draft, typed: editor.textView.string, waiting: !outbox.isEmpty, busy: state.busy
        ) else { return }
        replaceText(with: draft)  // Without opening completion for a draft that names a path.
        showToast("Forked mid-turn: its prompt is here to edit, switch model, or send.", seconds: 6)
    }

    /// Flush pre-attach model/effort picks ahead of queued prompts so prompts run on the
    /// user's chosen model and effort.
    private func flushPendingConfig(
        welcomeModel: String,
        welcomeFallback: String = "",
        welcomeTeam: ModelTeamInfo? = nil
    ) {
        guard let client, connection == .attached else { return }
        let stillBooting = state.startupPending
        let savedModel = pendingSavedModel
        pendingSavedModel = nil
        // Another pick followed the one to save, so this session only passes through it.
        let replaced = savedModel != nil && savedModel != pendingModel
        if replaced, let savedModel {
            deliver(.command("/model \(savedModel) --save", marksSent: false), to: client)
        }
        if let chosenModel = pendingModel {
            pendingModel = nil
            let welcomeChoice = AutoPickInfo.decode(sessionState["auto"]) != nil
                ? AutoPickInfo.spec : welcomeTeam?.spec ?? welcomeModel
            if replaced || chosenModel != welcomeChoice || !welcomeFallback.isEmpty {
                if stillBooting || chosenModel == AutoPickInfo.spec {
                    let resolved = resolveModelChoice(chosenModel)
                    holdAwaitingConfig(model: resolved.model, team: resolved.team, trackTeam: true)
                }
                deliver(.command("/model \(chosenModel)", marksSent: false), to: client)
            }
        }
        if let chosenEffort = pendingEffort {
            pendingEffort = nil
            if stillBooting { holdAwaitingConfig(effort: chosenEffort) }
            deliver(.command("/effort \(chosenEffort)", marksSent: false), to: client)
        }
        // After the effort, which it saves too.
        if !replaced, let savedModel {
            deliver(.command("/model \(savedModel) --save", marksSent: false), to: client)
        }
        let commands = pendingChoiceCommands
        pendingChoiceCommands = []
        for command in commands { deliver(.command(command, marksSent: false), to: client) }
        if pickedWorkers != nil { expirePickedWorkers() }
    }

    /// Send a command that changes a choice, or keep it until the host attaches.
    func deliverChoice(_ command: String) {
        if let client, connection == .attached {
            deliver(.command(command, marksSent: false), to: client)
        } else {
            pendingChoiceCommands.append(command)
        }
    }

    private func holdAwaitingConfig(
        model: String? = nil,
        team: ModelTeamInfo? = nil,
        trackTeam: Bool = false,
        effort: String? = nil
    ) {
        if let model { awaitingConfigModel = model }
        if trackTeam { awaitingConfigTeam = .some(team) }
        if let effort { awaitingConfigEffort = effort }
        awaitingConfigClearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.awaitingConfigModel = nil
            self?.awaitingConfigTeam = nil
            self?.awaitingConfigEffort = nil
            self?.awaitingConfigClearWork = nil
            // A pick that failed changed nothing on the host, so no push is coming to
            // replace the "Auto" shown meanwhile.
            if let self, self.connection == .attached, self.state.model == AutoPickInfo.spec {
                self.applySessionState(self.sessionState)
            }
        }
        awaitingConfigClearWork = work
        // `auto_model.WAIT_SECONDS`, and the switch after it.
        let patience = awaitingConfigModel == AutoPickInfo.spec ? 12.0 : 2.0
        DispatchQueue.main.asyncAfter(deadline: .now() + patience, execute: work)
    }

    private func flushPendingSandbox() {
        guard let client, connection == .attached else { return }
        if let enabled = pendingSandboxEnabled {
            pendingSandboxEnabled = nil
            if !(sandboxState.locked && !enabled) {
                var optimistic = sandboxState
                optimistic.enabled = enabled
                var next = currentState
                next.sandbox = optimistic
                setState(next)
                client.notify("set_sandbox", [enabled])
            }
        }
        if let defaultOn = pendingSandboxDefault {
            pendingSandboxDefault = nil
            var optimistic = sandboxState
            optimistic.defaultEnabled = defaultOn
            var next = currentState
            next.sandbox = optimistic
            setState(next)
            client.notify("set_sandbox_default", [defaultOn])
        }
    }

    private func flushOutbox() {
        guard let client, connection == .attached else { return }
        let sending = outbox
        outbox.removeAll()
        for item in sending { deliver(item, to: client) }
        let asked = waitingRequests
        waitingRequests.removeAll()
        for (method, args, completion) in asked { request(method, args, completion: completion) }
        // Their stand-in rows now wait for the host's echo (or are dropped once it is idle).
        transcript.markLocalPromptsSent()
        updatePhaseClock()
    }

    /// Send one prompt or command now, as `RemoteController` does.
    private func deliver(_ item: Outgoing, to client: HostRPCClient) {
        switch item {
        case .submit(let text, let mode):
            if isConductor, let context = conductorContextProvider?() {
                client.notify("set_conductor_context", [context])
            }
            client.notify("submit", [text, mode])
            // Set now so Ctrl+C right after Enter cancels it rather than clearing the draft.
            markBusyOptimistically()
        case .command(let text, _):
            client.notify("command", [text, NSNull()])
        }
    }

    /// Busy before the host says so. If the host never confirms (it refused the
    /// prompt), it is cleared again rather than leaving Ctrl+C aimed at nothing.
    private func markBusyOptimistically() {
        // Already busy (steering mid-turn): the host sends no `busy` to confirm.
        guard !state.busy else { return }
        var next = currentState
        next.busy = true
        setState(next)
        let since = Date()
        optimisticBusySince = since
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyConfirmWindow) { [weak self] in
            guard let self, self.optimisticBusySince == since else { return }
            self.optimisticBusySince = nil
            var next = self.currentState
            next.busy = false
            self.setState(next)
            self.dropUnechoedPrompts()
        }
    }

    /// Stand-in rows whose prompt the host has, by now, run or refused: once it is idle
    /// with nothing queued, any left will never be echoed.
    private func dropUnechoedPrompts() {
        guard outbox.isEmpty, connection == .attached, !state.busy, state.queuedPrompts.isEmpty else { return }
        // The echo comes over the transcript's own connection, which may lag this one.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.outbox.isEmpty, !self.state.busy, self.state.queuedPrompts.isEmpty else { return }
            self.transcript.dropSentLocalPrompts()
        }
    }

    // MARK: What the host sends

    /// Every method `receive` acts on. Transcript calls stream one per delta and are drawn
    /// by the observer connection, so the host never sends them here. Keep in sync with
    /// the `switch` below.
    static let handledNotifications: Set<String> = [
        "state", "session_state", "plan_changed", "aside_changed", "aside_answered",
        "conversation_reset", "host_closed", "session_ended", "flash",
    ]

    func receive(_ method: String, _ args: [Any], _ kwargs: [String: Any]) {
        switch method {
        case "state":
            guard let changes = args.first as? [String: Any] else { return }
            var next = currentState
            next.applyActivity(changes)
            if changes["busy"] != nil { optimisticBusySince = nil }  // The host's own word.
            setState(next)
            if let notice = changes["notice"] as? String, !notice.isEmpty { showToast(notice) }
            if changes["busy"] as? Bool == false {
                dropUnechoedPrompts()
                agentsPolicyRefreshToken &+= 1
            }
        case "flash":
            if let text = args.first as? String, !text.isEmpty { showToast(text) }
        case "session_state":
            guard let session = args.first as? [String: Any] else { return }
            applySessionState(session)
        case "plan_changed":
            var next = currentState
            next.plan = PlanItem.decode(args.first)
            setState(next)
        case "aside_changed", "aside_answered":
            guard !isConductor else { return }
            guard let aside = args.first as? [String: Any], let id = aside["id"] as? String else { return }
            if asides[id] == nil { asideOrder.append(id) }
            asides[id] = aside
            refreshAsideCounts()
            asideChanged(aside, answered: method == "aside_answered")
        case "conversation_reset":
            resumeSessionID = nil
            planDrawerOpen = false
            endPromptEdit()  // Its turn went with the conversation; the text stays as a draft.
            var next = currentState
            next.sessionID = ""
            next.sessionDirectory = ""
            next.turnOutcome = ""
            next.failedAuthProvider = ""
            next.plan = []
            next.context = ""
            setState(next)
            let queuedAfterReset = pendingPromptAfterReset
            pendingPromptAfterReset = nil
            if isConductor && queuedAfterReset == nil && outbox.isEmpty {
                hasSentInput = false
                transcript.clearForConversationReset()
            }
            onConversationReset?()
            onSessionReported?(nil, hostID)
            if let queuedAfterReset, !queuedAfterReset.isEmpty {
                _ = submitPrompt(queuedAfterReset)
            }
        case "host_closed":
            successor = (args.first as? String).flatMap { $0.isEmpty ? nil : $0 }
            // Hosts on older code send only the successor.
            hostClosingOnRequest = args.count > 1 && (args[1] as? Bool) == true
        case "session_ended":
            onCloseRequested?()
        default:
            break  // Transcript calls: the observer connection draws them.
        }
    }

    private func applySessionState(_ session: [String: Any]) {
        sessionState = session
        let before = state.sessionID
        let previousModel = state.model
        let previousRateLimitFallbackFrom = state.rateLimitFallbackFrom
        let previousServedModel = state.servedModel
        let previousTeam = state.team
        let previousEffort = state.effort
        let previousContext = state.context
        let previousMCP = state.mcp
        var next = currentState
        next.applySession(session)
        if isConductor { next.team = nil }
        // Preserve disk-seeded metadata while the host is still running startup_pending
        // (and preserve pending/in-flight model/effort picks until the host applies them).
        if next.startupPending {
            if next.model.isEmpty { next.model = previousModel }
            if next.rateLimitFallbackFrom.isEmpty,
               !previousRateLimitFallbackFrom.isEmpty,
               next.model == previousModel {
                next.rateLimitFallbackFrom = previousRateLimitFallbackFrom
            }
            if next.servedModel.isEmpty, next.model == previousModel {
                next.servedModel = previousServedModel
            }
            if !isConductor,
               next.team == nil,
               let previousTeam,
               next.model == previousModel {
                next.team = previousTeam
            }
            // `controller.current_effort()` returns `"default"` while `agent is None`;
            // keep the disk-seeded effort until runtime initialization completes.
            if !previousEffort.isEmpty, next.effort != "n/a",
               next.effort.isEmpty || next.effort == "default" {
                next.effort = previousEffort
            }
            if next.context.isEmpty { next.context = previousContext }
            // `controller.mcp_servers.state()` reports `available: false` while `runtime.mcp is None`.
            if let previousMCP, next.mcp == nil || next.mcp?.available == false {
                next.mcp = previousMCP
            }
        }
        if let pendingModel, !pendingModel.isEmpty {
            let resolved = resolveModelChoice(pendingModel)
            next.model = resolved.model
            next.team = isConductor ? nil : resolved.team
            next.auto = pendingModel == AutoPickInfo.spec ? .undecided : nil
            next.rateLimitFallbackFrom = ""
            next.servedModel = ""
        } else if let awaiting = awaitingConfigModel {
            let modelMatches = awaiting == AutoPickInfo.spec
                ? next.auto != nil : next.model == awaiting || next.team?.spec == awaiting
            let teamMatches: Bool
            if let expectedTeam = awaitingConfigTeam {
                if let expectedTeam {
                    teamMatches = next.team == expectedTeam
                } else if awaiting.hasPrefix("team:") {
                    teamMatches = next.team?.spec == awaiting
                } else {
                    teamMatches = next.team == nil
                }
            } else {
                teamMatches = true
            }
            if !next.startupPending && modelMatches && teamMatches && next.rateLimitFallbackFrom.isEmpty {
                awaitingConfigModel = nil
                awaitingConfigTeam = nil
            } else {
                next.model = awaiting
                next.auto = awaiting == AutoPickInfo.spec ? .undecided : nil
                if let expectedTeam = awaitingConfigTeam {
                    next.team = isConductor ? nil : expectedTeam
                }
                next.rateLimitFallbackFrom = ""
                next.servedModel = ""
            }
        }
        if let pendingEffort, !pendingEffort.isEmpty {
            next.effort = pendingEffort
        } else if let awaiting = awaitingConfigEffort {
            if !next.startupPending && next.effort.lowercased() == awaiting {
                awaitingConfigEffort = nil
            } else {
                next.effort = awaiting
            }
        }
        if awaitingConfigModel == nil && awaitingConfigEffort == nil {
            awaitingConfigClearWork?.cancel()
            awaitingConfigClearWork = nil
        }
        setState(next)
        agentsPolicyRefreshToken &+= 1
        catalogChanged(session)
        onSessionState?(session)
        if next.sessionID != before, !next.sessionID.isEmpty {
            pendingFork = nil
            pendingTaskID = nil
            resumeSessionID = next.sessionID
            onSessionReported?(next.sessionID, hostID)
        }
    }

    /// The strip's /btw counts, after `asides` changed.
    func refreshAsideCounts() {
        var next = currentState
        next.applyAsides(asides)
        setState(next)
        let count = Self.threads(asideList).count
        if btwThreadCount != count { btwThreadCount = count }
    }

    /// Mounted views of this session and whether each is on screen. While none is, the
    /// host merges streamed deltas (`pcode.stream_coalesce`); a host too old to know
    /// `viewing` ignores it.
    private var viewers: [UUID: Bool] = [:]
    private var sentViewing: Bool?

    var isViewed: Bool { viewers.values.contains(true) }

    /// Report one view's visibility; nil when it goes away.
    func setViewer(_ id: UUID, visible: Bool?) {
        if viewers[id] == visible { return }
        viewers[id] = visible
        syncViewing()
    }

    private func syncViewing() {
        let viewed = isViewed
        guard connection == .attached, let client, sentViewing != viewed else { return }
        sentViewing = viewed
        client.notify("viewing", [viewed])
    }

    /// A host intent, sent only while attached (dropped otherwise).
    func sendIntent(_ method: String, _ args: [Any]) {
        guard connection == .attached else { return }
        client?.notify(method, args)
    }

    /// A host call that answers; `completion` runs on main. Asked before the host attached,
    /// it waits for it (whether the host is up yet is not the caller's business), and fails
    /// only if the host never comes.
    func request(_ method: String, _ args: [Any], completion: @escaping (Any?, String?) -> Void) {
        guard let client, connection == .attached else {
            if stopped { return completion(nil, Self.closedMessage) }
            if case .failed(let message) = connection { return completion(nil, message) }
            waitingRequests.append((method, args, completion))
            return
        }
        client.request(method, args) { result, error in DispatchQueue.main.async { completion(result, error) } }
    }

    /// Requests made before the host attached, sent by `flushOutbox`.
    private var waitingRequests: [(String, [Any], (Any?, String?) -> Void)] = []

    private func failWaitingRequests(_ message: String) {
        let asked = waitingRequests
        waitingRequests.removeAll()
        for (_, _, completion) in asked { completion(nil, message) }
    }

    /// Mark the host connection attached without a socket, for tests that feed `receive`.
    func attachForTesting() { connection = .attached }
    func failForTesting(_ message: String) { connection = .failed(message) }

    private func setState(_ next: HostClientState) {
        guard next != currentState else { return }
        let visibleBefore = composerStatus
        heldState = next
        updatePhaseClock()
        if next == state {
            heldState = nil
            return
        }
        // A new tool target while the strip shows its debounced phase, say: nothing an
        // observer reads changed, so don't redraw every view of this session for it.
        if Self.onlyHiddenStatusDiffers(state, next), composerStatus == visibleBefore { return }
        heldState = nil
        state = next
    }

    /// Whether `next` differs from `published` only in the host's raw `status` text, in a
    /// way none of the values derived from it (`isOnlyEnablingMCPDefaults`,
    /// `isOnlyMCPWork`) notice. The phase it feeds is checked by the caller through
    /// `composerStatus`, which is how every view reads it.
    static func onlyHiddenStatusDiffers(_ published: HostClientState, _ next: HostClientState) -> Bool {
        guard next.status != published.status else { return false }
        var sameStatus = next
        sameStatus.status = published.status
        return sameStatus == published
            && next.isOnlyEnablingMCPDefaults == published.isOnlyEnablingMCPDefaults
            && next.isOnlyMCPWork == published.isOnlyMCPWork
    }

    // MARK: What the user does

    /// Enter: send `raw` the way the terminal editor would. Returns whether it was taken
    /// (the composer clears itself then).
    @discardableResult
    func submit(_ raw: String, interrupt: Bool = false) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let failedConnection: Bool
        if case .failed = connection { failedConnection = true } else { failedConnection = false }
        if isConductor,
           !failedConnection,
           case .action(.newSession) = NativeCommands.route(for: text)
        {
            if isBusy {
                showToast("Wait for Conductor to finish or press Ctrl+C before starting a new conversation.")
                return false
            }
            if !state.startupError.isEmpty {
                showToast("Fix the startup error before starting a new conversation.")
                return false
            }
        }
        if isConductor, Self.isBtwCommand(text) {
            showToast("/btw is not supported in Conductor.")
            return false
        }
        if pendingPromptAfterReset != nil {
            showToast("Starting a new conversation — wait a moment or press Ctrl+C.")
            return false
        }
        if ModelComparison.isPrompt(text, catalog: completion.catalog) {
            if isComparing, let onCompare { return onCompare(text) }
            comparedModels = []
        }
        pendingPromptAfterReset = nil
        noteUserSubmit(
            isPrompt: (!text.hasPrefix("/") || Self.isPathPrompt(text, catalog: completion.catalog))
                && !Self.isShellCommand(text))
        if Self.isBareBtw(text) {
            // Without a host yet there is nothing to show; queued, the host would only refuse.
            openBtw(focusInput: true)
            return true
        }
        if text.hasPrefix("/"), !Self.isPathPrompt(text, catalog: completion.catalog) {
            switch completion.catalog.handling(for: text) {
            case .session: send(.command(text))
            case .terminal, .native: HostRequests.runTerminalCommand(text, session: self, client: client)
            }
            return true
        }
        let mode: String
        if Self.isShellCommand(text) {
            mode = "shell"
        } else {
            mode = interrupt ? "interrupt" : nextSendMode
            if sendModeOnce != nil { sendModeOnce = nil }
        }
        send(.submit(text: text, mode: mode))
        return true
    }

    /// Send a session slash command directly to the main conversation (bypassing `/btw`).
    func sendSessionCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pendingPromptAfterReset = nil
        noteUserSubmit(isPrompt: false)
        send(.command(trimmed))
    }

    /// A `/continue` was just sent and the host has yet to show its turn. Not optimistic
    /// `busy`: one the host refuses would then read as a turn that ran and failed again.
    @Published private var continueSent = false

    /// Whether a `/continue` waits for the host to attach, or for its answer.
    var continueWaiting: Bool {
        continueSent || outbox.contains(.command("/continue"))
    }

    /// Continue the failed turn, once however often it is clicked: the notice with the
    /// button goes at once, and returns if no turn has started shortly after.
    func continueFailedTurn() {
        guard !continueWaiting, !state.hasActiveTurn else { return }
        sendSessionCommand("/continue")
        guard client != nil, connection == .attached else { return }
        continueSent = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.continueSent = false }
    }

    /// Reset the conversation with `/new`, then submit `rawPrompt` once the host confirms
    /// `conversation_reset` so `/new` never races with `IDLE_COMMANDS`.
    func resetConversationAndSubmit(_ rawPrompt: String) {
        let text = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        sendSessionCommand("/new")
        if !text.isEmpty {
            pendingPromptAfterReset = text
        }
    }

    /// Send a literal prompt (for example, from a task card) directly to the model without
    /// `/btw` interception, slash-command routing, or `!shell` execution.
    @discardableResult
    func submitPrompt(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        pendingPromptAfterReset = nil
        noteUserSubmit()
        let mode = nextSendMode
        if sendModeOnce != nil { sendModeOnce = nil }
        send(.submit(text: text, mode: mode))
        return true
    }

    /// A prompt that starts with an absolute path (`/tmp/shot.png what is this?`, as
    /// `/paste-image` into an empty composer leaves), not a command: its first word is
    /// no command the catalog knows and holds another `/`.
    static func isPathPrompt(_ text: String, catalog: CommandCatalog) -> Bool {
        guard let first = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init),
              first.hasPrefix("/"), first.dropFirst().contains("/") else { return false }
        return catalog.find(first) == nil
    }

    /// `pcode.shell_mode.shell_command`: `!cmd`, but not `!` alone or `!!`.
    static func isShellCommand(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("!") else { return false }
        let command = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
        return !command.isEmpty && !command.hasPrefix("!")
    }

    /// A prompt always ends a blank pane (`hasSentInput`); a command only if it has
    /// `marksSent` and waits for the host, since one sent to an attached host shows
    /// its effect (a turn, transcript rows) on its own.
    func send(_ item: Outgoing) {
        // Even a command with no transcript row can have side effects in this checkout.
        if item.marksSent && !checkoutLocked { checkoutLocked = true }
        let attached = client != nil && connection == .attached
        if item.marksSent, !hasSentInput {
            switch item {
            case .submit: hasSentInput = true
            case .command: if !attached { hasSentInput = true }
            }
        }
        if let client, connection == .attached {
            if case .submit(let text, _) = item, state.startupPending || !state.hasActiveTurn {
                // It starts a turn rather than joining one, but the host lists it as
                // pending (tagged with the send mode, so usually "steering") until its
                // agent is up or its loop picks it up. Show it as the message it is, the
                // way one sent before attach shows, so it doesn't flash as a floating
                // pending bubble first; the stand-in hides it from that overlay.
                transcript.showLocalPrompt(text)
                transcript.markLocalPromptsSent()
            }
            deliver(item, to: client)
            return
        }
        // Commands wait silently too: when the host is up is not the user's concern.
        outbox.append(item)
        if case .submit(let text, _) = item { transcript.showLocalPrompt(text) }
        updatePhaseClock()
        // Nothing else would bring a failed host back: sending is asking for it.
        if item.marksSent, !hostRefused, case .failed = connection { triggerManualReopen() }
    }

    /// Withdraw a sent message no model has yet. `completion` gets how it was sent, or nil
    /// if it is too late; `error` says the host could not be asked.
    func takeBack(_ text: String, completion: @escaping (_ mode: String?, _ error: String?) -> Void) {
        for index in outbox.indices.reversed() {
            guard case .submit(text, let mode) = outbox[index] else { continue }
            outbox.remove(at: index)
            transcript.dropLocalPrompt(text)
            updatePhaseClock()
            return completion(mode, nil)
        }
        request("take_back", [text]) { [weak self] result, error in
            let mode = result as? String
            if mode != nil { self?.transcript.dropLocalPrompt(text) }
            completion(mode, error)
        }
    }

    /// How a prompt names this pane: its session's title, else its folder.
    var paneLabel: String {
        if isConductor { return "Conductor" }
        let folder = (directory as NSString).lastPathComponent
        return state.sessionTitle.isEmpty ? "the session in \(folder)" : "“\(state.sessionTitle)” (\(folder))"
    }

    /// Whether Ctrl+C on an empty composer has something to interrupt.
    var isBusy: Bool { state.busy || !outbox.isEmpty || pendingPromptAfterReset != nil }

    /// A turn is running: busy, but not just connecting default MCP servers at startup
    /// (as the Stop button tells them apart). Also determines the editor placeholder.
    /// Without a host there is none, whatever is still queued for the next one.
    var isTurnRunning: Bool {
        if case .failed = connection { return false }
        return isBusy && !state.isOnlyEnablingMCPDefaults
    }

    /// Ctrl+C with nothing typed: stop the turn and clear the queue.
    func cancel() {
        let hadPendingReset = pendingPromptAfterReset != nil
        pendingPromptAfterReset = nil
        resolveApproval(.cancel)
        if let client, connection == .attached {
            client.notify("cancel")
            return
        }
        if !outbox.isEmpty {
            let count = outbox.count
            outbox.removeAll()
            transcript.dropLocalPrompts()
            showToast("Cleared \(count) queued message\(count == 1 ? "" : "s").")
            updatePhaseClock()
        } else if hadPendingReset {
            showToast("Cancelled pending new conversation.")
            updatePhaseClock()
        }
    }

    /// The mode the next prompt goes with: a toggle pick, else the saved default.
    var nextSendMode: String { sendModeOnce ?? sendMode }

    /// Ctrl+S or a click on the strip's pill: the next send only, as `cycle_send_mode`.
    func cycleSendMode() {
        selectSendMode(SendMode(named: nextSendMode).next(in: SendMode.allCases).rawValue)
    }

    /// Picks the mode of the next send only; the saved default comes back after it.
    func selectSendMode(_ mode: String) {
        sendModeOnce = mode == sendMode ? nil : mode
        updatePhaseClock()
    }

    /// Submit whatever is currently typed in the composer (used by the Send button).
    func submitCurrentDraft() {
        _ = perform(.submit)
        focus()
    }

    /// Open the native model chooser. Uses the locally cached model list immediately
    /// (both before host attach and once live) so ⌘L and clicking the model pill never
    /// wait on a host round trip; falls back to `/model` only if no cached list exists.
    func openModelPicker() {
        if let open = modelPopover {
            open.cancel()
            return
        }
        if revealComposerIfHiddenFor(.model) { return }
        guard modelPicker == nil, !justDismissed(files: false) else { return }
        let choices = cachedModelChoices()
        if connection != .attached || state.startupPending || !choices.isEmpty {
            openLocalModelPicker(models: choices)
            return
        }
        // Opening a picker sends nothing the user wrote: a blank pane stays blank.
        send(.command("/model", marksSent: false))
    }

    /// Configured model teams: disk `teams.json` when present (so teams added, edited,
    /// or removed in Settings appear immediately in ⌘L), else live `session_state["teams"]`
    /// when ready, else `CatalogStore`'s cached snapshot.
    func cachedTeams() -> [ModelTeamInfo] {
        if let disk = loadDiskTeams() {
            return disk
        }
        if connection == .attached, !state.startupPending, sessionState.keys.contains("teams") {
            return ModelTeamInfo.decodeList(sessionState["teams"])
        }
        if !state.teams.isEmpty {
            return state.teams
        }
        return completion.catalog.snapshot.teams
    }

    /// Resolve a picker choice (`team:NAME` or plain model) into optimistic `(model, team)`.
    /// Auto stays `auto` until the host says what it chose.
    private func resolveModelChoice(_ choice: String) -> (model: String, team: ModelTeamInfo?) {
        if !isConductor, choice.hasPrefix("team:") {
            let name = String(choice.dropFirst("team:".count))
            let team = cachedTeams().first { $0.name == name }
                ?? (state.team?.name == name ? state.team : nil)
            return (team?.lead ?? choice, team)
        }
        return (choice, nil)
    }

    /// Model suggestions currently available locally: live `session_state` when ready,
    /// else `CatalogStore`'s cached snapshot (per-workspace or global fallback).
    func cachedModelChoices() -> [String] {
        var models: [String]
        if connection == .attached, !state.startupPending,
           let live = sessionState["models"] as? [String], !live.isEmpty {
            models = live
        } else {
            models = completion.catalog.snapshot.models
        }
        if isConductor {
            models.removeAll { $0.hasPrefix("team:") || $0 == AutoPickInfo.spec }
            if !state.model.isEmpty, !models.contains(state.model) {
                models.insert(state.model, at: 0)
            }
            return models
        }
        let teams = cachedTeams()
        models.removeAll { $0.hasPrefix("team:") }
        let teamSpecs = teams.map(\.spec)
        if !teamSpecs.isEmpty {
            models.insert(contentsOf: teamSpecs, at: 0)
        }
        if let activeTeam = state.team {
            if !models.contains(activeTeam.spec) {
                models.insert(activeTeam.spec, at: 0)
            }
            if !state.model.isEmpty, !models.contains(state.model) {
                models.append(state.model)
            }
        } else if !state.model.isEmpty, state.model != AutoPickInfo.spec, !models.contains(state.model) {
            models.insert(state.model, at: 0)
        }
        if cachedAutoChoice != nil { models.insert(AutoPickInfo.spec, at: 0) }
        return models
    }

    private func openLocalModelPicker(models: [String]) {
        let current = modelChoice.isEmpty ? nil : modelChoice
        var teams = isConductor ? [] : cachedTeams()
        if !isConductor, let activeTeam = state.team,
           !teams.contains(where: { $0.name == activeTeam.name }) {
            teams.append(activeTeam)
        }
        cancelWithoutRefocus(modelPicker)
        modelPicker = NativeCommands.chooseModel(
            values: models,
            providers: NativeCommands.modelProviders(models, includeTeams: !isConductor),
            current: current,
            teams: teams,
            auto: cachedAutoChoice,
            context: .live(session: self, client: client)
        ) { [weak self] choice in
            guard let self else { return }
            self.modelPicker = nil
            guard let choice, !choice.isEmpty else { return }
            self.selectModel(choice)
        }
    }

    /// Apply a chosen model immediately (optimistically updating model + effort pills)
    /// and deliver `/model <choice>` now if attached, or ahead of `outbox` on attach.
    func selectModel(_ rawModel: String, persistConductorModel: Bool = true) {
        let choice = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !choice.isEmpty else { return }
        if isConductor && (choice.hasPrefix("team:") || choice == AutoPickInfo.spec) { return }
        let currentChoice = modelChoice
        let resolved = resolveModelChoice(choice)
        let teamDefinitionChanged = resolved.team != state.team || resolved.model != state.model
        guard choice != currentChoice || teamDefinitionChanged || !state.startupError.isEmpty || !state.rateLimitFallbackFrom.isEmpty else {
            if savesPick { saveForNewSessions(.lead) }
            return
        }
        if choice == AutoPickInfo.spec, state.auto != nil, let client, connection == .attached,
           !state.startupPending, state.startupError.isEmpty {
            // Picking again often gives the same model, which the host has no news to send
            // about: leave what shows until it does.
            deliver(.command("/model auto\(savesPick ? " --save" : "")", marksSent: false), to: client)
            return
        }
        var next = currentState
        next.model = resolved.model
        next.team = isConductor ? nil : resolved.team
        next.auto = choice == AutoPickInfo.spec ? .undecided : nil
        next.rateLimitFallbackFrom = ""
        next.servedModel = ""
        if isConductor {
            let ownEffort = Conductor.loadEffort()
            next.effort = SessionSeed.supportsEffort(model: next.model) ? ownEffort : "n/a"
            if persistConductorModel {
                Conductor.saveModel(choice)
            }
        } else {
            next.effort = SessionSeed.effort(
                forModel: next.model,
                workspace: directory,
                projectPath: projectPath
            )
        }
        selectedModel = choice
        selectedEffort = nil
        pendingEffort = nil
        awaitingConfigEffort = nil
        setState(next)
        if let client, connection == .attached {
            pendingModel = nil
            // Auto reads what the subscriptions have left before the host can say more.
            if state.startupPending || choice == AutoPickInfo.spec {
                holdAwaitingConfig(model: resolved.model, team: next.team, trackTeam: true)
            } else {
                awaitingConfigModel = nil
                awaitingConfigTeam = nil
            }
            deliver(.command("/model \(choice)\(savesPick ? " --save" : "")", marksSent: false), to: client)
        } else {
            pendingModel = choice
            if savesPick { pendingSavedModel = choice }
        }
    }

    /// Close the model popover from outside it: cancelled (the host hears nil), and the
    /// keyboard stays wherever the user went.
    func dismissModelPopover() {
        guard let open = modelPopover else { return }
        modelPopoverDismissedAt = Date()
        cancelWithoutRefocus(open)
    }

    /// The `@` file popover's, as `dismissModelPopover`.
    func dismissFilePicker() {
        guard let open = filePicker else { return }
        filePopoverDismissedAt = Date()
        cancelWithoutRefocus(open)
    }

    func cancelWithoutRefocus(_ picker: TerminalPicker?) {
        popoverRefocuses = false
        picker?.cancel()
        popoverRefocuses = true
    }

    /// Too soon after a popover closed from outside to open it again: the click
    /// that closed it was on its own pill.
    func justDismissed(files: Bool) -> Bool {
        Date().timeIntervalSince(files ? filePopoverDismissedAt : modelPopoverDismissedAt) < 0.3
    }

    /// Show or hide thinking in the transcript, as bare `/show-thinking` does.
    func toggleThinking() {
        HostRequests.runTerminalCommand("/show-thinking", session: self, client: client)
    }

    /// Ordinary effort levels shared with saved preferences and `/btw` targets.
    static let effortLevels = ["default", "low", "medium", "high", "xhigh"]
    /// Ordered levels stepped by `adjustEffort` (mirrors `controller.adjust_effort`:
    /// `"default"` steps from index 1 / `"medium"` and clamps at the ends without wrapping).
    static let steppedEffortLevels = ["low", "medium", "high", "xhigh"]

    /// Set the session's thinking effort level via `/effort <level>`.
    /// Before host attach (or while `startup_pending`), updates optimistically and queues
    /// `/effort <level>`; once attached and booted, sends immediately and reconciles from `session_state`.
    func setEffort(_ level: String) {
        let normalized = level.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "persistent" {
            // Session-only, even in the conductor. Never write it as a default.
            guard SessionSeed.supportsPersistentEffort(model: state.model) else { return }
        } else if !Self.effortLevels.contains(normalized) {
            return
        } else if isConductor {
            Conductor.saveEffort(normalized)
        }
        if let client, connection == .attached, !state.startupPending {
            selectedEffort = normalized
            pendingEffort = nil
            awaitingConfigEffort = nil
            deliver(.command("/effort \(normalized)", marksSent: false), to: client)
        } else {
            guard SessionMetadataDisplay.normalizedEffort(state.effort) != nil else { return }
            selectedEffort = normalized
            var next = currentState
            next.effort = normalized
            setState(next)
            if let client, connection == .attached {
                // Host is attached but still in `startup_pending`: route via `/effort` command queue
                // so it executes as soon as `initialize_runtime()` finishes.
                pendingEffort = nil
                holdAwaitingConfig(effort: normalized)
                deliver(.command("/effort \(normalized)", marksSent: false), to: client)
            } else {
                pendingEffort = normalized
            }
        }
    }

    /// Step thinking effort up (`+1`) or down (`-1`), matching the terminal's Ctrl+N / Ctrl+P.
    func adjustEffort(_ direction: Int) {
        guard direction != 0 else { return }
        let step = direction > 0 ? 1 : -1
        if let client, connection == .attached, !state.startupPending {
            client.notify("adjust_effort", [step])
        } else {
            guard let current = SessionMetadataDisplay.normalizedEffort(state.effort)?.lowercased() else { return }
            // Persistent requires explicit opt-in. Stepping down leaves it at XHigh.
            if current == "persistent" {
                if step < 0 { setEffort("xhigh") }
                return
            }
            let idx = Self.steppedEffortLevels.firstIndex(of: current) ?? 1
            let nextIdx = min(max(idx + step, 0), Self.steppedEffortLevels.count - 1)
            let target = Self.steppedEffortLevels[nextIdx]
            guard target != current else { return }
            setEffort(target)
        }
    }

    /// Current per-session sandbox state (live from the host once attached).
    var sandboxState: SandboxState {
        state.sandbox ?? initialSandbox
    }

    /// Current per-session MCP state (live from the host once attached).
    var mcpState: MCPState {
        state.mcp ?? MCPState()
    }

    /// Enable or disable one MCP server for this session without transcript clutter.
    func setMCPEnabled(_ name: String, enabled: Bool) {
        guard let client, connection == .attached else { return }
        client.notify("set_mcp_enabled", [name, enabled])
    }

    /// Persist a server's default-on state for future sessions.
    func setMCPDefault(_ name: String, enabled: Bool) {
        guard let client, connection == .attached else { return }
        client.notify("set_mcp_default", [name, enabled])
    }

    /// Sign out and disable an OAuth MCP server.
    func logoutMCP(_ name: String) {
        guard let client, connection == .attached else { return }
        client.notify("mcp_logout", [name])
    }

    /// Enable every configured MCP server not already active in this session.
    func enableAllMCP() {
        guard let client, connection == .attached else { return }
        client.notify("enable_all_mcp", [])
    }

    /// Cancel only in-flight MCP work without interrupting any running model turn.
    func cancelMCP() {
        guard let client, connection == .attached else { return }
        client.notify("cancel_mcp", [])
    }

    /// Stop background auto-continue after the user dismisses an auth-failure notice.
    func dismissAuthRetry() {
        guard let client, connection == .attached else { return }
        client.notify("dismiss_auth_retry", [])
    }

    /// Toggle the filesystem/credential sandbox for this session only.
    func setSandboxEnabled(_ enabled: Bool) {
        let current = sandboxState
        if current.locked && !enabled { return }
        selectedSandbox = enabled
        var optimistic = current
        optimistic.enabled = enabled
        var next = currentState
        next.sandbox = optimistic
        setState(next)
        if let client, connection == .attached {
            pendingSandboxEnabled = nil
            client.notify("set_sandbox", [enabled])
        } else {
            pendingSandboxEnabled = enabled
        }
    }

    /// Persist the default sandbox mode for new sessions.
    func setSandboxDefault(_ enabled: Bool) {
        var optimistic = sandboxState
        optimistic.defaultEnabled = enabled
        var next = currentState
        next.sandbox = optimistic
        setState(next)
        if let client, connection == .attached {
            pendingSandboxDefault = nil
            client.notify("set_sandbox_default", [enabled])
        } else {
            pendingSandboxDefault = enabled
        }
    }

    /// Update the published Vi mode indicator when the editor enables, disables, or changes Vi mode.
    func setViMode(_ mode: ViEngine.Mode?) {
        if viMode != mode { viMode = mode }
    }

    /// Clear a leader hint toast when the pending leader sequence is cancelled.
    func dismissLeaderToast() {
        guard toast?.hasPrefix("Leader:") == true else { return }
        toastWork?.cancel()
        toast = nil
    }

    /// Canonical absolute path matching `pcode.sandbox.real` (`~` expanded, symlinks resolved).
    static func canonicalSandboxPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Candidate project keys for this session in `sandbox.json["projects"]`, matching
    /// Python's `pcode.sandbox.project_key` (git main checkout root or session workspace).
    private func sandboxProjectKeys() -> Set<String> {
        var keys = Set<String>()
        let fm = FileManager.default
        for raw in [projectPath, state.workspace, directory].compactMap({ $0 }) where !raw.isEmpty {
            let canonical = Self.canonicalSandboxPath(raw)
            keys.insert(canonical)
            if let range = canonical.range(of: "/.worktrees/") {
                let mainCheckout = String(canonical[..<range.lowerBound])
                if !mainCheckout.isEmpty { keys.insert(Self.canonicalSandboxPath(mainCheckout)) }
            }
            // Walk up to the enclosing git repo root (and resolve linked-worktree `.git` files)
            // so sessions opened in subdirectories or external worktrees match `repo_scope`.
            var probe = URL(fileURLWithPath: canonical)
            for _ in 0..<12 {
                let dotGit = probe.appendingPathComponent(".git")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                    keys.insert(Self.canonicalSandboxPath(probe.path))
                    if !isDir.boolValue,
                       let text = try? String(contentsOf: dotGit, encoding: .utf8),
                       let line = text.split(whereSeparator: \.isNewline).first,
                       line.hasPrefix("gitdir:")
                    {
                        let rawGitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                        let gitDirURL = rawGitDir.hasPrefix("/")
                            ? URL(fileURLWithPath: rawGitDir)
                            : probe.appendingPathComponent(rawGitDir)
                        let resolved = gitDirURL.resolvingSymlinksInPath().standardizedFileURL.path
                        if let wtRange = resolved.range(of: "/.git/worktrees/") {
                            let mainRoot = String(resolved[..<wtRange.lowerBound])
                            if !mainRoot.isEmpty { keys.insert(Self.canonicalSandboxPath(mainRoot)) }
                        }
                    }
                    break
                }
                let parent = probe.deletingLastPathComponent()
                if parent.path == probe.path { break }
                probe = parent
            }
        }
        return keys
    }

    /// Revoke a persistent (`project` or `global`) write grant from `sandbox.json` and update
    /// live sandbox state immediately. `pcode.sandbox` reloads `sandbox.json` on every tool call.
    /// Session-only grants live in host memory and cannot be revoked here without a restart.
    @discardableResult
    func revokeSandboxWrite(
        _ path: String,
        scope: SandboxGrantScope,
        configURL: URL? = nil
    ) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, scope != .session, !sandboxState.locked else { return false }

        let targetURL: URL
        if let configURL {
            targetURL = configURL
        } else if !sandboxState.configPath.isEmpty {
            targetURL = URL(fileURLWithPath: sandboxState.configPath)
        } else {
            targetURL = Preferences.url()
                .deletingLastPathComponent()
                .appendingPathComponent("sandbox.json")
        }

        let targetCanonical = Self.canonicalSandboxPath(trimmed)
        let projectKeys = sandboxProjectKeys()
        let dir = targetURL.deletingLastPathComponent()
        let lockPath = targetURL.path + ".lock"
        let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { return false }
        defer { Darwin.close(lockFD) }
        var locked = flock(lockFD, LOCK_EX | LOCK_NB) == 0
        if !locked {
            for _ in 0..<15 {
                usleep(10_000)
                if flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                    break
                }
            }
        }
        guard locked else { return false }
        defer { flock(lockFD, LOCK_UN) }

        guard FileManager.default.fileExists(atPath: targetURL.path),
              let existing = try? Data(contentsOf: targetURL),
              var data = try? JSONSerialization.jsonObject(with: existing) as? [String: Any]
        else { return false }

        switch scope {
        case .global:
            guard var write = data["write"] as? [String] else { return false }
            let before = write.count
            write.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
            guard write.count != before else { return false }
            if write.isEmpty {
                data.removeValue(forKey: "write")
            } else {
                data["write"] = write
            }
        case .project:
            guard let projects = data["projects"] as? [String: Any] else { return false }
            var updatedProjects: [String: Any] = [:]
            var removedAny = false
            for (rawKey, rawValue) in projects {
                if projectKeys.contains(Self.canonicalSandboxPath(rawKey)),
                   let entries = rawValue as? [String]
                {
                    let filtered = entries.filter {
                        Self.canonicalSandboxPath($0) != targetCanonical && $0 != trimmed
                    }
                    if filtered.count != entries.count { removedAny = true }
                    if !filtered.isEmpty { updatedProjects[rawKey] = filtered }
                } else {
                    updatedProjects[rawKey] = rawValue
                }
            }
            guard removedAny else { return false }
            if updatedProjects.isEmpty {
                data.removeValue(forKey: "projects")
            } else {
                data["projects"] = updatedProjects
            }
        case .session:
            return false
        }

        guard let encoded = try? JSONSerialization.data(
            withJSONObject: data,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return false }
        var payload = encoded
        payload.append(0x0A)
        let tempURL = dir.appendingPathComponent(".sandbox.\(UUID().uuidString).tmp")
        let tempFD = Darwin.open(tempURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o600)
        guard tempFD >= 0 else { return false }
        let written: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(tempFD, base.advanced(by: offset), remaining)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
                remaining -= n
            }
            return true
        }
        Darwin.close(tempFD)
        guard written, Darwin.rename(tempURL.path, targetURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        var optimistic = sandboxState
        switch scope {
        case .project:
            optimistic.projectGrants.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
        case .global:
            optimistic.globalGrants.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
        case .session:
            break
        }
        let stillGranted = optimistic.sessionGrants.contains { Self.canonicalSandboxPath($0) == targetCanonical }
            || optimistic.projectGrants.contains { Self.canonicalSandboxPath($0) == targetCanonical }
            || optimistic.globalGrants.contains { Self.canonicalSandboxPath($0) == targetCanonical }
        if !stillGranted && !projectKeys.contains(targetCanonical) {
            optimistic.writable.removeAll { Self.canonicalSandboxPath($0) == targetCanonical || $0 == trimmed }
        }
        var next = currentState
        next.sandbox = optimistic
        setState(next)
        showToast("Removed \(scope.label.lowercased()) write access: \(trimmed)")
        return true
    }

    /// Grant write access to an extra path for this session, this project, or globally.
    func allowSandboxWrite(_ path: String, scope: SandboxGrantScope = .session) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let command: String
        switch scope {
        case .session: command = "/allow-writes \(trimmed)"
        case .project: command = "/allow-writes --project \(trimmed)"
        case .global: command = "/allow-writes --global \(trimmed)"
        }
        send(.command(command, marksSent: false))
    }

    /// A stale button must never answer a replacement request.
    func resolveApproval(_ choice: PendingApproval.Choice, id: UUID? = nil) {
        guard let approval = pendingApproval, id == nil || id == approval.id else { return }
        pendingApproval = nil
        approval.resolve(choice)
    }

    /// Refresh coarse draft indicators only when their values actually change.
    func updateDraftIndicators(for text: String) {
        let nonEmpty = BlankPane.hasDraft(text)
        if hasDraft != nonEmpty { hasDraft = nonEmpty }
        let title = nonEmpty ? BlankPane.draftTitle(PromptImages.excerpt(text)) : nil
        if draftTitle.title != title { draftTitle.title = title }
        let mode = ComposerDraftMode.classify(text, catalog: completion.catalog)
        if editorMade { editor.updateCommandColor(for: mode) }
        if draftMode != mode { draftMode = mode }
        let word = mode.isCommand
            ? text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init) : nil
        if draftCommand.word != word { draftCommand.word = word }
    }

    // MARK: Status strip

    private var rawComposerStatus: ComposerStatus {
        let base = currentState.composerStatus(
            sendMode: nextSendMode, sendModeOnce: sendModeOnce != nil,
            activeAgents: activeAgentCount, needsApproval: pendingApproval != nil)
        guard connection != .attached else { return base }
        // Starting or reconnecting shows nothing until a message waits on it: then it is
        // that message's "Starting" phase, and only later ones count as queued.
        let waiting = outbox.filter { if case .submit = $0 { return true } else { return false } }.count
        let quiet: Bool
        switch connection {
        case .starting, .reconnecting: quiet = true
        default: quiet = false
        }
        let busy = !quiet || waiting > 0
        return ComposerStatus(
            busy: busy,
            phase: busy ? Self.phaseLabel(connection) : "",
            sendMode: base.sendMode,
            sendModeOnce: base.sendModeOnce,
            starting: busy,
            steeringPending: 0,
            queued: quiet ? max(0, waiting - 1) : outbox.count,
            jobs: base.jobs,
            btwRunning: base.btwRunning,
            btwReady: base.btwReady,
            cacheNote: "")
    }

    var composerStatus: ComposerStatus {
        let raw = rawComposerStatus
        guard (raw.busy || raw.starting), phaseStabilizer.isActive else { return raw }
        return raw.withPhase(stabilizedPhase)
    }

    static func phaseLabel(_ connection: Connection) -> String {
        switch connection {
        case .starting, .reconnecting: return ComposerStatus.startupPhase
        case .needsTrust: return "Waiting for trust"
        case .attached: return ""
        case .failed: return "Session host failed"
        }
    }

    func setQuietSince(_ since: Date?) {
        if quietSince != since { quietSince = since }
    }

    private func updatePhaseClock(at now: Date = Date()) {
        let raw = rawComposerStatus
        let active = raw.busy || raw.starting
        let delay = phaseStabilizer.update(active: active, phase: raw.phase, at: now)
        applyStabilizedPhase(nextDelay: delay)
        turnClock.update(active: active, state: currentState, at: now)
        if turnStartedAt != turnClock.startedAt { turnStartedAt = turnClock.startedAt }
    }

    private func applyStabilizedPhase(nextDelay: TimeInterval?) {
        if stabilizedPhase != phaseStabilizer.displayedPhase {
            stabilizedPhase = phaseStabilizer.displayedPhase
        }
        if phaseStartedAt != phaseStabilizer.phaseStartedAt {
            phaseStartedAt = phaseStabilizer.phaseStartedAt
        }
        guard !stopped, let delay = nextDelay, let deadline = phaseStabilizer.nextCommitDeadline else {
            phaseStabilizerWork?.cancel()
            phaseStabilizerWork = nil
            phaseStabilizerDeadline = nil
            return
        }
        // Keep the existing timer if the pending transition's deadline did not change.
        if phaseStabilizerWork != nil,
           let scheduled = phaseStabilizerDeadline,
           abs(scheduled.timeIntervalSince(deadline)) < 1e-6 {
            return
        }
        phaseStabilizerWork?.cancel()
        phaseStabilizerDeadline = deadline
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.phaseStabilizerWork = nil
            self.phaseStabilizerDeadline = nil
            let next = self.phaseStabilizer.tick(at: Date())
            self.applyStabilizedPhase(nextDelay: next)
        }
        phaseStabilizerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.001, delay), execute: work)
    }

    /// A brief confirmation above the composer. Left alone, it stays as long as it takes to read.
    func showToast(_ text: String, seconds: TimeInterval? = nil, action: ToastAction? = nil) {
        // One with a button stays long enough to reach it.
        let seconds = seconds ?? (action == nil ? Self.readingTime(text) : 10)
        toastWork?.cancel()
        toastAction = action
        toast = text
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Do what the toast's button offers, and take the toast away.
    func performToastAction() {
        guard let action = toastAction else { return }
        toastWork?.cancel()
        toast = nil
        toastAction = nil
        action.perform()
    }

    static func readingTime(_ text: String) -> TimeInterval { min(max(3, Double(text.count) / 15), 8) }

    /// Give the composer the keyboard, now or as soon as it is mounted.
    func focus() {
        wantsFocus = true
        focusIfWanted()
    }

    /// Drop any deferred focus request (used when passively hovering an unpinned live Peek
    /// so mounting the editor does not steal focus from `selectedPane` and auto-pin Peek).
    func clearPendingFocus() {
        wantsFocus = false
    }

    /// Whether the composer may take the keyboard now; a refusal keeps the request pending
    /// until the next `focus()` or window change. Conductor uses it while its card is parked.
    var canTakeFocus: (() -> Bool)?

    weak var mountedOverview: AgentOverviewState?
    private var isInputCovered: Bool {
        guard let mountedOverview else { return false }
        return MainActor.assumeIsolated {
            mountedOverview.mode == .expanded || mountedOverview.hidesComposerWhenDocked
        }
    }

    /// When the docked sub-agents tray has tucked the main composer away, reveal it first
    /// and defer opening `popover` until `composerCard` mounts its anchor pill.
    func revealComposerIfHiddenFor(_ popover: PendingPopover) -> Bool {
        guard let overview = mountedOverview else { return false }
        let hidden = MainActor.assumeIsolated { overview.hidesComposerWhenDocked }
        guard hidden else { return false }
        MainActor.assumeIsolated { overview.setComposerVisibleWhileDocked(true) }
        pendingPopover = popover
        return true
    }

    private func focusIfWanted() {
        guard wantsFocus else { return }
        // Unlike a parked Conductor, a covered parent must discard the request.
        guard !isInputCovered else { return clearPendingFocus() }
        guard editorMade, let window = editor.textView.window,
              canTakeFocus?() ?? true
        else { return }
        wantsFocus = false
        window.makeFirstResponder(editor.textView)
    }

    // MARK: Keys

    private func perform(_ action: ComposerTextView.Action) -> Bool {
        let textView = editor.textView
        switch action {
        case .submit:
            if !completion.handleReturn(in: textView) { sendDraft() }
            return true
        case .submitToEveryone:
            return onSendToEveryone?() ?? false
        case .interruptSubmit:
            sendDraft(interrupt: true)
            return true
        case .clearOrCancel:
            if textView.cancelPendingVi() {
                return true
            }
            // As the terminal editor: never discard a draft and interrupt in one keypress.
            if promptEdit != nil {
                cancelPromptEdit()
            } else if !textView.string.isEmpty {
                // `drafts.edited`: changed from the entry it was recalled from, so ↑ finds it.
                let unsent = history.edited(current: textView.string)[history.index] != nil
                history.clear(current: textView.string)
                clearDraft(undoable: true)
                let discarded = unsent ? "Input discarded. ↑ brings it back." : "Input discarded."
                showToast(isBusy ? "\(discarded) Ctrl+C again interrupts." : discarded)
            } else if !quotes.isEmpty {
                quotes = []
            } else if isBusy {
                cancel()
            }
            return true
        case .cycleSendMode:
            cycleSendMode()
            return true
        case .newline:
            return false
        case .historyPrevious, .historyNext:
            return recall(action == .historyPrevious ? -1 : 1)
        case .menuPrevious, .menuNext:
            completion.move(action == .menuPrevious ? -1 : 1)
            return true
        case .menuAccept:
            if let row = completion.offered { take(row) }
            return true
        case .menuClose:
            completion.dismiss()
            return true
        case .openFilePicker:
            openFilePicker()
            return true
        case .showPlan:
            // Only with a plan to show.
            togglePlan()
            return true
        case .escape:
            if pendingApproval?.mcpServer != nil {
                resolveApproval(.cancel)
                return true
            }
            if btwCompletion.isOpen {
                btwCompletion.dismiss()
                return true
            }
            if btwDrawer.isOpen {
                closeBtw()
                return true
            }
            if !hasActivePopoverOrMenu, promptEdit != nil {
                cancelPromptEdit()
                return true
            }
            if !hasActivePopoverOrMenu, let onEscape {
                return onEscape()
            }
            return false
        case .nextThread:
            return nextBtwThread()
        case .toggleBtw:
            toggleBtw()
            return true
        case .complete:
            completion.complete(in: textView)
            return true
        }
    }

    /// Send what is typed, with the quotes above it when it can carry them.
    private func sendDraft(interrupt: Bool = false) {
        let text = editor.textView.string
        guard BlankPane.hasDraft(text) else {
            if !quotes.isEmpty { showToast("Type a question about the quote first.") }
            return
        }
        let carriesQuotes = !quotes.isEmpty && Self.canCarryQuotes(text, catalog: completion.catalog)
        isSubmitting = true
        let message = carriesQuotes ? ComposerQuote.prompt(text, about: quotes) : text
        // Before it shows in the transcript, which asks which pictures came with it.
        PromptImages.noteSent(text)
        // Read again: the file may have changed since the lines were picked.
        SentLines.note(draftLines.map { readLines($0.reference) }, with: message)
        let edit = promptEdit
        let sent = edit.map { submitEdit(message, $0, interrupt: interrupt) } ?? submit(message, interrupt: interrupt)
        isSubmitting = false
        guard sent else { return }
        if carriesQuotes { quotes = [] }
        history.send(text)
        noteDictationSent(text)
        clearDraft()
        if edit != nil, let draft = endPromptEdit()?.draft, !draft.isEmpty { editor.replaceText(with: draft) }
    }

    /// Show or hide the plan's drawer (Cmd+Shift+K or meter click).
    func togglePlan() {
        if !state.plan.isEmpty { planToggleToken &+= 1 }
    }
}

/// A child started with `posix_spawn` in a process group of its own (which `Process`
/// cannot do: by the time `setpgid` could run, the child has exec'd), stdout on a
/// pipe, stderr to a file, stdin from /dev/null, and no other descriptor inherited.
final class SpawnedChild {
    let pid: pid_t
    /// The read end of the child's stdout.
    let stdout: Int32
    private(set) var status: Int32?

    init?(argv: [String], environment: [String: String], directory: String, stderrPath: String) {
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { return nil }
        // So a terminal or tool another thread forks meanwhile can't inherit either end.
        // (The child's own stdout is a `dup2`, which clears the flag.)
        for fd in pipeFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, pipeFDs[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, stderrPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_addchdir_np(&actions, directory)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attributes, 0)
        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            cArgs.forEach { free($0) }
            cEnv.forEach { free($0) }
        }
        var child: pid_t = 0
        let result = posix_spawn(&child, argv[0], &actions, &attributes, cArgs, cEnv)
        Darwin.close(pipeFDs[1])
        guard result == 0 else {
            Darwin.close(pipeFDs[0])
            return nil
        }
        pid = child
        stdout = pipeFDs[0]
    }

    /// Whether the child still runs; reaps it once it has exited.
    var isRunning: Bool {
        guard status == nil else { return false }
        var raw: Int32 = 0
        let reaped = waitpid(pid, &raw, WNOHANG)
        if reaped == pid {
            // WIFEXITED / WEXITSTATUS, which Swift does not import.
            status = (raw & 0x7f) == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)
            return false
        }
        return reaped == 0
    }

    func closePipe() {
        Darwin.close(stdout)
        // Reap it later if it outlives us, so it never lingers as a zombie.
        if isRunning {
            let pid = self.pid
            DispatchQueue.global(qos: .utility).async { var raw: Int32 = 0; waitpid(pid, &raw, 0) }
        }
    }
}
