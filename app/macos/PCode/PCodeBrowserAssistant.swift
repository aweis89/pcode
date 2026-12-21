import AppKit
import Combine
import Foundation

// The browser assistant: a projectless agent the user points at their own browser tabs.
// `pcode --browser-assistant` runs the model and speaks newline-delimited JSON on
// stdin/stdout (see src/pcode/browser_assistant.py); this side owns everything the user
// sees and every gate on the page: which tabs a request may touch (captured at Send),
// approval for actions that change a page, and pausing.

/// The tabs one browser-assistant request may use. It authorizes actions only inside
/// `PCodeInspectorBrowserStore.performAssistantAction`'s own call tree (a task-local), and
/// never writes pane consent, so sharing a tab here shares nothing with a session agent.
@MainActor
final class PCodeBrowserAssistantGrant {
    struct PageApprovalToken: Equatable {
        let storeID: UUID
        let trustRevision: Int
        let hostRevision: Int
    }

    /// Unique per-grant owner for tab handoffs, pause waiters, and trust prompts, so
    /// cancelling a request ends only its own work and never collides with a store's pane agent.
    let ownerID = UUID()
    let tabIDs: Set<UUID>
    private(set) var isRevoked = false
    /// Per-tab untrusted host allowed once during this grant only.
    private var pageApproved: [UUID: (key: String, token: PageApprovalToken)] = [:]
    private var revokeHandlers: [UUID: (PCodeBrowserAssistantGrant) -> Void] = [:]

    init(tabIDs: Set<UUID>) {
        self.tabIDs = tabIDs
    }

    func allows(_ id: UUID) -> Bool { !isRevoked && tabIDs.contains(id) }

    func approvedPageHost(for tabID: UUID, matching token: PageApprovalToken) -> String? {
        guard !isRevoked, let entry = pageApproved[tabID], entry.token == token else { return nil }
        return entry.key
    }

    func approvePage(_ key: String, for tabID: UUID, token: PageApprovalToken) {
        guard allows(tabID) else { return }
        pageApproved[tabID] = (key, token)
    }

    /// Registers a per-store cleanup run once when this grant is revoked (or at once if already revoked).
    func registerCleanup(for storeID: UUID, _ handler: @escaping (PCodeBrowserAssistantGrant) -> Void) {
        if isRevoked {
            handler(self)
            return
        }
        guard revokeHandlers[storeID] == nil else { return }
        revokeHandlers[storeID] = handler
    }

    func revoke() {
        guard !isRevoked else { return }
        isRevoked = true
        pageApproved.removeAll()
        let handlers = Array(revokeHandlers.values)
        revokeHandlers.removeAll()
        for handler in handlers { handler(self) }
    }
}

// MARK: - Wire format

/// `pcode --browser-assistant`'s messages (protocol 2). Pure, for tests.
enum PCodeBrowserAssistantWire {
    static let protocolVersion = 2
    /// Oldest backend the app still talks to: protocol 1 lacks `load`, so a resumed or
    /// restarted conversation starts without its earlier messages.
    static let minimumProtocolVersion = 1
    static let loadProtocolVersion = 2

    enum Incoming {
        case ready(protocol: Int, model: String?, error: String?)
        case browserAction(callID: String, turnID: String, action: String, params: [String: Any])
        case textDelta(turnID: String, text: String)
        case toolCall(turnID: String, callID: String, name: String)
        case toolResult(turnID: String, callID: String, ok: Bool, summary: String)
        case done(turnID: String, text: String, cancelled: Bool)
        case error(turnID: String?, message: String)
    }

    static func parse(_ obj: [String: Any]) -> Incoming? {
        func str(_ key: String) -> String? { obj[key] as? String }
        switch str("type") {
        case "ready":
            return .ready(protocol: obj["protocol"] as? Int ?? 0, model: str("model"), error: str("error"))
        case "browser_action":
            guard let call = str("call_id"), let turn = str("turn_id"), let action = str("action") else { return nil }
            let params = obj["params"] as? [String: Any] ?? [:]
            return .browserAction(callID: call, turnID: turn, action: action, params: params)
        case "text_delta":
            guard let turn = str("turn_id"), let text = str("text") else { return nil }
            return .textDelta(turnID: turn, text: text)
        case "tool_call":
            guard let turn = str("turn_id"), let call = str("call_id") else { return nil }
            return .toolCall(turnID: turn, callID: call, name: str("name") ?? "tool")
        case "tool_result":
            guard let turn = str("turn_id"), let call = str("call_id") else { return nil }
            return .toolResult(turnID: turn, callID: call, ok: obj["ok"] as? Bool ?? false, summary: str("summary") ?? "")
        case "done":
            guard let turn = str("turn_id") else { return nil }
            return .done(turnID: turn, text: str("text") ?? "", cancelled: obj["cancelled"] as? Bool ?? false)
        case "error":
            return .error(turnID: str("turn_id"), message: str("message") ?? "The browser assistant failed.")
        default:
            return nil  // From a newer peer: ignored.
        }
    }

    static func send(turnID: String, text: String, tabIDs: [UUID], model: String? = nil) -> [String: Any] {
        ["type": "send", "turn_id": turnID, "text": text, "tab_ids": tabIDs.map(\.uuidString),
         "model": model.map { $0 as Any } ?? NSNull()]
    }

    static func cancel(turnID: String) -> [String: Any] { ["type": "cancel", "turn_id": turnID] }

    static func browserResult(callID: String, result: [String: Any]) -> [String: Any] {
        ["type": "browser_result", "call_id": callID, "result": result]
    }

    /// Replaces the backend's history with a saved conversation's plain text (protocol 2).
    static func load(messages: [[String: String]]) -> [String: Any] { ["type": "load", "messages": messages] }

    static let reset: [String: Any] = ["type": "reset"]
    static let shutdown: [String: Any] = ["type": "shutdown"]

    /// One newline-terminated line, or nil when `object` holds something JSON can't.
    static func encode(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        data.append(0x0A)
        return data
    }

    /// The prompt as sent: the user's text, then any page selection they asked about.
    static func promptText(_ prompt: String, selection: String?) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let selection = selection?.trimmingCharacters(in: .whitespacesAndNewlines), !selection.isEmpty else {
            return trimmed
        }
        let capped = selection.count > maxSelectionCharacters
            ? String(selection.prefix(maxSelectionCharacters)) + "…" : selection
        let quoted = capped.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
        return (trimmed.isEmpty ? "Explain this selection." : trimmed) + "\n\nSelected text on the page:\n" + quoted
    }

    static let maxSelectionCharacters = 4000

    /// A short name for a conversation from its first ask: the user's own question, else a
    /// few words of the selection they asked about. The full prompt stays in the turn.
    static func title(prompt: String, selection: String?) -> String {
        func oneLine(_ text: String?) -> String {
            (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        func capped(_ text: String, _ limit: Int) -> String {
            guard text.count > limit else { return text }
            let cut = text.prefix(limit - 1)
            let word = text[cut.endIndex] == " " ? cut : cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
            return String(word) + "…"
        }
        let question = oneLine(prompt)
        if !question.isEmpty { return capped(question, maxTitleCharacters) }
        let quoted = oneLine(selection)
        if !quoted.isEmpty { return "About “\(capped(quoted, maxQuotedTitleCharacters))”" }
        return "Conversation"
    }

    static let maxTitleCharacters = 45
    static let maxQuotedTitleCharacters = 32
}

// MARK: - Transport

@MainActor
protocol PCodeBrowserAssistantTransport: AnyObject {
    var onMessage: ((PCodeBrowserAssistantWire.Incoming) -> Void)? { get set }
    /// The process ended (not called after `stop()`); the message says why, when known.
    var onExit: ((String?) -> Void)? { get set }
    func start()
    func send(_ message: [String: Any])
    func stop()
}

/// Runs `pcode --browser-assistant` and exchanges lines with it on its stdin/stdout.
@MainActor
final class PCodeBrowserAssistantProcess: PCodeBrowserAssistantTransport {
    var onMessage: ((PCodeBrowserAssistantWire.Incoming) -> Void)?
    var onExit: ((String?) -> Void)?

    private var process: Process?
    private var input: FileHandle?
    private var stopped = false
    private let writer = DispatchQueue(label: "pcode.browser-assistant.writer", qos: .userInitiated)
    /// The tail of stderr, for the message shown when the process dies.
    private var stderrTail = ""

    /// Its own state directory: no project, so no project instructions, worktree or config.
    nonisolated static var workingDirectory: String {
        let base = ProcessInfo.processInfo.environment["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return ((base as NSString).appendingPathComponent("pcode") as NSString).appendingPathComponent("browser-assistant")
    }

    func start() {
        guard process == nil, !stopped else { return }
        let directory = Self.workingDirectory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let base = ProcessInfo.processInfo.environment
            let command: String
            var env: [String: String] = [:]
            if let override = base["PCODE_BROWSER_ASSISTANT_COMMAND"], !override.isEmpty {
                command = override
            } else {
                PCodeWorkspaceMode.awaitLoginShellCache(timeout: 3)
                let launch = PCodeWorkspaceMode.launchConfig(["--browser-assistant"], directory: directory)
                command = launch.command
                env = launch.env
            }
            var environment = base.filter { key, _ in
                !key.hasPrefix("GHOSTTY_")
                    && !["PCODE_EDITOR_ONLY", "PCODE_DOCK", "PCODE_NATIVE_TRANSCRIPT", "TERM_PROGRAM", "PCODE_HOST_ID"].contains(key)
                    && !PCodeProfileStore.credentialEnvKeys.contains(key)
            }
            environment.merge(env.filter { !PCodeProfileStore.credentialEnvKeys.contains($0.key) }) { _, new in new }
            environment.merge(PCodeProfileStore.resolvedEnvironment(forProject: nil)) { _, new in new }
            environment["PCODE_HUSH_LOGIN"] = "1"
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.launch(command: command, environment: environment, directory: directory) }
            }
        }
    }

    private func launch(command: String, environment: [String: String], directory: String) {
        guard process == nil, !stopped else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let lines = LineReader()
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.outputEnded() } }
                return
            }
            guard let objects = lines.read(data) else {
                handle.readabilityHandler = nil
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.fail("The browser assistant sent an oversized message.") } }
                return
            }
            let parsed = objects.compactMap(PCodeBrowserAssistantWire.parse)
            guard !parsed.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    for message in parsed { self.onMessage?(message) }
                }
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.stderrTail = String((self.stderrTail + text).suffix(2000))
                }
            }
        }
        process.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.processExited(status: status) }
            }
        }
        do {
            try process.run()
        } catch {
            fail("Could not start the browser assistant: \(error.localizedDescription)")
            return
        }
        self.process = process
        input = stdin.fileHandleForWriting
    }

    func send(_ message: [String: Any]) {
        guard let input, let data = PCodeBrowserAssistantWire.encode(message) else { return }
        writer.async {
            // A closed pipe (the process died) throws; its exit is reported separately.
            try? input.write(contentsOf: data)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        send(PCodeBrowserAssistantWire.shutdown)
        let process = self.process
        let input = self.input
        self.process = nil
        self.input = nil
        writer.async {
            try? input?.close()
            guard let process else { return }
            // Give it a moment to exit on `shutdown`/EOF, then make sure.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { process.terminate() }
            }
        }
    }

    /// Splits stdout into JSON objects. Only touched from the pipe's handler, one read at a
    /// time; the lock makes that explicit.
    private final class LineReader: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = PCodeLineBuffer()

        /// The complete objects so far, or nil when a line outgrew the limit.
        func read(_ data: Data) -> [[String: Any]]? {
            lock.lock()
            defer { lock.unlock() }
            guard buffer.append(ArraySlice(data)) else { return nil }
            var objects: [[String: Any]] = []
            while let obj = buffer.nextObject() { objects.append(obj) }
            return objects
        }
    }

    private var exitStatus: Int32?
    private var outputClosed = false

    /// Reports the exit only after stdout is drained, so the backend's last `error` or `done`
    /// arrives first. A grandchild can hold stdout open, so don't wait on it for long.
    private func processExited(status: Int32) {
        exitStatus = status
        if outputClosed { reportExit() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated { self?.reportExit() }
        }
    }

    private func outputEnded() {
        outputClosed = true
        if exitStatus != nil { reportExit() }
    }

    private func reportExit() {
        guard !stopped, let status = exitStatus else { return }
        let last = stderrTail.split(separator: "\n").last.map(String.init)
        fail(last ?? "The browser assistant exited (status \(status)).")
    }

    private func fail(_ message: String) {
        guard !stopped else { return }
        stopped = true
        process?.terminate()
        process = nil
        input = nil
        onExit?(message)
    }
}

// MARK: - Model

/// The browser assistant's state for one workspace window: the conversation, the tabs the
/// next request will share, and the approval and pause gates on page actions.
@MainActor
final class PCodeBrowserAssistant: ObservableObject {
    /// A tab as the panel shows it.
    struct TabRef: Identifiable, Equatable {
        let id: UUID
        var title: String
        var host: String
        /// What agents see of the URL (`agentFacingURL`); saved with the conversation.
        var url = ""
        /// The tab's profile lets agents act (Settings › Browser › Profiles). Tabs that don't
        /// are never shared: not their id, and not text selected in them.
        var agentAllowed = true
    }

    struct Step: Identifiable, Equatable {
        let id: String
        var name: String
        var summary: String?
        var ok: Bool?
    }

    enum TurnState: Equatable {
        case running
        case done
        case cancelled
        case failed(String)
    }

    struct Turn: Identifiable, Equatable {
        let id: String
        let prompt: String
        let selection: String?
        let tabs: [TabRef]
        let startedAt: Date
        var answer = ""
        var steps: [Step] = []
        var state: TurnState = .running
        /// Loaded from a saved conversation: display only, its `tabs` are pages, not live tabs.
        var restored = false
    }

    /// One request for an activity list (a sidebar, say): what it's about, where it
    /// stands, and which live tabs it shares. Restored turns aren't activity.
    struct Activity: Identifiable, Equatable {
        enum State: String, Equatable {
            case running, waitingApproval, paused, needsHuman, done, cancelled, failed
        }

        /// The turn id.
        let id: String
        let title: String
        let state: State
        let tabIDs: [UUID]
        let startedAt: Date
    }

    /// A page-changing action waiting for the user.
    struct Approval: Identifiable, Equatable {
        let id: String  // call_id
        let turnID: String
        let action: String
        let tab: TabRef?
        let detail: String
    }

    enum ApprovalChoice {
        /// Run this action only.
        case once
        /// Run this and every later page-changing action of the current request.
        case request
        case deny
    }

    enum Connection: Equatable {
        case idle
        case starting
        case ready(model: String?)
        case failed(String)
    }

    enum ModelSelectionOutcome: Equatable {
        /// Model updated (or unchanged) without resetting the active conversation.
        case applied(model: String?)
        /// Cross-provider switch archived the active conversation and sent `reset` with a warning.
        case startedNewConversation(model: String?, warning: String)
        /// Rejected as invalid or incompatible with Browser Assistant.
        case rejected(String)
    }

    /// Whether the panel is shown. The split view observes and toggles it.
    @Published var isPresented = false
    @Published var draft = ""
    /// Tabs the user explicitly picked for the next request (when not following the current tab).
    @Published var scopedTabIDs: [UUID] = []
    /// Whether the next request shares whatever tab is current at Send. Explicit tabs that
    /// close never fall back to this: the user picks again.
    @Published var followsCurrentTab = true
    /// Page text the user asked about, sent with the next request.
    @Published var selection: String?
    /// The tabs `selection` came from: it is sent only if they are all still shared.
    private var selectionSource: Set<UUID> = []
    @Published private(set) var turns: [Turn] = [] { didSet { refreshActivity() } }
    /// The current conversation's saved record id (`conversations`).
    @Published private(set) var conversationID = UUID()
    /// Pages a resumed conversation used. Shown with Reopen until the next Send: none is
    /// shared again until the user picks a tab.
    @Published private(set) var restoredPages: [PCodeBrowserAssistantPage] = []
    @Published private(set) var pendingApproval: Approval? { didSet { refreshActivity() } }
    @Published private(set) var isPaused = false { didSet { refreshActivity() } }
    /// This window's requests, oldest first; see `Activity`.
    @Published private(set) var activity: [Activity] = []
    @Published private(set) var connection: Connection = .idle
    /// Explicit model override for Browser Assistant (`nil` uses the backend's saved default).
    /// Kept separate from `preferences.json` so session defaults and logins stay untouched.
    @Published private(set) var selectedModel: String?
    /// The saved default model reported by `ready`, if any.
    @Published private(set) var defaultModel: String?
    /// Why the saved default model cannot be used (`ready.error`), if any.
    @Published private(set) var defaultModelError: String?
    /// Warning shown after a cross-provider model switch started a fresh conversation.
    @Published private(set) var modelSwitchWarning: String?
    /// Bumped to move keyboard focus into the prompt field.
    @Published private(set) var focusToken = 0

    static let maxTurns = 50
    static let maxStepsPerTurn = 200
    static let maxAnswerCharacters = 200_000

    /// Actions that only read a page. Everything else in `assistantActions` changes it
    /// and needs the user's approval (once, or for the rest of the request).
    nonisolated static let readOnlyActions: Set<String> = [
        "snapshot", "screenshot", "console_logs", "network", "timeline", "wait_for", "scroll", "scroll_to",
        "hover", "request_human",
        // Not `resize_viewport`: it outlives the request, and Mobile changes the user agent
        // the user's own later browsing in that tab sends.
    ]

    /// A read-only action still needs approval when its params make it change the tab:
    /// `screenshot` with a `viewport` resizes the tab (and may switch its user agent) for
    /// good, the same as `resize_viewport`.
    nonisolated static func needsApproval(_ action: String, params: [String: Any] = [:]) -> Bool {
        if action == "screenshot", let viewport = params["viewport"], !(viewport is NSNull) { return true }
        return !readOnlyActions.contains(action)
    }

    var activeTurnID: String? { turns.last.flatMap { $0.state == .running ? $0.id : nil } }
    var isBusy: Bool { activeTurnID != nil }

    /// Where tabs live: every store whose tabs the user may share, and the tab shown now.
    struct TabSource {
        var stores: () -> [PCodeInspectorBrowserStore]
        var currentTabID: () -> UUID?
    }

    private let source: TabSource
    private let makeTransport: @MainActor () -> PCodeBrowserAssistantTransport
    private var transport: PCodeBrowserAssistantTransport?
    /// Messages written before `ready` arrives.
    private var outbox: [[String: Any]] = []
    private var isReady = false
    private var grant: PCodeBrowserAssistantGrant?
    private var approvedForRequest = false
    /// Page-changing actions behind the one shown in `pendingApproval`.
    // Capture before the pause and approval queues, not when the RPC finally runs.
    private var callEpochs: [String: UUID] = [:]
    private var approvalQueue: [(approval: Approval, params: [String: Any])] = []
    private var pendingParams: [String: Any] = [:]
    /// Actions that arrived while paused, run in order on Resume.
    private var held: [(callID: String, turnID: String, action: String, params: [String: Any])] = []
    private var turnCounter = 0
    /// The backend doesn't hold `turns`' history (resumed, or it restarted): the next Send
    /// loads it first.
    private var needsHistoryLoad = false
    /// The protocol the running backend reported in `ready`.
    private var backendProtocol: Int?
    /// `request_human` calls waiting on the user.
    private var humanWaits: Set<String> = [] { didSet { refreshActivity() } }
    /// The effective model used by the active `turns` conversation, for provider-boundary checks.
    private var conversationModel: String?
    /// A resumed conversation saved without its model: any provider counts as a switch.
    private var conversationModelUnknown = false
    let conversations: PCodeBrowserAssistantConversationStore
    private var terminateObserver: NSObjectProtocol?

    init(
        source: TabSource,
        conversations: PCodeBrowserAssistantConversationStore? = nil,
        makeTransport: @escaping @MainActor () -> PCodeBrowserAssistantTransport = { PCodeBrowserAssistantProcess() }
    ) {
        self.source = source
        self.conversations = conversations ?? .shared
        self.makeTransport = makeTransport
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.persist()
                self?.conversations.flush()
            }
        }
    }

    deinit {
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    // MARK: Entry points

    /// Opens the panel aimed at `tabIDs` (empty: whatever tab is current at Send). Nothing
    /// is read from the tabs until the user sends.
    func ask(tabIDs: [UUID], selection: String? = nil, prompt: String = "") {
        var seen = Set<UUID>()
        let unique = tabIDs.filter { seen.insert($0).inserted }
        followsCurrentTab = unique.isEmpty
        scopedTabIDs = unique.filter { locate($0) != nil }
        let origin = Set(unique.isEmpty ? source.currentTabID().map { [$0] } ?? [] : unique)
        let trimmed = selection?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Text from a tab the assistant may not use stays private.
        let allowed = !origin.isEmpty && origin.allSatisfy { tabRef($0)?.agentAllowed == true }
        self.selection = trimmed?.isEmpty == false && allowed ? trimmed : nil
        selectionSource = self.selection == nil ? [] : origin
        if !prompt.isEmpty { draft = prompt }
        isPresented = true
        focusToken &+= 1
        warmUp()
    }

    func toggle() {
        isPresented.toggle()
        if isPresented {
            focusToken &+= 1
            warmUp()
        }
    }

    /// Starts the backend early so the first Send doesn't wait for a cold start.
    func warmUp() {
        guard transport == nil else { return }
        startTransport()
    }

    // MARK: Scope

    /// The tabs the next Send would share, as shown in the panel.
    var nextScope: [TabRef] { candidateScope.filter(\.agentAllowed) }

    /// Tabs in scope whose profile keeps agents out; the panel says why they aren't shared.
    var blockedScope: [TabRef] { candidateScope.filter { !$0.agentAllowed } }

    private var candidateScope: [TabRef] {
        let ids = followsCurrentTab ? source.currentTabID().map { [$0] } ?? [] : scopedTabIDs
        return ids.compactMap(tabRef)
    }

    var isFollowingCurrentTab: Bool { followsCurrentTab }

    func followCurrentTab() {
        followsCurrentTab = true
        scopedTabIDs = []
    }

    /// Every open tab the user could add, in store order.
    var shareableTabs: [TabRef] {
        var seen = Set<UUID>()
        return source.stores().flatMap(\.tabs).filter { !$0.isClosed && seen.insert($0.id).inserted }.compactMap { tabRef($0.id) }
    }

    func addToScope(_ id: UUID) {
        if followsCurrentTab {
            followsCurrentTab = false
            scopedTabIDs = source.currentTabID().flatMap { tabRef($0)?.agentAllowed == true ? [$0] : nil } ?? []
        }
        guard !scopedTabIDs.contains(id), locate(id) != nil else { return }
        scopedTabIDs.append(id)
    }

    func removeFromScope(_ id: UUID) {
        scopedTabIDs.removeAll { $0 == id }
    }

    func clearSelection() {
        selection = nil
        selectionSource = []
    }

    /// The focused tab's store and profile, when that profile lets agents in.
    private var backgroundTabOrigin: (store: PCodeInspectorBrowserStore, profileID: UUID)? {
        guard let id = source.currentTabID(), let store = locate(id), let tab = store.tab(withID: id) else { return nil }
        let profile = store.profile(for: tab)
        return profile.allowAgent && !store.settings.loginPaused ? (store, profile.id) : nil
    }

    var canOpenBackgroundTab: Bool { backgroundTabOrigin != nil }

    /// Opens a blank tab behind the focused one, in its profile, and makes it the only tab
    /// the next Send shares. The draft stays; a selection from another page doesn't.
    @discardableResult
    func openBackgroundTabForAgent() -> UUID? {
        guard let origin = backgroundTabOrigin else { return nil }
        let tab = origin.store.newTab(profileID: origin.profileID, activate: false)
        followsCurrentTab = false
        scopedTabIDs = [tab.id]
        clearSelection()
        focusToken &+= 1
        return tab.id
    }

    /// True when `id` is explicitly scoped for the next send or covered by an active turn grant.
    func isTabScoped(_ id: UUID) -> Bool {
        scopedTabIDs.contains(id) || grant?.allows(id) == true
    }

    /// What the hidden panel is doing, for the toolbar toggle; `nil` when idle.
    var activityStatus: String? {
        if !humanWaits.isEmpty && isBusy { return "Waiting for sign-in" }
        if pendingApproval != nil { return "Waiting for approval" }
        if isPaused && isBusy { return "Paused" }
        return isBusy ? "Working" : nil
    }

    // MARK: Model selection

    /// The model the next request will use: the explicit override, else the backend's saved default.
    var effectiveModel: String? { selectedModel ?? defaultModel }

    /// True when the backend reported an unavailable/incompatible/missing default model and
    /// no Browser Assistant override is set yet.
    var needsModelOverride: Bool { defaultModelError != nil && selectedModel == nil }

    /// Short display label (`anthropic:claude-sonnet-4-5` → `claude-sonnet-4-5`, keeping `chain:`).
    nonisolated static func shortModelName(_ spec: String) -> String {
        PCodeModelTeamInfo.shortModelName(spec)
    }

    /// Whether `spec` names a backend Browser Assistant cannot run (`antigravity:` and `grok:` run
    /// their own agent loop outside the scoped browser tools; `team:` is rejected by `side_model`).
    nonisolated static func isUnsupportedModelSpec(_ spec: String) -> Bool {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("team:") { return true }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let head = trimmed[..<colon]
        let provider = head.split(separator: "@", maxSplits: 1).first.map(String.init) ?? String(head)
        return provider == "antigravity" || provider == "grok"
    }

    /// Returns a user-facing error when `raw` is not a valid Browser Assistant model override,
    /// or `nil` when it can be sent to `pcode --browser-assistant`.
    nonisolated static func validateModelSpec(
        _ raw: String,
        knownProviders: Set<String> = PCodeProfileStore.knownProviderNames,
        chains: [PCodeFallbackChainInfo] = []
    ) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Enter a model as provider:model (for example claude:claude-sonnet-4-6 or openai:gpt-5)."
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return "Model names can't contain spaces."
        }
        if trimmed.lowercased().hasPrefix("team:") {
            return "Model teams can't be used in Browser Assistant. Pick a single model or chain:NAME."
        }
        if isUnsupportedModelSpec(trimmed) {
            return "Antigravity and Grok Build models can't be used in Browser Assistant because they run outside its scoped browser tools."
        }
        if trimmed.hasPrefix("chain:") {
            let name = String(trimmed.dropFirst("chain:".count))
            guard PCodeProfileStore.isValidChainName(name) else {
                return "Use chain:NAME with letters, digits, _ or -."
            }
            if let chain = chains.first(where: { $0.name == name }),
               let unsafe = chain.members.first(where: { isUnsupportedModelSpec($0) })
            {
                return "Chain \(trimmed) includes \(unsafe), which can't be used in Browser Assistant."
            }
            return nil
        }
        guard PCodeProfileStore.isValidFallbackSpec(trimmed, knownProviders: knownProviders) else {
            return "Use a known provider:model (for example claude:claude-sonnet-4-6, anthropic:claude-sonnet-4-5, or openai-codex:gpt-5.4) or chain:NAME."
        }
        return nil
    }

    /// Available models and chains Browser Assistant can safely run, preferring the live
    /// profile catalog and falling back to cached catalog models when offline.
    nonisolated static func compatibleModels(
        catalog: PCodeFallbackCatalog?,
        cachedModels: [String] = []
    ) -> (models: [String], chains: [PCodeFallbackChainInfo], providers: [String: String]) {
        var seen = Set<String>()
        if let catalog {
            let models = catalog.models.filter { spec in
                !isUnsupportedModelSpec(spec) && !spec.hasPrefix("chain:") && seen.insert(spec).inserted
            }
            let chains = catalog.chains.filter { chain in
                !chain.members.contains(where: { isUnsupportedModelSpec($0) })
            }
            return (models, chains, catalog.providers)
        }
        let models = cachedModels.filter { spec in
            !isUnsupportedModelSpec(spec) && !spec.hasPrefix("chain:") && seen.insert(spec).inserted
        }
        return (models, [], PCodeNativeCommands.providerNames)
    }

    /// Provider/account boundary of a model spec, or `nil` when unknown (fail-closed).
    nonisolated static func providerBoundary(for spec: String?) -> String? {
        guard let raw = spec?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lowered = raw.lowercased()
        if lowered.hasPrefix("chain:") { return lowered }
        guard let colon = lowered.firstIndex(of: ":") else { return nil }
        let head = String(lowered[..<colon])
        return head.isEmpty ? nil : head
    }

    /// True when switching from `current` to `next` could send prior conversation history
    /// to another provider or account.
    nonisolated static func crossesProvider(from current: String?, to next: String?) -> Bool {
        guard let from = providerBoundary(for: current),
              let to = providerBoundary(for: next)
        else {
            return true
        }
        return from != to
    }

    /// True when choosing `model` (`nil` = saved default) would cross providers with an
    /// active conversation and therefore requires starting a new chat.
    func requiresNewConversationForModel(_ model: String?) -> Bool {
        guard !turns.isEmpty else { return false }
        let target = normalizedModelOverride(model) ?? defaultModel
        let active = conversationModelUnknown ? nil : conversationModel ?? effectiveModel
        if let active, let target, active == target { return false }
        return Self.crossesProvider(from: active, to: target)
    }

    /// Sets or clears (`nil`/blank) the Browser Assistant model override.
    /// Never shares existing conversation history across providers: a cross-provider switch
    /// starts a new chat (the old one stays saved), sends `reset`, and records `modelSwitchWarning`.
    @discardableResult
    func selectModel(
        _ raw: String?,
        knownProviders: Set<String> = PCodeProfileStore.knownProviderNames,
        chains: [PCodeFallbackChainInfo] = []
    ) -> ModelSelectionOutcome {
        let normalized = normalizedModelOverride(raw)
        if let spec = normalized,
           let error = Self.validateModelSpec(spec, knownProviders: knownProviders, chains: chains)
        {
            return .rejected(error)
        }
        let targetModel = normalized ?? defaultModel
        if requiresNewConversationForModel(normalized) {
            let label = targetModel.map(Self.shortModelName) ?? "the default model"
            let warning = "Started a new chat for \(label) so earlier messages aren't shared with another provider."
            newConversation()
            selectedModel = normalized
            modelSwitchWarning = warning
            syncConnectionModelState()
            return .startedNewConversation(model: targetModel, warning: warning)
        }
        selectedModel = normalized
        syncConnectionModelState()
        return .applied(model: targetModel)
    }

    func dismissModelSwitchWarning() {
        modelSwitchWarning = nil
    }

    private func normalizedModelOverride(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func syncConnectionModelState() {
        guard isReady else { return }
        if let selectedModel {
            connection = .ready(model: selectedModel)
        } else if let defaultModelError {
            connection = .failed(defaultModelError)
        } else {
            connection = .ready(model: defaultModel)
        }
    }

    /// Defense-in-depth before sending: never share an active conversation across providers.
    private func resetIfProviderChanged() {
        guard !turns.isEmpty,
              conversationModelUnknown
                || conversationModel.map({ Self.crossesProvider(from: $0, to: effectiveModel) }) == true
        else { return }
        let label = effectiveModel.map(Self.shortModelName) ?? "the new model"
        newConversation()
        modelSwitchWarning = "Started a new chat for \(label) so earlier messages aren't shared with another provider."
    }

    // MARK: Conversation

    var canSend: Bool {
        !isBusy && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !nextScope.isEmpty
    }

    /// The conversation has a provider to check against but the backend hasn't said which
    /// model a Send would use yet (starting, or restarting after it died): sending now would
    /// count as a switch and throw the conversation away, so the Send waits for `ready`.
    private var awaitingModelForProviderCheck: Bool {
        !turns.isEmpty && conversationModel != nil && !conversationModelUnknown && effectiveModel == nil && !isReady
    }

    /// A Send held by `awaitingModelForProviderCheck`, made when `ready` arrives.
    private var submitWhenReady = false

    /// Sends the draft, sharing exactly the tabs in scope now (or when the backend is ready,
    /// see `awaitingModelForProviderCheck`). Returns false when it can't.
    @discardableResult
    func submit() -> Bool {
        guard canSend else { return false }
        if awaitingModelForProviderCheck {
            submitWhenReady = true
            warmUp()
            return true
        }
        submitWhenReady = false
        resetIfProviderChanged()
        let tabs = nextScope
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        turnCounter += 1
        let turnID = "t\(turnCounter)-\(UUID().uuidString.prefix(6).lowercased())"
        grant?.revoke()
        grant = PCodeBrowserAssistantGrant(tabIDs: Set(tabs.map(\.id)))
        approvedForRequest = false
        isPaused = false
        let shared = Set(tabs.map(\.id))
        let selection = selectionSource.isSubset(of: shared) ? self.selection : nil
        var turn = Turn(id: turnID, prompt: prompt, selection: selection, tabs: tabs, startedAt: Date())
        if needsHistoryLoad {
            needsHistoryLoad = false
            if let version = backendProtocol, version < PCodeBrowserAssistantWire.loadProtocolVersion {
                turn.steps.append(Self.historyNotRestoredStep)
            } else {
                // Pipelined ahead of the send; a protocol 1 backend's `ready` drops it again.
                write(PCodeBrowserAssistantWire.load(messages: currentRecord().bounded().resumeMessages))
            }
        }
        restoredPages = []
        turns.append(turn)
        if turns.count > Self.maxTurns { turns.removeFirst(turns.count - Self.maxTurns) }
        if conversationModel == nil { conversationModel = effectiveModel }
        let text = PCodeBrowserAssistantWire.promptText(prompt, selection: selection)
        draft = ""
        clearSelection()
        write(PCodeBrowserAssistantWire.send(turnID: turnID, text: text, tabIDs: tabs.map(\.id), model: selectedModel))
        persist()
        return true
    }

    private nonisolated static let historyNotRestoredStep = Step(
        id: "restart", name: "Earlier messages weren't restored (update pcode to resume conversations)",
        summary: nil, ok: nil)

    /// Stops the running request: its grant ends at once, so nothing more runs on the page.
    func cancel() {
        guard let turnID = activeTurnID else { return }
        endAccess()
        write(PCodeBrowserAssistantWire.cancel(turnID: turnID))
        updateTurn(turnID) { $0.state = .cancelled }
        persist()
    }

    func pause() {
        guard isBusy else { return }
        isPaused = true
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        let queued = held
        held.removeAll()
        for item in queued { handleBrowserAction(callID: item.callID, turnID: item.turnID, action: item.action, params: item.params) }
    }

    /// Starts a fresh conversation; the current one stays saved in `conversations`.
    func newConversation() {
        if isBusy { cancel() }
        persist()
        startFresh()
    }

    /// Continues a saved conversation. Nothing it once had carries over: no grant, approval
    /// or shared tab. Its pages are listed with Reopen, and the user picks the tabs to share
    /// before the next Send, which first loads the saved text into the backend.
    func resumeConversation(_ id: UUID) {
        guard id != conversationID || turns.isEmpty, let record = conversations.record(id: id) else { return }
        if isBusy { cancel() }
        persist()
        endAccess()
        submitWhenReady = false
        turns = record.turns.enumerated().map { Self.restoredTurn($1, index: $0) }
        conversationID = record.id
        conversationModel = record.model
        conversationModelUnknown = record.model == nil
        restoredPages = record.pages
        modelSwitchWarning = nil
        needsHistoryLoad = !turns.isEmpty
        followsCurrentTab = false
        scopedTabIDs = []
        clearSelection()
        if transport != nil { write(PCodeBrowserAssistantWire.reset) }
        focusToken &+= 1
    }

    /// Deletes a saved conversation; deleting the current one also starts a fresh chat.
    func deleteConversation(_ id: UUID) {
        guard id == conversationID else {
            conversations.delete(id: id)
            return
        }
        if isBusy { cancel() }
        conversations.delete(id: id)
        startFresh()
    }

    /// Deletes every saved conversation, the current one included.
    func deleteAllConversations() {
        if isBusy { cancel() }
        conversations.deleteAll()
        startFresh()
    }

    /// Opens a resumed conversation's page in a new tab of the current tab's browser. The
    /// tab is not shared: the user still picks what the next Send shares.
    @discardableResult
    func reopen(_ page: PCodeBrowserAssistantPage) -> UUID? {
        guard let url = URL(string: page.url),
              let store = source.currentTabID().flatMap(locate) ?? source.stores().first
        else { return nil }
        return store.newTab(url: url, activate: true).id
    }

    private func startFresh() {
        endAccess()
        submitWhenReady = false
        turns = []
        conversationID = UUID()
        conversationModel = nil
        conversationModelUnknown = false
        restoredPages = []
        modelSwitchWarning = nil
        needsHistoryLoad = false
        // A resumed chat shared nothing; a fresh one goes back to following the current tab.
        if !followsCurrentTab && scopedTabIDs.isEmpty { followsCurrentTab = true }
        if transport != nil { write(PCodeBrowserAssistantWire.reset) }
        focusToken &+= 1
    }

    /// Saves the current conversation; nothing while it's empty or only resumed (unchanged).
    func persist() {
        guard turns.contains(where: { !$0.restored }) else { return }
        conversations.save(currentRecord())
    }

    private func currentRecord() -> PCodeBrowserAssistantRecord {
        let existing = conversations.record(id: conversationID)
        let first = turns.first
        return PCodeBrowserAssistantRecord(
            id: conversationID,
            title: existing?.title
                ?? PCodeBrowserAssistantWire.title(prompt: first?.prompt ?? "", selection: first?.selection),
            createdAt: existing?.createdAt ?? first?.startedAt ?? Date(),
            updatedAt: Date(),
            model: conversationModel,
            turns: turns.map(Self.recordTurn))
    }

    nonisolated static func recordTurn(_ turn: Turn) -> PCodeBrowserAssistantRecord.Turn {
        let state: PCodeBrowserAssistantRecord.TurnState
        var error: String?
        switch turn.state {
        case .running: state = .interrupted
        case .done: state = .done
        case .cancelled: state = .cancelled
        case .failed(let message):
            state = .failed
            error = message
        }
        var seen = Set<String>()
        let pages = turn.tabs.compactMap { PCodeBrowserAssistantPage.make(title: $0.title, url: $0.url) }
            .filter { seen.insert($0.url).inserted }
        return PCodeBrowserAssistantRecord.Turn(
            prompt: turn.prompt, selection: turn.selection, answer: turn.answer,
            steps: turn.steps.filter { $0.id != historyNotRestoredStep.id }
                .map { .init(name: $0.name, summary: $0.summary, ok: $0.ok) },
            state: state, error: error, startedAt: turn.startedAt, pages: pages)
    }

    nonisolated static func restoredTurn(_ saved: PCodeBrowserAssistantRecord.Turn, index: Int) -> Turn {
        let state: TurnState
        switch saved.state {
        case .done: state = .done
        case .cancelled: state = .cancelled
        case .failed: state = .failed(saved.error ?? "The request failed.")
        case .interrupted: state = .failed("Interrupted: the app quit before this finished.")
        }
        return Turn(
            id: "r\(index)", prompt: saved.prompt, selection: saved.selection,
            tabs: saved.pages.map { TabRef(id: UUID(), title: $0.title, host: $0.host, url: $0.url, agentAllowed: false) },
            startedAt: saved.startedAt, answer: saved.answer,
            steps: saved.steps.enumerated().map { Step(id: "s\($0)", name: $1.name, summary: $1.summary, ok: $1.ok) },
            state: state, restored: true)
    }

    private func refreshActivity() {
        let active = activeTurnID
        let next = turns.filter { !$0.restored }.map { turn -> Activity in
            let state: Activity.State
            switch turn.state {
            case .running where turn.id == active && !humanWaits.isEmpty: state = .needsHuman
            case .running where turn.id == active && isPaused: state = .paused
            case .running where pendingApproval?.turnID == turn.id: state = .waitingApproval
            case .running: state = .running
            case .done: state = .done
            case .cancelled: state = .cancelled
            case .failed: state = .failed
            }
            return Activity(
                id: turn.id, title: PCodeBrowserAssistantWire.title(prompt: turn.prompt, selection: turn.selection),
                state: state, tabIDs: turn.tabs.map(\.id), startedAt: turn.startedAt)
        }
        if next != activity { activity = next }
    }

    func respond(_ choice: ApprovalChoice) {
        // Paused means nothing runs on the page, approved or not; Deny is still fine.
        guard let approval = pendingApproval, !isPaused || choice == .deny else { return }
        let params = pendingParams
        pendingApproval = nil
        pendingParams = [:]
        if choice != .deny, let raw = params["tab_id"] as? String, let id = UUID(uuidString: raw),
           callEpochs[approval.id] != locate(id)?.settings.loginEpoch {
            reply(callID: approval.id, PCodeBrowserAuthHandoff.blocked)
            showNextApproval()
            return
        }
        switch choice {
        case .deny:
            reply(callID: approval.id, ["ok": false, "denied": true, "error": "The user declined this action."])
            updateStep(turnID: approval.turnID, callID: approval.id) { $0.ok = false; $0.summary = "Declined" }
        case .once:
            run(callID: approval.id, turnID: approval.turnID, action: approval.action, params: params)
        case .request:
            approvedForRequest = true
            run(callID: approval.id, turnID: approval.turnID, action: approval.action, params: params)
            let queued = approvalQueue
            approvalQueue.removeAll()
            for item in queued { run(callID: item.approval.id, turnID: item.approval.turnID, action: item.approval.action, params: item.params) }
            return
        }
        showNextApproval()
    }

    /// Stops the backend process (the window is closing).
    func shutdown() {
        persist()
        endAccess()
        transport?.stop()
        transport = nil
        isReady = false
        defaultModel = nil
        defaultModelError = nil
        connection = .idle
    }

    // MARK: Backend

    private func startTransport() {
        let transport = makeTransport()
        transport.onMessage = { [weak self] message in self?.receive(message) }
        transport.onExit = { [weak self] reason in self?.transportEnded(reason) }
        self.transport = transport
        isReady = false
        connection = .starting
        transport.start()
    }

    private func write(_ message: [String: Any]) {
        if transport == nil { startTransport() }
        if isReady {
            transport?.send(message)
        } else {
            outbox.append(message)
        }
    }

    func receive(_ message: PCodeBrowserAssistantWire.Incoming) {
        switch message {
        case .ready(let version, let model, let error):
            guard (PCodeBrowserAssistantWire.minimumProtocolVersion...PCodeBrowserAssistantWire.protocolVersion)
                .contains(version)
            else {
                transport?.stop()
                transportEnded("This pcode speaks browser-assistant protocol \(version); the app needs \(PCodeBrowserAssistantWire.protocolVersion). Update pcode or the app.")
                return
            }
            isReady = true
            backendProtocol = version
            if version < PCodeBrowserAssistantWire.loadProtocolVersion {
                // An older pcode can't `load` (it would answer with an error that fails the
                // request): send without the earlier messages, and say so.
                let before = outbox.count
                outbox.removeAll { $0["type"] as? String == "load" }
                if outbox.count != before, let last = turns.last?.id {
                    updateTurn(last) { $0.steps.insert(Self.historyNotRestoredStep, at: 0) }
                }
            }
            defaultModel = model
            defaultModelError = error
            // No usable default model: sends fail until the user picks an override, so say so now.
            syncConnectionModelState()
            // A resumed conversation saved without its model stays unknown: it never adopts
            // whatever model this backend happens to use.
            if conversationModel == nil, !conversationModelUnknown, !turns.isEmpty {
                conversationModel = effectiveModel
            }
            let queued = outbox
            outbox.removeAll()
            for message in queued { transport?.send(message) }
            if submitWhenReady {
                submitWhenReady = false
                submit()
            }
        case .browserAction(let callID, let turnID, let action, let params):
            handleBrowserAction(callID: callID, turnID: turnID, action: action, params: params)
        case .textDelta(let turnID, let text):
            updateTurn(turnID, onlyRunning: true) { turn in
                guard turn.answer.count < Self.maxAnswerCharacters else { return }
                turn.answer += text
            }
        case .toolCall(let turnID, let callID, let name):
            updateTurn(turnID, onlyRunning: true) { turn in
                guard !turn.steps.contains(where: { $0.id == callID }) else { return }
                turn.steps.append(Step(id: callID, name: Self.stepName(name)))
                if turn.steps.count > Self.maxStepsPerTurn { turn.steps.removeFirst(turn.steps.count - Self.maxStepsPerTurn) }
            }
        case .toolResult(let turnID, let callID, let ok, let summary):
            updateStep(turnID: turnID, callID: callID) { step in
                step.ok = ok
                if !summary.isEmpty { step.summary = String(summary.prefix(300)) }
            }
        case .done(let turnID, let text, let cancelled):
            updateTurn(turnID) { turn in
                if !text.isEmpty { turn.answer = String(text.prefix(Self.maxAnswerCharacters)) }
                if turn.state == .running { turn.state = cancelled ? .cancelled : .done }
            }
            if turnID == turns.last?.id { endAccess() }
            persist()
        case .error(let turnID, let message):
            if let turnID {
                guard turns.contains(where: { $0.id == turnID }) else { return }
                updateTurn(turnID, onlyRunning: true) { $0.state = .failed(message) }
                if turnID == turns.last?.id { endAccess() }
                persist()
            } else if let active = activeTurnID {
                updateTurn(active) { $0.state = .failed(message) }
                endAccess()
                persist()
            } else {
                connection = .failed(message)
            }
        }
    }

    private func transportEnded(_ reason: String?) {
        let message = reason ?? "The browser assistant stopped."
        transport = nil
        isReady = false
        defaultModel = nil
        defaultModelError = nil
        outbox.removeAll()
        connection = .failed(message)
        if let active = activeTurnID { updateTurn(active) { $0.state = .failed(message) } }
        endAccess()
        backendProtocol = nil
        needsHistoryLoad = !turns.isEmpty
        submitWhenReady = false
        persist()
    }

    /// Ends the current request's access: the grant, queued approvals and held actions.
    private func endAccess() {
        if let grant {
            grant.revoke()
            for store in source.stores() {
                store.revokeAssistantGrant(grant)
            }
        }
        grant = nil
        approvedForRequest = false
        pendingApproval = nil
        pendingParams = [:]
        approvalQueue.removeAll()
        held.removeAll()
        callEpochs.removeAll()
        humanWaits.removeAll()
        isPaused = false
    }

    // MARK: Page actions

    private func handleBrowserAction(callID: String, turnID: String, action: String, params: [String: Any]) {
        // A late call from a request that already ended (cancelled, or superseded) gets
        // nothing: the backend abandons pending calls on cancel.
        guard turnID == activeTurnID, let grant, !grant.isRevoked else { return }
        if action == "tabs" {
            let tabs = turns.last?.tabs.map(\.id).filter(grant.allows).compactMap(describe) ?? []
            // `describe` returns nothing for a tab whose profile now keeps agents out.
            reply(callID: callID, ["ok": true, "tabs": tabs])
            return
        }
        guard PCodeInspectorBrowserStore.assistantActions.contains(action) else {
            reply(callID: callID, ["ok": false, "error": "The browser assistant can't use `\(action)`."])
            return
        }
        guard let raw = params["tab_id"] as? String, let tabID = UUID(uuidString: raw), grant.allows(tabID) else {
            let allowed = grant.tabIDs.map(\.uuidString).sorted().joined(separator: ", ")
            reply(callID: callID, ["ok": false, "error": "That tab isn't shared with this request. Shared tabs: \(allowed)."])
            return
        }
        guard let store = locate(tabID) else {
            reply(callID: callID, ["ok": false, "error": "Browser tab \(raw) was closed.", "tab_closed": true])
            return
        }
        let epoch = store.settings.loginEpoch
        let boundary = store.settings.loginBoundary
        let reviewed = boundary?.sharing == true && boundary?.owner == grant.ownerID
            && boundary?.source?.id == tabID && ["snapshot", "click", "scroll", "type"].contains(action)
        guard callEpochs[callID, default: epoch] == epoch, !store.settings.loginPaused || reviewed else {
            reply(callID: callID, PCodeBrowserAuthHandoff.blocked)
            return
        }
        callEpochs[callID] = epoch
        if isPaused {
            held.append((callID, turnID, action, params))
            return
        }
        // A reviewed click or edit has a stricter native prompt bound to its exact DOM
        // node. Do not queue a second generic prompt behind the protected view.
        guard !reviewed, Self.needsApproval(action, params: params), !approvedForRequest else {
            run(callID: callID, turnID: turnID, action: action, params: params)
            return
        }
        let approval = Approval(
            id: callID, turnID: turnID, action: action, tab: tabRef(tabID),
            detail: Self.describeAction(action, params: params))
        if pendingApproval == nil {
            pendingApproval = approval
            pendingParams = params
        } else {
            approvalQueue.append((approval, params))
        }
    }

    private func showNextApproval() {
        guard pendingApproval == nil, !approvalQueue.isEmpty else { return }
        let next = approvalQueue.removeFirst()
        pendingApproval = next.approval
        pendingParams = next.params
    }

    private func run(callID: String, turnID: String, action: String, params: [String: Any]) {
        guard let grant, turnID == activeTurnID else { return }
        guard let raw = params["tab_id"] as? String, let tabID = UUID(uuidString: raw), let store = locate(tabID) else {
            reply(callID: callID, ["ok": false, "error": "Browser tab was closed.", "tab_closed": true])
            return
        }
        if action == "request_human" { humanWaits.insert(callID) }
        Task { @MainActor [weak self] in
            guard let self, !grant.isRevoked, self.activeTurnID == turnID else { return }
            let result = self.callEpochs[callID] == store.settings.loginEpoch
                ? await store.performAssistantAction(action, params: params, grant: grant)
                : PCodeBrowserAuthHandoff.blocked
            self.humanWaits.remove(callID)
            // Cancelled or superseded meanwhile: the backend no longer waits for it.
            guard !grant.isRevoked, self.activeTurnID == turnID else { return }
            self.reply(callID: callID, result)
        }
    }

    private func reply(callID: String, _ result: [String: Any]) {
        callEpochs[callID] = nil
        let safe = JSONSerialization.isValidJSONObject(result)
            ? result : ["ok": false, "error": "The page returned a result the app couldn't send."]
        write(PCodeBrowserAssistantWire.browserResult(callID: callID, result: safe))
    }

    // MARK: Helpers

    private func locate(_ id: UUID) -> PCodeInspectorBrowserStore? {
        source.stores().first { store in store.tab(withID: id).map { !$0.isClosed } ?? false }
    }

    private func tabRef(_ id: UUID) -> TabRef? {
        guard let tab = locate(id)?.tab(withID: id), !tab.settings.loginPaused else { return nil }
        if tab.settings.protectsAgentLogin || tab.settings.requiresPageApproval(tab.historyProfileID) {
            return TabRef(id: id, title: "Browser tab", host: "", url: "",
                          agentAllowed: locate(id)?.profile(for: tab).allowAgent ?? false)
        }
        let url = URL(string: tab.currentURLString)
        let title = tab.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = url?.host ?? ""
        return TabRef(
            id: id, title: title.isEmpty ? (host.isEmpty ? "New Tab" : host) : title, host: host,
            url: PCodeInspectorBrowserStore.agentFacingURL(tab.currentURLString),
            agentAllowed: locate(id)?.profile(for: tab).allowAgent ?? false)
    }

    /// What the backend's `tabs` sees: only shared tabs, with credential-free URLs.
    private func describe(_ id: UUID) -> [String: Any]? {
        guard let store = locate(id), let tab = store.tab(withID: id), !store.settings.loginPaused, store.profile(for: tab).allowAgent else { return nil }
        if store.settings.protectsAgentLogin || store.settings.requiresPageApproval(tab.historyProfileID) {
            return ["id": id.uuidString, "active": source.currentTabID() == id]
        }
        var info: [String: Any] = [
            "id": id.uuidString,
            "title": PCodeInspectorBrowserStore.sanitizeAgentText(tab.pageTitle),
            "url": PCodeInspectorBrowserStore.agentFacingURL(tab.currentURLString),
            "profile": store.profile(for: tab).name,
            "active": source.currentTabID() == id,
            "status": tab.isWaitingForHuman ? "waiting_for_human" : (tab.isAgentBlocked ? "paused" : "ready"),
        ]
        if tab.isAgentBlocked {
            info["block_reasons"] = tab.activeAgentBlockReasons.map(\.rawValue).sorted()
        }
        return info
    }

    private func updateTurn(_ id: String, onlyRunning: Bool = false, _ change: (inout Turn) -> Void) {
        guard let index = turns.lastIndex(where: { $0.id == id }) else { return }
        if onlyRunning && turns[index].state != .running { return }
        change(&turns[index])
    }

    private func updateStep(turnID: String, callID: String, _ change: (inout Step) -> Void) {
        updateTurn(turnID) { turn in
            guard let index = turn.steps.firstIndex(where: { $0.id == callID }) else { return }
            change(&turn.steps[index])
        }
    }

    /// `browser_click` → "Click".
    nonisolated static func stepName(_ tool: String) -> String {
        let bare = tool.hasPrefix("browser_") ? String(tool.dropFirst("browser_".count)) : tool
        let words = bare.replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// A one-line description of a page-changing action for the approval card.
    nonisolated static func describeAction(_ action: String, params: [String: Any]) -> String {
        func clip(_ value: String, _ limit: Int = 120) -> String {
            value.count > limit ? String(value.prefix(limit)) + "…" : value
        }
        let target = (params["ref"] as? String) ?? (params["selector"] as? String) ?? (params["text"] as? String).map { "“\(clip($0, 40))”" }
        switch action {
        case "navigate":
            return "Open \(clip(PCodeInspectorBrowserStore.agentFacingURL(params["url"] as? String ?? "")))"
        case "type":
            let value = (params["value"] as? String) ?? (params["text"] as? String) ?? ""
            return "Type “\(clip(value, 60))”" + ((params["ref"] as? String).map { " into \($0)" } ?? "")
        case "press":
            return "Press \(params["key"] as? String ?? "a key")"
        case "fill_form":
            let count = (params["fields"] as? [Any])?.count ?? 0
            return count > 0 ? "Fill \(count) form field\(count == 1 ? "" : "s")" : "Fill a form"
        case "history":
            return "Go \(params["direction"] as? String ?? params["action"] as? String ?? "back")"
        case "screenshot":
            switch PCodeBrowserViewport.parseScreenshotParam(params["viewport"]) {
            case .set(let viewport?): return "Resize the viewport to \(viewport.label) and take a screenshot"
            case .set(nil): return "Reset the viewport to responsive and take a screenshot"
            default: return "Take a screenshot"
            }
        case "select":
            return "Choose \(clip(String(describing: params["value"] ?? params["values"] ?? "an option"), 60))" + (target.map { " in \($0)" } ?? "")
        default:
            return stepName(action) + (target.map { " \($0)" } ?? "")
        }
    }
}
