import Darwin
import Foundation

/// A full `pcode.host` client: the `hello` handshake, then both ends are `pcode.rpc`
/// peers (`src/pcode/rpc.py`). The app calls `attach` for its welcome, sends intents
/// (`submit`, `command`, `cancel`, ...), receives every view call as a notify, and
/// answers the host's requests (`run_command`, `choose_model`, `read_secret`, ...).
///
/// Unlike the read-only transcript observer (`HostSocketClient`), attaching
/// counts as a terminal: the host marks the session seen and routes popups here.
/// So a pane runs exactly one of these or a terminal editor, never both.
///
/// Socket I/O runs on its own threads; every callback arrives on the main queue.
final class HostRPCClient {
    /// `pcode.host_protocol.PROTOCOL`.
    static let protocolVersion = 2

    enum Message {
        case notify(method: String, args: [Any], kwargs: [String: Any])
        case request(id: Int, method: String, args: [Any], kwargs: [String: Any])
        case reply(id: Int, result: Any?, error: String?)
    }

    /// The attach welcome (`SessionHost.attach`): `session`, `activity`, `plan`, `calls`...
    var onAttached: (([String: Any]) -> Void)?
    var onNotify: ((_ method: String, _ args: [Any], _ kwargs: [String: Any]) -> Void)?
    /// A host request; answer it with `reply` or `replyError` using `id`.
    var onRequest: ((_ id: Int, _ method: String, _ args: [Any], _ kwargs: [String: Any]) -> Void)?
    /// Why a connection ended.
    enum Ending: Equatable {
        /// The socket was not there, or went away: worth connecting again.
        case lost(String?)
        /// The host answered and said no (a protocol mismatch, a failed `attach`):
        /// connecting again gets the same answer.
        case refused(String)
    }

    /// The connection ended (not called after `close()`).
    var onClosed: ((Ending) -> Void)?

    private let lock = NSLock()
    /// Held by a write in progress and by the reader closing the socket, so a write
    /// never lands on a descriptor number the system has reused. Not held by `close()`,
    /// whose `shutdown` is what unblocks a stuck write.
    private let writeLock = NSLock()
    private var fd: Int32 = -1
    private var closed = false
    private var nextID = 1
    private var attachID: Int?
    private var pending: [Int: (Any?, String?) -> Void] = [:]
    /// Writes keep their order and never block the main thread.
    private let writer = DispatchQueue(label: "pcode.host.rpc.writer", qos: .userInitiated)
    /// The notifies this client handles; nil is all of them. Sent in `hello` so the host
    /// skips the rest, and checked on the reader thread too (an older host sends
    /// everything), so an ignored call never costs a main-queue hop.
    let notifications: Set<String>?

    init(notifications: Set<String>? = nil) {
        self.notifications = notifications
    }

    deinit { close() }

    func connect(socketPath: String) {
        let thread = Thread { [weak self] in self?.run(socketPath: socketPath) }
        thread.name = "pcode.host.rpc"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        // Under `lock`: the reader clears `fd` under it before closing the socket, so the
        // number can't have been handed to another connection yet. `shutdown` never blocks.
        if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    // MARK: Sending

    func notify(_ method: String, _ args: [Any] = [], _ kwargs: [String: Any] = [:]) {
        send(Self.encode(["type": "notify", "method": method, "args": args, "kwargs": kwargs]))
    }

    func request(
        _ method: String, _ args: [Any] = [], _ kwargs: [String: Any] = [:],
        completion: @escaping (_ result: Any?, _ error: String?) -> Void
    ) {
        lock.lock()
        // Closed already (the reader has drained `pending`): nothing would ever answer it.
        if closed {
            lock.unlock()
            DispatchQueue.main.async { completion(nil, "The session host connection closed.") }
            return
        }
        let id = nextID
        nextID += 1
        pending[id] = completion
        lock.unlock()
        send(Self.encode(["type": "request", "id": id, "method": method, "args": args, "kwargs": kwargs]))
    }

    /// Answer request `id`. A result JSON can't carry is answered with an error instead,
    /// so the host's request never waits forever.
    func reply(id: Int, result: Any?) {
        if let data = Self.encode(["type": "reply", "id": id, "result": result ?? NSNull()]) {
            send(data)
        } else {
            replyError(id: id, type: "TypeError", message: "Pcode.app could not encode its answer.")
        }
    }

    func replyError(id: Int, type: String = "RuntimeError", message: String) {
        send(Self.encode([
            "type": "reply", "id": id,
            "error": ["type": type, "message": message, "value_error": false],
        ]))
    }

    private func send(_ data: Data?) {
        guard let data else { return }
        writer.async { [weak self] in
            guard let self else { return }
            self.writeLock.lock()
            defer { self.writeLock.unlock() }
            self.lock.lock()
            let sock = self.closed ? -1 : self.fd
            self.lock.unlock()
            guard sock >= 0 else { return }
            _ = HostLineSocket.writeAll(sock, data)
        }
    }

    // MARK: Framing (pure, for tests)

    /// One newline-terminated JSON message, or nil when `object` holds something JSON can't.
    static func encode(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        data.append(0x0A)
        return data
    }

    static func helloLine(notifications: Set<String>? = nil) -> Data {
        // `confirm_code`: `confirm` reads the command as its sixth argument (HostRequests).
        var hello: [String: Any] = ["type": "hello", "protocol": protocolVersion, "confirm_code": true]
        if let notifications { hello["notifications"] = notifications.sorted() }
        return encode(hello)!
    }

    /// The host's answer to `hello`: nil when ready, else the message to show.
    static func handshakeError(_ obj: [String: Any]) -> String? {
        switch obj["type"] as? String {
        case "ready": return nil
        case "error": return (obj["message"] as? String) ?? "The session host refused the connection."
        default: return "Unexpected session host handshake response."
        }
    }

    static func parse(_ obj: [String: Any]) -> Message? {
        switch obj["type"] as? String {
        case "notify":
            guard let method = obj["method"] as? String else { return nil }
            return .notify(method: method, args: (obj["args"] as? [Any]) ?? [], kwargs: (obj["kwargs"] as? [String: Any]) ?? [:])
        case "request":
            guard let method = obj["method"] as? String, let id = obj["id"] as? Int else { return nil }
            return .request(id: id, method: method, args: (obj["args"] as? [Any]) ?? [], kwargs: (obj["kwargs"] as? [String: Any]) ?? [:])
        case "reply":
            guard let id = obj["id"] as? Int else { return nil }
            var error: String?
            if let err = obj["error"] as? [String: Any] {
                error = (err["message"] as? String) ?? (err["type"] as? String) ?? "Error"
            }
            let result = obj["result"]
            return .reply(id: id, result: result is NSNull ? nil : result, error: error)
        default:
            return nil  // From a newer peer: ignored, as `Peer._dispatch` does.
        }
    }

    // MARK: Reader

    private func run(socketPath: String) {
        func finish(_ ending: Ending) {
            lock.lock()
            let waiting = pending
            pending.removeAll()
            let wasClosed = closed
            closed = true
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                for (_, completion) in waiting { completion(nil, "The session host connection closed.") }
                // An explicit `close()` reports nothing: the owner already knows.
                if !wasClosed { self?.onClosed?(ending) }
            }
        }

        let sock: Int32
        switch HostLineSocket.connect(path: socketPath) {
        case .success(let value): sock = value
        case .failure(let error):
            // Another user's socket is a refusal; a missing or dead one may come up yet.
            return finish(error.message.hasPrefix("Refusing") ? .refused(error.message) : .lost(error.message))
        }
        defer {
            // After any write in progress, and with `fd` cleared first, so no later
            // write reaches a descriptor number the system hands out again.
            writeLock.lock()
            lock.lock()
            fd = -1
            closed = true
            lock.unlock()
            Darwin.close(sock)
            writeLock.unlock()
        }
        lock.lock()
        if closed {
            lock.unlock()
            // Closed while connecting: still answer any request made meanwhile.
            return finish(.lost(nil))
        }
        fd = sock
        lock.unlock()

        guard HostLineSocket.writeAll(sock, Self.helloLine(notifications: notifications)) else {
            return finish(.lost("Failed to send the session host handshake."))
        }
        var lines = LineBuffer()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var handshaken = false
        var failure: Ending = .lost(nil)
        reading: while true {
            let n = Darwin.read(sock, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            guard lines.append(chunk[0..<n]) else {
                failure = .refused("Host message exceeded maximum line limit.")
                break
            }
            // `JSONSerialization` autoreleases each parsed message, and this thread's own
            // pool only drains when the connection ends: without a pool per read, every
            // message a streaming session sent stayed in memory until its host went away.
            let refused: Bool = autoreleasepool {
                while let obj = lines.nextObject() {
                    if !handshaken {
                        if let error = Self.handshakeError(obj) {
                            failure = .refused(error)
                            return true
                        }
                        handshaken = true
                        lock.lock()
                        let id = nextID
                        nextID += 1
                        attachID = id
                        lock.unlock()
                        send(Self.encode(["type": "request", "id": id, "method": "attach", "args": [Any](), "kwargs": [String: Any]()]))
                        continue
                    }
                    guard let message = Self.parse(obj) else { continue }
                    deliver(message)
                }
                return false
            }
            if refused { break reading }
        }
        finish(failure)
    }

    private func deliver(_ message: Message) {
        switch message {
        case .notify(let method, let args, let kwargs):
            if let notifications, !notifications.contains(method) { return }
            DispatchQueue.main.async { [weak self] in self?.onNotify?(method, args, kwargs) }
        case .request(let id, let method, let args, let kwargs):
            DispatchQueue.main.async { [weak self] in self?.onRequest?(id, method, args, kwargs) }
        case .reply(let id, let result, let error):
            lock.lock()
            let isAttach = id == attachID
            let completion = pending.removeValue(forKey: id)
            lock.unlock()
            DispatchQueue.main.async { [weak self] in
                if isAttach {
                    if let welcome = result as? [String: Any] {
                        self?.onAttached?(welcome)
                    } else {
                        self?.close()
                        self?.onClosed?(.refused(error ?? "The session host did not send its welcome."))
                    }
                } else {
                    completion?(result, error)
                }
            }
        }
    }
}

/// One step of the conversation's plan, as the welcome's `plan` and `plan_changed` carry it
/// (`PlanItem.model_dump`), for the task strip (`TaskStrip.swift`).
struct PlanItem: Equatable, Sendable {
    let id: String
    let content: String
    let status: String
    let activeForm: String
    let size: String?
    /// The step this one is a subtask of, if any.
    var parentID: String? = nil
    var dependsOn: [String] = []

    static func decode(_ raw: Any?) -> [PlanItem] {
        guard let items = raw as? [[String: Any]] else { return [] }
        return items.map { item in
            PlanItem(
                id: (item["id"] as? String) ?? "",
                content: (item["content"] as? String) ?? "",
                status: (item["status"] as? String) ?? "pending",
                activeForm: (item["active_form"] as? String) ?? "",
                size: item["size"] as? String,
                parentID: item["parent_id"] as? String,
                dependsOn: (item["depends_on"] as? [String]) ?? [])
        }
    }
}

/// Per-session filesystem/credential sandbox snapshot from `session_state["sandbox"]`.
struct SandboxState: Equatable {
    var enabled: Bool = false
    var defaultEnabled: Bool = false
    var locked: Bool = false
    /// Part of a model comparison: nothing in the project can be changed (also `locked`).
    var readOnly: Bool = false
    var backend: String = ""
    var shellSandbox: Bool = true
    var writable: [String] = []
    var sessionGrants: [String] = []
    var projectGrants: [String] = []
    var globalGrants: [String] = []
    var configPath: String = ""
    var configError: String = ""

    /// What the session may touch, as its pill says it.
    var label: String { readOnly ? "Read-only" : enabled ? "Sandbox" : "Full access" }

    static func decode(_ raw: Any?) -> SandboxState? {
        guard let dict = raw as? [String: Any] else { return nil }
        return SandboxState(
            enabled: (dict["enabled"] as? Bool) ?? false,
            defaultEnabled: (dict["default_enabled"] as? Bool) ?? false,
            locked: (dict["locked"] as? Bool) ?? false,
            readOnly: (dict["read_only"] as? Bool) ?? false,
            backend: (dict["backend"] as? String) ?? "",
            shellSandbox: (dict["shell_sandbox"] as? Bool) ?? true,
            writable: (dict["writable"] as? [String]) ?? [],
            sessionGrants: (dict["session_grants"] as? [String]) ?? [],
            projectGrants: (dict["project_grants"] as? [String]) ?? [],
            globalGrants: (dict["global_grants"] as? [String]) ?? [],
            configPath: (dict["config_path"] as? String) ?? "",
            configError: (dict["config_error"] as? String) ?? "")
    }

    /// Seed from local preferences before the host attaches so the toolbar pill does not flash.
    static func fromPreferences(_ prefs: [String: Any] = Preferences.load()) -> SandboxState {
        let defaultOn: Bool
        if let explicit = prefs["sandbox"] as? String, explicit == "on" || explicit == "off" {
            defaultOn = explicit == "on"
        } else if let rawOn = prefs["extensions_on"] as? String {
            let names = rawOn.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            defaultOn = names.contains("sandbox")
        } else {
            defaultOn = false
        }
        return SandboxState(enabled: defaultOn, defaultEnabled: defaultOn)
    }
}

/// One MCP server's live state in this session (`session_state["mcp"]["servers"]`).
struct MCPServerState: Equatable, Identifiable {
    let name: String
    var enabled: Bool = false
    var defaultOn: Bool = false
    /// "global" (mcp.json) or "profile" (profile override).
    var defaultSource: String = "global"
    var transport: String = "http"
    var url: String = ""
    var description: String = ""
    var oauth: Bool = false
    var enabling: Bool = false
    var needsSignIn: Bool = false
    var error: String = ""
    var configured: Bool = true

    var id: String { name }
    var hasError: Bool { !error.isEmpty }
    var hasIssue: Bool { needsSignIn || hasError }

    /// Short secondary subtitle for a server row in the popover.
    var subtitle: String {
        if !description.isEmpty { return description }
        if transport == "stdio" { return "stdio (local command)" }
        if !url.isEmpty, let host = URL(string: url)?.host, !host.isEmpty { return host }
        return url.isEmpty ? transport : url
    }

    static func decode(_ raw: Any?) -> MCPServerState? {
        guard let dict = raw as? [String: Any],
              let name = dict["name"] as? String, !name.isEmpty
        else { return nil }
        return MCPServerState(
            name: name,
            enabled: (dict["enabled"] as? Bool) ?? false,
            defaultOn: (dict["default_on"] as? Bool) ?? false,
            defaultSource: (dict["default_source"] as? String) ?? "global",
            transport: (dict["transport"] as? String) ?? "http",
            url: (dict["url"] as? String) ?? "",
            description: (dict["description"] as? String) ?? "",
            oauth: (dict["oauth"] as? Bool) ?? false,
            enabling: (dict["enabling"] as? Bool) ?? false,
            needsSignIn: (dict["needs_sign_in"] as? Bool) ?? false,
            error: (dict["error"] as? String) ?? "",
            configured: (dict["configured"] as? Bool) ?? true)
    }
}

/// Per-session MCP snapshot from `session_state["mcp"]`.
struct MCPState: Equatable {
    enum Tone: Equatable {
        case inactive
        case connecting
        case active
        case warning
        case error
    }

    var available: Bool = true
    var locked: Bool = false
    var canEditDefaults: Bool = true
    var configPath: String = ""
    var configError: String = ""
    var busy: Bool = false
    var enablingDefaults: Bool = false
    var status: String = ""
    var servers: [MCPServerState] = []

    var shouldShowIndicator: Bool {
        !servers.isEmpty || !configError.isEmpty
    }

    /// Whether the composer strip shows the MCP pill.
    static func stripShowsIndicator(_ state: MCPState, hasTitleControls: Bool, isConductor: Bool) -> Bool {
        guard !hasTitleControls else { return false }
        return isConductor ? !state.configError.isEmpty : state.shouldShowIndicator
    }

    var enabledServers: [MCPServerState] {
        servers.filter(\.enabled)
    }

    var enabledCount: Int {
        enabledServers.count
    }

    var needsSignInServers: [MCPServerState] {
        servers.filter { $0.needsSignIn && !$0.enabling }
    }

    var errorServers: [MCPServerState] {
        servers.filter { $0.hasError && !$0.enabling }
    }

    var issueCount: Int {
        servers.filter { $0.hasIssue && !$0.enabling }.count
    }

    var hasOffConfiguredServers: Bool {
        servers.contains { $0.configured && !$0.enabled }
    }

    /// Clear transient in-flight flags when the host disconnects so the pill/popover stop spinning.
    mutating func clearTransientBusy() {
        busy = false
        enablingDefaults = false
        status = ""
        for idx in servers.indices {
            servers[idx].enabling = false
        }
    }

    var tone: Tone {
        if !configError.isEmpty || !errorServers.isEmpty { return .error }
        if !needsSignInServers.isEmpty { return .warning }
        if busy { return .connecting }
        return enabledCount > 0 ? .active : .inactive
    }

    /// Compact pill text for the status strip above the composer.
    var pillLabel: String {
        if !configError.isEmpty { return "MCP · error" }
        let signIn = needsSignInServers.count
        let errors = errorServers.count
        if errors > 0 {
            let total = issueCount
            let suffix = total == 1 ? "1 issue" : "\(total) issues"
            return enabledCount > 0 ? "MCP \(enabledCount) · \(suffix)" : "MCP · \(suffix)"
        }
        if signIn > 0 {
            let suffix = "\(signIn) sign-in"
            return enabledCount > 0 ? "MCP \(enabledCount) · \(suffix)" : "MCP · \(suffix)"
        }
        if enabledCount > 0 { return "MCP \(enabledCount)" }
        return "MCP"
    }

    var tooltipText: String {
        if !configError.isEmpty {
            return "MCP config error: \(configError) · Click to manage"
        }
        if busy, !status.isEmpty {
            return "\(status) · Click to manage"
        }
        var parts: [String] = []
        let enabledNames = enabledServers.map(\.name)
        if !enabledNames.isEmpty {
            parts.append("MCP active: \(enabledNames.joined(separator: ", "))")
        } else if !servers.isEmpty {
            parts.append("No MCP servers enabled (\(servers.count) configured)")
        }
        let signInNames = needsSignInServers.map(\.name)
        if !signInNames.isEmpty {
            parts.append("Needs sign-in: \(signInNames.joined(separator: ", "))")
        }
        let errorNames = errorServers.map(\.name)
        if !errorNames.isEmpty {
            parts.append("Error: \(errorNames.joined(separator: ", "))")
        }
        parts.append("Click to manage")
        return parts.joined(separator: " · ")
    }

    var accessibilityLabel: String {
        if !configError.isEmpty { return "MCP configuration error" }
        if busy { return "MCP servers connecting" }
        var pieces: [String] = []
        if enabledCount > 0 {
            pieces.append("\(enabledCount) MCP \(enabledCount == 1 ? "server" : "servers") enabled")
        } else {
            pieces.append("No MCP servers enabled")
        }
        if issueCount > 0 {
            pieces.append("\(issueCount) \(issueCount == 1 ? "issue" : "issues")")
        }
        return pieces.joined(separator: ", ")
    }

    static func decode(_ raw: Any?) -> MCPState? {
        guard let dict = raw as? [String: Any] else { return nil }
        let rawServers = (dict["servers"] as? [Any]) ?? []
        let servers = rawServers.compactMap(MCPServerState.decode)
        return MCPState(
            available: (dict["available"] as? Bool) ?? true,
            locked: (dict["locked"] as? Bool) ?? false,
            canEditDefaults: (dict["can_edit_defaults"] as? Bool) ?? true,
            configPath: (dict["config_path"] as? String) ?? "",
            configError: (dict["config_error"] as? String) ?? "",
            busy: (dict["busy"] as? Bool) ?? false,
            enablingDefaults: (dict["enabling_defaults"] as? Bool) ?? false,
            status: (dict["status"] as? String) ?? "",
            servers: servers)
    }
}

/// The status strip's left side while no turn runs.
enum StripIdle: Equatable {
    /// How a finished turn ended (`Activity.turn_outcome`).
    enum Outcome: String {
        case done, cancelled, interrupted, failed

        var symbol: String {
            switch self {
            case .done: return "checkmark.circle.fill"
            case .cancelled, .interrupted: return "minus.circle.fill"
            case .failed: return "exclamationmark.circle.fill"
            }
        }

        /// What stands in for the name of a session that has none.
        var label: String {
            switch self {
            case .done: return "Turn finished"
            case .cancelled, .interrupted: return "Turn cancelled"
            case .failed: return "Turn failed"
            }
        }
    }

    case empty
    /// The last turn's outcome, if this client saw one, and the session's name.
    case title(outcome: Outcome?, name: String)
    /// A new session: what pcode can do, one line at a time.
    case tips([String])

    /// The app's wording of the host's browser tip, whose `/browser attach` the app
    /// doesn't offer: bare `/browser` (the tab picker) is how a session gets a browser here.
    static let browserTip = "Run `/browser` to share a browser tab with me"

    /// The host's tips as the app shows them: any naming a `/browser` mode reworded
    /// for the picker. The terminal keeps the host's own wording.
    static func nativeTips(_ tips: [String]) -> [String] {
        tips.map { $0.range(of: "`/browser ") == nil ? $0 : browserTip }
    }

    /// A tip's text and its backticked commands and keys, in order.
    static func tipParts(_ tip: String) -> [(text: String, isCode: Bool)] {
        tip.components(separatedBy: "`").enumerated().compactMap { index, part in
            part.isEmpty ? nil : (part, index % 2 == 1)
        }
    }
}

/// What a full client mirrors of the session: the `SESSION_FIELDS` the host sends as
/// `state` deltas (and the welcome's `activity`), the scalar parts of `session_state`,
/// the plan, and side-question counts. Raw `session_state` (the command catalog)
/// is kept beside this by `ComposerSession`, since it is not `Equatable` data.
struct HostClientState: Equatable {
    // SESSION_FIELDS (`pcode.controller`)
    var busy = false
    var status = ""
    var queuedPrompts: [String] = []
    var queuedModes: [String] = []
    var prompt = ""
    var promptState = ""
    /// When the running prompt started; nil from a host too old to say.
    var promptStarted: Date?
    var turnOutcome = ""
    var failedAuthProvider = ""
    var promptKind = "user"
    var userCommand = false
    var jobCount = 0
    var notice = ""
    var reasoningDeadline = ""

    @MainActor var activeReasoningDeadline: Date? {
        guard busy, effort == "persistent", !reasoningDeadline.isEmpty else { return nil }
        return TimeFormat.parseISO8601(reasoningDeadline)
    }

    // session_state
    var model = ""
    var rateLimitFallbackFrom = ""
    /// The model answering when the provider swapped `model` for another; "" otherwise.
    var servedModel = ""
    var team: ModelTeamInfo? = nil
    var teams: [ModelTeamInfo] = []
    /// What Auto chose for this session; nil when the user picked the model.
    var auto: AutoPickInfo? = nil
    /// What Auto would choose now; nil when it is not offered.
    var autoChoice: AutoPickInfo? = nil
    var effort = ""
    var context = ""
    /// Whether the model takes images; nil when unknown (or from an older host).
    var imageInput: Bool? = nil
    var workspace = ""
    var sessionID = ""
    var sessionTitle = ""
    var sessionDirectory = ""
    var saving = true
    var startupPending = false
    var startupError = ""
    var thinkingMode = ""
    var sandbox: SandboxState? = nil
    var mcp: MCPState? = nil
    var browserPaneEnabled = false
    /// `session_state["browser_external"]`: a `/browser launch|attach` Chrome blocks sharing.
    var browserExternal: BrowserExternal? = nil
    /// What a new session's empty status strip rotates through (`pcode.tips`).
    var tips: [String] = []

    var plan: [PlanItem] = []
    var asidesRunning = 0
    var asidesReady = 0

    /// Fold a `state` delta (or the welcome's whole `activity`) in.
    mutating func applyActivity(_ fields: [String: Any]) {
        for (key, value) in fields {
            switch key {
            case "busy": busy = (value as? Bool) ?? busy
            case "status": status = (value as? String) ?? ""
            case "queued_prompts": queuedPrompts = (value as? [String]) ?? []
            case "queued_modes": queuedModes = (value as? [String]) ?? []
            case "prompt": prompt = (value as? String) ?? ""
            case "prompt_state": promptState = (value as? String) ?? ""
            case "prompt_started":
                promptStarted = (value as? NSNumber).map(\.doubleValue)
                    .flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            case "turn_outcome": turnOutcome = (value as? String) ?? ""
            case "failed_auth_provider": failedAuthProvider = (value as? String) ?? ""
            case "prompt_kind": promptKind = (value as? String) ?? "user"
            case "user_command": userCommand = (value as? Bool) ?? false
            case "job_count": jobCount = (value as? Int) ?? 0
            case "notice": notice = (value as? String) ?? ""
            default: break
            }
        }
        if fields["busy"] as? Bool == false { reasoningDeadline = "" }
    }

    /// Take the scalars of a `session_state` (the welcome's `session`, or a push).
    mutating func applySession(_ state: [String: Any]) {
        model = (state["model"] as? String) ?? ""
        rateLimitFallbackFrom = (state["rate_limit_fallback_from"] as? String) ?? ""
        servedModel = (state["served_model"] as? String) ?? ""
        team = ModelTeamInfo.decode(state["team"])
        auto = AutoPickInfo.decode(state["auto"])
        autoChoice = AutoPickInfo.decode(state["auto_choice"])
        if state.keys.contains("teams") {
            teams = ModelTeamInfo.decodeList(state["teams"])
        }
        effort = (state["effort"] as? String) ?? ""
        reasoningDeadline = (state["reasoning_deadline"] as? String) ?? ""
        imageInput = state["image_input"] as? Bool
        context = ((state["context"] as? String) ?? "")
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "^· ", with: "", options: .regularExpression)
        workspace = (state["workspace"] as? String) ?? workspace
        sessionID = (state["session_id"] as? String) ?? ""
        sessionTitle = (state["session_title"] as? String) ?? ""
        sessionDirectory = (state["session_directory"] as? String) ?? ""
        if let isSaving = state["saving"] as? Bool {
            saving = isSaving
        }
        startupPending = (state["startup_pending"] as? Bool) ?? false
        startupError = (state["startup_error"] as? String) ?? ""
        tips = StripIdle.nativeTips((state["tips"] as? [String]) ?? [])
        thinkingMode = (state["thinking_mode"] as? String) ?? thinkingMode
        if let decoded = SandboxState.decode(state["sandbox"]) {
            sandbox = decoded
        }
        if let decodedMCP = MCPState.decode(state["mcp"]) {
            mcp = decodedMCP
        }
        if let paneEnabled = state["browser_pane"] as? Bool {
            browserPaneEnabled = paneEnabled
        }
        if let external = state["browser_external"] {
            browserExternal = BrowserExternal.decode(external)
        }
    }

    /// The side questions after an `aside_changed`, from the client's own list of them.
    mutating func applyAsides(_ asides: [String: [String: Any]]) {
        var running = 0
        var ready = 0
        for aside in asides.values {
            let isRunning = (aside["status"] as? String) == "running"
            if isRunning { running += 1 } else if (aside["read"] as? Bool) != true { ready += 1 }
        }
        asidesRunning = running
        asidesReady = ready
    }

    /// True while the host is busy solely because default-on MCP servers are connecting
    /// in the background with no prompt running or queued. Keeps the main activity strip
    /// and stop button calm while the MCP pill shows its own compact connecting indicator.
    var isOnlyEnablingMCPDefaults: Bool {
        busy
            && !startupPending
            && promptState != "running"
            && queuedPrompts.isEmpty
            && (mcp?.enablingDefaults == true || status == "Enabling default MCP servers…")
    }

    /// True while the host is busy solely because of MCP work (default startup or popover
    /// enable/sign-in/logout) with no model turn running or prompt queued. Used by
    /// blank-pane and sidebar unread tracking so toggling/signing into MCP never exits a
    /// blank draft or marks the session unread.
    var isOnlyMCPWork: Bool {
        busy
            && !startupPending
            && promptState != "running"
            && queuedPrompts.isEmpty
            && (mcp?.busy == true || status == "Enabling default MCP servers…")
    }

    /// Whether a turn or user-initiated action (not quiet default-on MCP startup) is active
    /// for the composer strip and stop button.
    var hasActiveWork: Bool {
        (busy && !isOnlyEnablingMCPDefaults) || promptState == "running"
    }

    /// Whether a model turn or non-MCP work is active (for blank-pane and sidebar status).
    var hasActiveTurn: Bool {
        (busy && !isOnlyMCPWork) || promptState == "running"
    }

    /// The turn status the strip shows, worded as the terminal status bar words it,
    /// short of what only the terminal editor tracks (tool rows, sub-agents).
    var phase: String {
        // Only once a message waits on it: an idle session that is still starting is idle.
        if startupPending { return busy ? ComposerStatus.startupPhase : "" }
        if promptState != "running" {
            if busy, !isOnlyEnablingMCPDefaults, let mcp, mcp.busy {
                let text = status.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: "…", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { return text }
            }
            return ""
        }
        if promptKind != "user", !prompt.isEmpty { return prompt }
        let text = status.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespaces)
        let phase = text.components(separatedBy: " · ").first ?? ""
        return phase.isEmpty ? "Thinking" : phase
    }

    /// Messages waiting while a turn runs: steering ones and the rest.
    var pendingCounts: (steering: Int, queued: Int) {
        guard busy else { return (0, 0) }
        var typed = queuedModes.filter { ["queue", "steering", "interrupt", "shell"].contains($0) }
        // While starting or waiting on MCP before turn 1, the first message (in whatever
        // mode) is the one about to run, not one in line behind an active turn.
        if (startupPending || (promptState != "running" && mcp?.busy == true)), !typed.isEmpty {
            typed.removeFirst()
        }
        let steering = typed.filter { $0 == "steering" }.count
        return (steering, typed.count - steering)
    }

    /// What the status strip says while no turn runs: how the last turn ended and the
    /// session's name, or, for a session with neither yet, the tips to rotate.
    var stripIdle: StripIdle {
        let name = sessionTitle
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let outcome = StripIdle.Outcome(rawValue: turnOutcome)
        if !name.isEmpty || outcome != nil {
            return .title(outcome: outcome, name: name)
        }
        // A session that has run anything is no longer new, whatever tips it last sent.
        return tips.isEmpty || !promptState.isEmpty ? .empty : .tips(tips)
    }

    /// Only replace generic model phases. A command prompt, retry, failure or more
    /// specific tool phase should still explain what the parent is doing.
    func activityPhase(activeAgents: Int, needsApproval: Bool) -> String {
        let base = phase
        guard !startupPending, promptState == "running", promptKind == "user" else { return base }
        if needsApproval, !ActivityState.isAttention(base), !base.lowercased().contains("error") {
            return "Waiting for approval"
        }
        guard activeAgents > 0 else { return base }
        let waitingOnAgents = base.hasPrefix("Waiting for ")
            && (base.hasSuffix(" sub-agent") || base.hasSuffix(" sub-agents"))
        guard waitingOnAgents || ["Waiting for model", "Thinking", "Working", "Delegating"].contains(base)
        else { return base }
        return "Working with \(activeAgents) agent\(activeAgents == 1 ? "" : "s")"
    }

    func composerStatus(
        sendMode: String, sendModeOnce: Bool, activeAgents: Int = 0, needsApproval: Bool = false
    ) -> ComposerStatus {
        let counts = pendingCounts
        return ComposerStatus(
            busy: hasActiveWork,
            phase: activityPhase(activeAgents: activeAgents, needsApproval: needsApproval),
            sendMode: sendMode,
            sendModeOnce: sendModeOnce,
            starting: startupPending && busy,
            steeringPending: counts.steering,
            queued: counts.queued,
            jobs: jobCount,
            btwRunning: asidesRunning,
            btwReady: asidesReady,
            cacheNote: "")
    }
}
