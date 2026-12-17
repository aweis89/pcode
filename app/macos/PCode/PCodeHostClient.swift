import Darwin
import Foundation

/// Structured diff payload (`EditPreview` morphs into `EditCompleted` under the same `call_id`,
/// coalescing with the matching `edit_file` / `write_file` tool call).
struct PCodeDiffPayload: Equatable {
    let callID: String
    let path: String
    let operation: String
    let patch: String
    let added: Int
    let removed: Int
    let isPreview: Bool
    let truncated: Bool
    let depth: Int
    let toolName: String
    let failed: Bool
    let elapsedSeconds: Double?

    init(
        callID: String,
        path: String,
        operation: String,
        patch: String,
        added: Int,
        removed: Int,
        isPreview: Bool,
        truncated: Bool,
        depth: Int,
        toolName: String = "",
        failed: Bool = false,
        elapsedSeconds: Double? = nil
    ) {
        self.callID = callID
        self.path = path
        self.operation = operation
        self.patch = patch
        self.added = added
        self.removed = removed
        self.isPreview = isPreview
        self.truncated = truncated
        self.depth = depth
        self.toolName = toolName
        self.failed = failed
        self.elapsedSeconds = elapsedSeconds
    }

    var rawToolName: String {
        !toolName.isEmpty ? toolName : (operation.isEmpty ? "edit_file" : operation)
    }

    var displayToolName: String {
        PCodePeekToolCall.friendlyToolName(for: rawToolName)
    }

    var formattedElapsed: String? {
        guard let elapsedSeconds, elapsedSeconds > 0 else { return nil }
        if elapsedSeconds < 1 {
            return String(format: "%.2fs", elapsedSeconds)
        }
        if elapsedSeconds < 60 {
            return String(format: "%.1fs", elapsedSeconds)
        }
        let mins = Int(elapsedSeconds) / 60
        let secs = Int(elapsedSeconds) % 60
        return String(format: "%dm%02ds", mins, secs)
    }
}

/// Why a turn is continuing an earlier turn rather than starting a new user request.
enum PCodeContinuationKind: String, Equatable, Sendable {
    /// Resuming from a settled checkpoint (tool calls or initial prompt already in history).
    case checkpoint
    /// Retrying a previous turn that failed or was cancelled before anything settled.
    case retry
    /// Resuming after a turn was interrupted mid-tool with an internal state briefing.
    case interruptedTools = "interrupted_tools"
    /// Regenerating the assistant's final response on a completed turn.
    case regenerate
    /// Continuing unsolicited provider background work (`agy acp`).
    case background

    /// Whether this continuation tries again past the previous turn's failure; a regenerated
    /// answer or a provider's background work does not.
    var retriesAFailure: Bool {
        switch self {
        case .checkpoint, .retry, .interruptedTools: return true
        case .regenerate, .background: return false
        }
    }

    /// Concise, user-facing label shown in the transcript continuation divider.
    var label: String {
        switch self {
        case .checkpoint: return "Continued from checkpoint"
        case .retry: return "Retried previous request"
        case .interruptedTools: return "Continued after interrupted tools"
        case .regenerate: return "Regenerated response"
        case .background: return "Continued from background work"
        }
    }
}

/// Unified domain event decoded from both saved `transcript.jsonl` (flat fields)
/// and live `pcode.host` Unix socket RPC notifications (nested `fields` under `$event`).
enum PCodeHostEvent: Equatable {
    case turnStarted(
        prompt: String,
        isSide: Bool,
        runID: String,
        continuation: PCodeContinuationKind? = nil,
        source: String = "")
    case textDelta(String)
    case message(markdown: String)
    case thinkingDelta(String)
    case thinking(text: String, elapsedSeconds: Double?)
    case toolStarted(
        callID: String,
        parentCallID: String,
        name: String,
        detail: String,
        command: String,
        purpose: String,
        arguments: String = "",
        agent: String = "",
        task: String = "",
        activity: String = "",
        isBackgroundJob: Bool = false,
        toolKind: String = "",
        mcpServer: String = "",
        mcpTool: String = "")
    case toolSummary(
        callID: String,
        parentCallID: String,
        name: String,
        detail: String,
        command: String,
        failed: Bool,
        elapsedSeconds: Double?,
        error: String,
        result: String?,
        isBackgroundJob: Bool,
        exitCode: Int? = nil,
        isJobFinished: Bool = false,
        toolKind: String = "",
        mcpServer: String = "",
        mcpTool: String = "",
        outcome: String = "",
        purpose: String = "")
    case commandOutput(callID: String, command: String, output: String)
    /// `successor` (on a clear, where `path` is empty) is the call that now runs the previewed
    /// arguments: its row takes the preview's place instead of the preview vanishing.
    case editPreview(callID: String, path: String, text: String, kind: String, successor: String = "")
    case editCompleted(
        callID: String,
        parentCallID: String,
        path: String,
        operation: String,
        patch: String,
        added: Int,
        removed: Int,
        truncated: Bool)
    case workerStatus(
        callID: String,
        workerID: String,
        question: String?,
        answered: Bool?,
        status: String?,
        fallback: String? = nil,
        tokens: Int? = nil,
        review: String? = nil,
        workspace: String? = nil,
        model: String? = nil,
        lead: String? = nil,
        reason: String? = nil)
    case childText(callID: String, text: String, thinking: Bool, start: Bool)
    case childPlan(callID: String, items: [PCodePlanItem])
    case turnEnded(status: PCodePeekTurn.Status, error: String? = nil)
    case user(text: String, source: String = "")
    case shellResult(command: String, output: String, failed: Bool, elapsedSeconds: Double?)
    case dropOutput(callID: String)
    case note(String)
    case warning(String)
    case error(String)
    case conversationReset
    /// The whole settled conversation, replacing what is shown (`history`: the host loaded a
    /// resumed session, switched to another, or moved to another branch).
    case history([PCodeHostEvent])
    /// A `state` notify: the session fields that changed since the last one.
    case sessionState(PCodeHostSessionDelta)
    /// The conversation's identity or settings changed (`session_changed`); carries the host's current session id.
    case sessionChanged(String)
    /// `/show-thinking` changed on the host (`thinking_mode`); carries pcode's mode name.
    case thinkingMode(String)
    /// Model, effort, and context window usage for the native window titlebar (`session_metadata`).
    case sessionMetadata(
        model: String,
        effort: String,
        context: String,
        rateLimitFallbackFrom: String = "",
        team: PCodeModelTeamInfo? = nil)
    /// What the session started with, for the session pane (`session_context`).
    case sessionContext(PCodeSessionContext)

    /// Suffix Python's `observer_history` appends when capping non-shell Activity tool arguments.
    static let observerArgumentTruncationNote = "\n… [arguments truncated at 8 KiB]"

    /// Whether `existing` (e.g. a disk preload read directly from `transcript.jsonl`) already
    /// covers `incoming` (e.g. a host welcome built by `observer_history`, which may strip or
    /// 8 KiB-cap `ToolStarted.arguments`). Asymmetric: a richer disk history must not be skipped
    /// when only a stripped welcome was applied before it.
    static func history(_ existing: [PCodeHostEvent], covers incoming: [PCodeHostEvent]) -> Bool {
        guard existing.count == incoming.count else { return false }
        let sharesStorage = existing.withUnsafeBufferPointer { lhs in
            incoming.withUnsafeBufferPointer { rhs in
                lhs.baseAddress == rhs.baseAddress && lhs.count == rhs.count
            }
        }
        if sharesStorage { return true }
        for index in existing.indices {
            if existing[index] != incoming[index] && !existing[index].covers(incoming[index]) {
                return false
            }
        }
        return true
    }

    /// Whether `self` holds all information in `other`, allowing `other` to carry stripped or
    /// observer-truncated `ToolStarted.arguments`.
    func covers(_ other: PCodeHostEvent) -> Bool {
        if self == other { return true }
        guard case .toolStarted(
            let callID, let parentCallID, let name, let detail, let command, let purpose,
            let existingArgs, let agent, let task, let activity, let isBackgroundJob,
            let toolKind, let mcpServer, let mcpTool
        ) = self,
        case .toolStarted(
            let otherCallID, let otherParentCallID, let otherName, let otherDetail,
            let otherCommand, let otherPurpose, let incomingArgs, let otherAgent,
            let otherTask, let otherActivity, let otherIsBackgroundJob,
            let otherToolKind, let otherMCPServer, let otherMCPTool
        ) = other else {
            return false
        }
        guard callID == otherCallID,
              parentCallID == otherParentCallID,
              name == otherName,
              detail == otherDetail,
              command == otherCommand,
              purpose == otherPurpose,
              agent == otherAgent,
              task == otherTask,
              activity == otherActivity,
              isBackgroundJob == otherIsBackgroundJob,
              toolKind == otherToolKind,
              mcpServer == otherMCPServer,
              mcpTool == otherMCPTool else {
            return false
        }
        return incomingArgs.isEmpty || Self.isObserverTruncated(incomingArgs, of: existingArgs)
    }

    private static func isObserverTruncated(_ incoming: String, of existing: String) -> Bool {
        let noteUTF8 = observerArgumentTruncationNote.utf8
        let incomingUTF8 = incoming.utf8
        guard incomingUTF8.count > noteUTF8.count else { return false }
        let split = incomingUTF8.index(incomingUTF8.endIndex, offsetBy: -noteUTF8.count)
        guard incomingUTF8[split...].elementsEqual(noteUTF8) else { return false }
        let prefixUTF8 = incomingUTF8[..<split]
        let existingUTF8 = existing.utf8
        guard existingUTF8.count > prefixUTF8.count else { return false }
        return existingUTF8.starts(with: prefixUTF8)
    }
}

/// Parsing helpers for displaying `session_metadata` in the native title bar.
enum PCodeSessionMetadataDisplay {
    /// Splits `"provider:model"` on the first colon when both sides are non-empty.
    static func splitModel(_ raw: String) -> (provider: String?, name: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else {
            return (nil, trimmed)
        }
        let provider = String(trimmed[..<colon])
        let name = String(trimmed[trimmed.index(after: colon)...])
        guard !provider.isEmpty, !name.isEmpty else {
            return (nil, trimmed)
        }
        return (provider, name)
    }

    /// Returns the effort label when active, or nil when empty or `"n/a"`.
    static func normalizedEffort(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "n/a" else { return nil }
        return trimmed
    }

    /// Parses `"used/limit"` (e.g. `"42k/200k"`, `"~1.2m/2m"`) into a clamped `0...1` ratio.
    static func contextFillRatio(_ raw: String) -> Double? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "·", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let used = parseCompactTokens(String(parts[0])),
              let limit = parseCompactTokens(String(parts[1])),
              limit > 0
        else { return nil }
        return min(max(used / limit, 0), 1)
    }

    private static func parseCompactTokens(_ raw: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("~") { text.removeFirst() }
        guard !text.isEmpty else { return nil }
        let multiplier: Double
        if let last = text.last?.lowercased(), last == "k" || last == "m" || last == "b" {
            text.removeLast()
            switch last {
            case "k": multiplier = 1_000
            case "m": multiplier = 1_000_000
            default: multiplier = 1_000_000_000
            }
        } else {
            multiplier = 1
        }
        guard let value = Double(text), value.isFinite, value >= 0 else { return nil }
        return value * multiplier
    }
}

/// One user message waiting to be delivered to the model (either steering the active turn
/// or queued for the next turn).
struct PCodePendingPrompt: Identifiable, Equatable {
    enum Mode: String, Equatable {
        case steering
        case queued
    }

    let id: String
    let text: String
    let mode: Mode
}

/// The `SESSION_FIELDS` (`pcode.controller`) a `state` notify carries that the app tracks.
/// Each is nil when that field did not change; the host sends only what changed.
struct PCodeHostSessionDelta: Equatable {
    var busy: Bool?
    var promptState: String?
    var turnOutcome: String?
    var queuedPrompts: [String]?
    var queuedModes: [String]?

    var isEmpty: Bool {
        busy == nil && promptState == nil && turnOutcome == nil
            && queuedPrompts == nil && queuedModes == nil
    }
}

/// The session state a host observer mirrors: the `state` deltas folded together, plus the
/// session id from the welcome (a `conversation_reset` clears it, as the host does).
struct PCodeHostSessionState: Equatable {
    var sessionID = ""
    var busy = false
    /// `Activity.prompt_state`: "", "running", or how the last prompt ended.
    var promptState = ""
    /// `Activity.turn_outcome`: "", "done", "cancelled" or "failed".
    var turnOutcome = ""
    /// `Activity.queued_prompts` / `queued_modes`: pending user messages waiting for delivery.
    var queuedPrompts: [String] = []
    var queuedModes: [String] = []

    /// User-typed pending messages (steering or queued), skipping internal wake/continue modes.
    var pendingPrompts: [PCodePendingPrompt] {
        var result: [PCodePendingPrompt] = []
        var seen: [String: Int] = [:]
        for (idx, text) in queuedPrompts.enumerated() {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let rawMode = idx < queuedModes.count ? queuedModes[idx] : "queue"
            let mode: PCodePendingPrompt.Mode
            switch rawMode {
            case "steering":
                mode = .steering
            case "queue", "interrupt", "shell":
                mode = .queued
            default:
                continue
            }
            let baseKey = "\(mode.rawValue):\(trimmed)"
            let occurrence = seen[baseKey, default: 0]
            seen[baseKey] = occurrence + 1
            result.append(PCodePendingPrompt(
                id: "\(baseKey)#\(occurrence)",
                text: trimmed,
                mode: mode))
        }
        return result
    }

    init() {}

    /// The state a host reports at handshake, before its catch-up calls are folded in.
    init(welcome: PCodeHostSocketClient.Welcome) {
        sessionID = welcome.sessionID
        busy = welcome.hostState == "working"
        if busy { promptState = "running" }
        queuedPrompts = welcome.queuedPrompts
        queuedModes = welcome.queuedModes
    }

    /// Fold one host event in; returns whether anything changed.
    @discardableResult
    mutating func apply(_ event: PCodeHostEvent) -> Bool {
        let before = self
        switch event {
        case .sessionState(let delta):
            if let busy = delta.busy { self.busy = busy }
            if let promptState = delta.promptState { self.promptState = promptState }
            if let turnOutcome = delta.turnOutcome { self.turnOutcome = turnOutcome }
            if let queuedPrompts = delta.queuedPrompts { self.queuedPrompts = queuedPrompts }
            if let queuedModes = delta.queuedModes { self.queuedModes = queuedModes }
        case .sessionChanged(let id):
            if !id.isEmpty { sessionID = id }
        case .conversationReset:
            sessionID = ""
            turnOutcome = ""
            queuedPrompts = []
            queuedModes = []
        default:
            break
        }
        return self != before
    }
}

/// Dual-format event decoder for `transcript.jsonl` and live `pcode.host` RPC notifications.
enum PCodeHostEventDecoder {
    /// Classify a `turn_started` record or RPC kwargs as a continuation when it resumes
    /// an earlier turn rather than starting a new user request.
    static func decodeContinuationKind(
        from fields: [String: Any],
        prompt: String = ""
    ) -> PCodeContinuationKind? {
        if let raw = fields["continue_kind"] as? String, !raw.isEmpty {
            return PCodeContinuationKind(rawValue: raw) ?? .checkpoint
        }
        if (fields["continuation"] as? Bool) == true {
            return .checkpoint
        }
        if let request = fields["request"] as? String, !request.isEmpty {
            return .interruptedTools
        }
        // Older hosts emit `turn_started("", echo: false)` for provider background wakes.
        if prompt.isEmpty, (fields["echo"] as? Bool) == false {
            return .background
        }
        return nil
    }

    /// Decode one line from `transcript.jsonl` (fields spread beside `"kind"`).
    static func decodeJournalRecord(_ record: [String: Any]) -> PCodeHostEvent? {
        guard let kind = record["kind"] as? String else { return nil }
        switch kind {
        case "turn_started":
            guard let prompt = record["prompt"] as? String else { return nil }
            let isAside = (record["aside"] as? Bool) == true
            let hasSidePayload: Bool
            if let b = record["side"] as? Bool {
                hasSidePayload = b
            } else {
                hasSidePayload = (record["side"] != nil)
            }
            let runID = (record["run_id"] as? String) ?? ""
            let isSide = isAside || hasSidePayload
            let continuation = isSide ? nil : decodeContinuationKind(from: record, prompt: prompt)
            let source = (record["source"] as? String) ?? ""
            return .turnStarted(
                prompt: prompt,
                isSide: isSide,
                runID: runID,
                continuation: continuation,
                source: source)
        case "steering":
            // A message the user sent mid-turn, journaled when it was delivered.
            guard let prompt = record["prompt"] as? String, !prompt.isEmpty else { return nil }
            let source = (record["source"] as? String) ?? ""
            return .user(text: prompt, source: source)
        case "turn_completed":
            return .turnEnded(status: .complete)
        case "turn_cancelled":
            return .turnEnded(status: .cancelled)
        case "turn_failed":
            return .turnEnded(
                status: .failed,
                error: journalErrorText(from: record["error"] ?? record["side_error"]))
        default:
            return decodeRuntimeEvent(kind: kind, fields: record)
        }
    }

    /// Format the structured `error` dict stored on a journal `turn_failed` record
    /// (`diagnostics.error_details`) into a concise user-facing error line.
    static func journalErrorText(from value: Any?) -> String? {
        if let raw = value as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let dict = value as? [String: Any] else { return nil }
        let providerMessage = (dict["provider_message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawMessage = (dict["message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = providerMessage.isEmpty ? rawMessage : providerMessage
        let type = (dict["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let status: Int? = {
            guard let num = dict["status"] as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID()
            else { return nil }
            return num.intValue
        }()
        if !message.isEmpty {
            if let status {
                return "HTTP \(status): \(message)"
            }
            if !type.isEmpty && !message.hasPrefix(type) {
                return "\(type): \(message)"
            }
            return message
        }
        var parts: [String] = []
        if !type.isEmpty { parts.append(type) }
        if let status { parts.append("HTTP \(status)") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Decode one live RPC view call (`[method, args, kwargs]` or `notify` message).
    static func decodeRPCCall(method: String, args: [Any], kwargs: [String: Any]) -> PCodeHostEvent? {
        switch method {
        case "turn_started":
            let prompt = (args.first as? String) ?? (kwargs["prompt"] as? String) ?? ""
            let isSide = (kwargs["side"] as? Bool) == true || (kwargs["aside"] as? Bool) == true
            let continuation = isSide ? nil : decodeContinuationKind(from: kwargs, prompt: prompt)
            let source = (kwargs["source"] as? String) ?? ""
            return .turnStarted(
                prompt: prompt,
                isSide: isSide,
                runID: "",
                continuation: continuation,
                source: source)
        case "cancelled":
            return .turnEnded(status: .cancelled)
        case "after_turn":
            let raw = (args.first as? String) ?? (kwargs["outcome"] as? String) ?? "complete"
            let status: PCodePeekTurn.Status
            switch raw {
            case "cancelled": status = .cancelled
            case "failed", "error": status = .failed
            default: status = .complete
            }
            return .turnEnded(status: status)
        case "turn_event":
            guard let first = args.first as? [String: Any],
                  let wrapped = first["$event"] as? [String: Any],
                  let kind = wrapped["kind"] as? String,
                  let fields = wrapped["fields"] as? [String: Any]
            else { return nil }
            return decodeRuntimeEvent(kind: kind, fields: fields)
        case "user":
            if let text = args.first as? String, !text.isEmpty {
                let source = (kwargs["source"] as? String) ?? ""
                return .user(text: text, source: source)
            }
            return nil
        case "shell_result":
            let command = (args.first as? String) ?? (kwargs["command"] as? String) ?? ""
            let output = (args.count > 1 ? args[1] as? String : nil) ?? (kwargs["output"] as? String) ?? ""
            let failed = (kwargs["failed"] as? Bool) == true
            let elapsed = kwargs["elapsed_seconds"] as? Double
            return .shellResult(command: command, output: output, failed: failed, elapsedSeconds: elapsed)
        case "drop_output":
            if let callID = args.first as? String, !callID.isEmpty {
                return .dropOutput(callID: callID)
            }
            return nil
        case "note", "retained_note":
            if let text = args.first as? String, !text.isEmpty {
                return .note(text)
            }
            return nil
        case "warning":
            if let text = args.first as? String, !text.isEmpty {
                return .warning(text)
            }
            return nil
        case "error":
            if let text = args.first as? String, !text.isEmpty {
                return .error(text)
            }
            return nil
        case "conversation_reset":
            return .conversationReset
        case "history":
            guard let records = args.first as? [[String: Any]] else { return nil }
            return .history(records.compactMap(decodeJournalRecord))
        case "state":
            guard let changes = args.first as? [String: Any] else { return nil }
            let delta = PCodeHostSessionDelta(
                busy: changes["busy"] as? Bool,
                promptState: changes["prompt_state"] as? String,
                turnOutcome: changes["turn_outcome"] as? String,
                queuedPrompts: changes["queued_prompts"] as? [String],
                queuedModes: changes["queued_modes"] as? [String])
            // Deltas of only untracked fields (notice, status) are dropped here.
            return delta.isEmpty ? nil : .sessionState(delta)
        case "session_changed":
            return .sessionChanged((args.first as? String) ?? "")
        case "thinking_mode":
            guard let mode = args.first as? String, !mode.isEmpty else { return nil }
            return .thinkingMode(mode)
        case "session_metadata":
            guard let dict = args.first as? [String: Any] else { return nil }
            let model = (dict["model"] as? String) ?? ""
            let effort = (dict["effort"] as? String) ?? ""
            let context = (dict["context"] as? String) ?? ""
            let fallbackFrom = (dict["rate_limit_fallback_from"] as? String) ?? ""
            let team = PCodeModelTeamInfo.decode(dict["team"])
            return .sessionMetadata(
                model: model,
                effort: effort,
                context: context,
                rateLimitFallbackFrom: fallbackFrom,
                team: team)
        case "session_context":
            guard let dict = args.first as? [String: Any] else { return nil }
            return .sessionContext(PCodeSessionContext(payload: dict))
        default:
            // Terminal-only or unknown notifications are ignored safely.
            return nil
        }
    }

    static func decodeRuntimeEvent(kind: String, fields: [String: Any]) -> PCodeHostEvent? {
        switch kind {
        case "TextDelta":
            guard let text = fields["text"] as? String else { return nil }
            return .textDelta(text)
        case "Message":
            guard let markdown = fields["markdown"] as? String else { return nil }
            return .message(markdown: markdown)
        case "RunWarning":
            // Journaled, unlike the host's `warning` view call, so a replay keeps it.
            guard let text = fields["text"] as? String, !text.isEmpty else { return nil }
            return .warning(text)
        case "ThinkingDelta":
            guard let text = fields["text"] as? String else { return nil }
            return .thinkingDelta(text)
        case "Thinking":
            guard let text = fields["text"] as? String else { return nil }
            return .thinking(text: text, elapsedSeconds: (fields["elapsed_seconds"] as? NSNumber)?.doubleValue)
        case "ToolStarted":
            let callID = (fields["call_id"] as? String) ?? ""
            guard !callID.isEmpty else { return nil }
            let name = (fields["name"] as? String) ?? ""
            let command = (fields["command"] as? String) ?? ""
            let toolKind = (fields["tool_kind"] as? String) ?? ""
            let rawArguments = (fields["arguments"] as? String) ?? ""
            let keepArguments = PCodeSessionChangesStore.isSynthesizableEditTool(name)
                || PCodeToolGrouper.isDelegateTool(name)
                || PCodeWorkerPrompt.takesArguments(name)
                || PCodeInspectorCommandsStore.wantsToolArguments(
                    name: name, command: command, toolKind: toolKind, arguments: rawArguments)
            let arguments: String = keepArguments ? rawArguments : ""
            return .toolStarted(
                callID: callID,
                parentCallID: (fields["parent_call_id"] as? String) ?? "",
                name: name,
                detail: (fields["detail"] as? String) ?? "",
                command: command,
                purpose: (fields["purpose"] as? String) ?? "",
                arguments: arguments,
                agent: (fields["agent"] as? String) ?? "",
                task: (fields["task"] as? String) ?? "",
                activity: (fields["activity"] as? String) ?? "",
                isBackgroundJob: (fields["execution"] as? String) == "background",
                toolKind: toolKind,
                mcpServer: (fields["mcp_server"] as? String) ?? "",
                mcpTool: (fields["mcp_tool"] as? String) ?? "")
        case "ToolSummary", "JobFinished":
            let callID = (fields["call_id"] as? String) ?? ""
            return .toolSummary(
                callID: callID,
                parentCallID: (fields["parent_call_id"] as? String) ?? "",
                name: (fields["name"] as? String) ?? "",
                detail: (fields["detail"] as? String) ?? "",
                command: (fields["command"] as? String) ?? "",
                failed: (fields["failed"] as? Bool) == true,
                elapsedSeconds: fields["elapsed_seconds"] as? Double,
                error: (fields["error"] as? String) ?? "",
                result: fields["result"] as? String,
                isBackgroundJob: kind == "JobFinished" || (fields["execution"] as? String) == "background",
                exitCode: PCodePeekToolCall.exitCode(from: fields["exit_code"]),
                isJobFinished: kind == "JobFinished",
                toolKind: (fields["tool_kind"] as? String) ?? (kind == "JobFinished" ? "shell" : ""),
                mcpServer: (fields["mcp_server"] as? String) ?? "",
                mcpTool: (fields["mcp_tool"] as? String) ?? "",
                outcome: (fields["outcome"] as? String) ?? "",
                purpose: (fields["purpose"] as? String) ?? "")
        case "CommandOutput":
            let callID = (fields["call_id"] as? String) ?? ""
            guard !callID.isEmpty else { return nil }
            return .commandOutput(
                callID: callID,
                command: (fields["command"] as? String) ?? "",
                output: (fields["output"] as? String) ?? "")
        case "EditPreview":
            let callID = (fields["call_id"] as? String) ?? ""
            guard !callID.isEmpty else { return nil }
            return .editPreview(
                callID: callID,
                path: (fields["path"] as? String) ?? "",
                text: (fields["text"] as? String) ?? "",
                kind: (fields["kind"] as? String) ?? "edit",
                successor: (fields["successor"] as? String) ?? "")
        case "EditCompleted":
            let callID = (fields["call_id"] as? String) ?? ""
            return .editCompleted(
                callID: callID,
                parentCallID: (fields["parent_call_id"] as? String) ?? "",
                path: (fields["path"] as? String) ?? "",
                operation: (fields["operation"] as? String) ?? "edit",
                patch: (fields["patch"] as? String) ?? "",
                added: (fields["added"] as? Int) ?? 0,
                removed: (fields["removed"] as? Int) ?? 0,
                truncated: (fields["truncated"] as? Bool) == true)
        case "WorkerStatus":
            let callID = (fields["call_id"] as? String) ?? ""
            guard !callID.isEmpty else { return nil }
            let workerID = (fields["worker_id"] as? String) ?? ""
            let question = fields["question"] as? String
            let answered = fields["answered"] as? Bool
            let status = fields["status"] as? String
            let fallback = fields["fallback"] as? String
            let tokens = (fields["tokens"] as? NSNumber)?.intValue
            let review = fields["review"] as? String
            let workspace = fields["workspace"] as? String
            let model = fields["model"] as? String
            return .workerStatus(
                callID: callID,
                workerID: workerID,
                question: question,
                answered: answered,
                status: status,
                fallback: fallback,
                tokens: tokens,
                review: review,
                workspace: workspace,
                model: model,
                lead: fields["lead"] as? String,
                reason: fields["reason"] as? String)
        case "ChildText":
            let callID = (fields["call_id"] as? String) ?? ""
            guard !callID.isEmpty else { return nil }
            let text = (fields["text"] as? String) ?? ""
            let thinking = (fields["thinking"] as? Bool) == true
            let start = (fields["start"] as? Bool) == true
            return .childText(callID: callID, text: text, thinking: thinking, start: start)
        case "ChildPlan":
            let callID = (fields["call_id"] as? String) ?? ""
            guard !callID.isEmpty else { return nil }
            return .childPlan(callID: callID, items: PCodePlanItem.decode(fields["items"]))
        case "PlanUpdated", "PlanPreview", "RunStatus", "CacheBust":
            // Display-only plan/status events do not create permanent transcript items:
            // a plan is a live snapshot, not conversation history.
            return nil
        default:
            return nil
        }
    }
}

/// Minimal sink that `PCodeTranscriptEventReducer` writes raw transcript rows into:
/// `PCodeTranscriptDocumentView` on the main thread for live streaming, and
/// `PCodeTranscriptRawBuilder` off the main thread when pre-reducing settled history.
protocol PCodeTranscriptTarget: AnyObject {
    var rawItems: [PCodeTranscriptItem] { get }
    var showThinking: Bool { get set }
    func indexOfRawItem(id: String) -> Int?
    func isItemExpanded(id: String) -> Bool
    func flushDeferredSettles()
    func flushHeldOpenToolFolds()
    func beginStreamingTurn(
        prompt: String,
        isSide: Bool,
        turnID: String?,
        forcePin: Bool,
        reveal: Bool,
        isMainTurn: Bool,
        label: String,
        fromSide: Bool,
        promptSource: String
    )
    func beginContinuationTurn(
        kind: PCodeContinuationKind,
        turnID: String?,
        forcePin: Bool,
        reveal: Bool
    )
    func appendCompleteMessage(id: String, markdown: String, reveal: Bool)
    func beginStreamingMessage(id: String)
    func appendStreamingDelta(_ delta: String, reveal: Bool)
    func finishStreamingMessage(reveal: Bool)
    func finishStreamingTurn(status: PCodePeekTurn.Status, reveal: Bool, suppressStatusBadge: Bool)
    func markErrorNotesResolved(_ ids: [String])
    @discardableResult
    func upsertItem(_ item: PCodeTranscriptItem, insertAt: Int?, reveal: Bool) -> Int
    func upsertNote(_ item: PCodeTranscriptItem, reveal: Bool)
    func replaceItem(id oldID: String, with item: PCodeTranscriptItem)
    func removeItem(id: String)
    func setItems(_ newItems: [PCodeTranscriptItem], pinToBottom: Bool)
}

extension PCodeTranscriptTarget {
    func beginStreamingTurn(
        prompt: String,
        isSide: Bool = false,
        turnID: String? = nil,
        forcePin: Bool = true,
        reveal: Bool = true,
        isMainTurn: Bool = true,
        label: String = "",
        fromSide: Bool = false,
        promptSource: String = ""
    ) {
        beginStreamingTurn(
            prompt: prompt,
            isSide: isSide,
            turnID: turnID,
            forcePin: forcePin,
            reveal: reveal,
            isMainTurn: isMainTurn,
            label: label,
            fromSide: fromSide,
            promptSource: promptSource)
    }

    @discardableResult
    func upsertItem(_ item: PCodeTranscriptItem, reveal: Bool = false) -> Int {
        upsertItem(item, insertAt: nil, reveal: reveal)
    }

    func finishStreamingTurn(status: PCodePeekTurn.Status, reveal: Bool = true) {
        finishStreamingTurn(status: status, reveal: reveal, suppressStatusBadge: false)
    }
}

extension PCodeTranscriptDocumentView: PCodeTranscriptTarget {}

/// Pre-reduced transcript history built off the main thread (in `PCodeJournalCache` or
/// `PCodeHostSocketClient`'s reader thread), carrying the raw rows, reducer state, and
/// a pre-computed default projection so mounting Peek or switching sessions does no
/// event replay, Markdown parsing, or tool grouping on the main thread.
struct PCodePreparedHistory {
    let rawItems: [PCodeTranscriptItem]
    let streamingTurnCounter: Int
    let streamingMessageCounter: Int
    let showThinkingOverride: Bool?
    let reducerState: PCodeTranscriptEventReducer.State
    let precomputedProjection: PCodeToolGrouper.Projection?
    let projectedAutoExpand: Set<PCodeAutoExpand>
    let projectedGroupTools: Bool
    let projectedDemoteNotes: Bool
    let projectedShowThinking: Bool

    func matchingProjection(
        groupTools: Bool,
        demoteNotes: Bool,
        showThinking: Bool,
        autoExpand: Set<PCodeAutoExpand> = PCodeAutoExpand.load()
    ) -> PCodeToolGrouper.Projection? {
        guard let precomputedProjection,
              autoExpand == projectedAutoExpand,
              groupTools == projectedGroupTools,
              demoteNotes == projectedDemoteNotes,
              showThinking == projectedShowThinking
        else { return nil }
        return precomputedProjection
    }
}

/// Pure, non-AppKit `PCodeTranscriptTarget` used to reduce `[PCodeHostEvent]` into
/// `[PCodeTranscriptItem]` off the main thread.
final class PCodeTranscriptRawBuilder: PCodeTranscriptTarget {
    private(set) var rawItems: [PCodeTranscriptItem] = []
    private var rawItemIndexByID: [String: Int] = [:]
    private(set) var streamingTurnCounter: Int = 0
    private(set) var streamingMessageCounter: Int = 0
    private(set) var showThinkingOverride: Bool?
    private var _showThinking: Bool
    private var lastTurnAnswer: (messageID: String, lastItemID: String, fullMarkdown: String)?
    private var failedTurnTail: (id: String, spacingAfter: CGFloat)?
    private var activeMessageID: String?
    private var activeMessageMarkdown: String = ""

    init(showThinking: Bool = true, initialTurnCounter: Int = 0, initialMessageCounter: Int = 0) {
        self._showThinking = showThinking
        self.streamingTurnCounter = initialTurnCounter
        self.streamingMessageCounter = initialMessageCounter
    }

    var showThinking: Bool {
        get { _showThinking }
        set {
            _showThinking = newValue
            showThinkingOverride = newValue
        }
    }

    func indexOfRawItem(id: String) -> Int? { rawItemIndexByID[id] }
    func isItemExpanded(id: String) -> Bool { false }
    func flushDeferredSettles() {}
    func flushHeldOpenToolFolds() {}

    func setItems(_ newItems: [PCodeTranscriptItem], pinToBottom: Bool) {
        lastTurnAnswer = nil
        failedTurnTail = nil
        activeMessageID = nil
        activeMessageMarkdown = ""
        rawItems = newItems
        rawItemIndexByID.removeAll(keepingCapacity: true)
        for (idx, item) in rawItems.enumerated() {
            rawItemIndexByID[item.id] = idx
        }
    }

    func beginStreamingTurn(
        prompt: String,
        isSide: Bool,
        turnID: String?,
        forcePin: Bool,
        reveal: Bool,
        isMainTurn: Bool,
        label: String,
        fromSide: Bool,
        promptSource: String
    ) {
        finishStreamingMessage(reveal: reveal)
        lastTurnAnswer = nil
        streamingTurnCounter += 1
        failedTurnTail = nil
        let resolvedSource = promptSource.isEmpty ? (fromSide ? "side" : "") : promptSource
        let resolvedLabel = !label.isEmpty
            ? label
            : (isSide ? "/btw" : PCodeTranscriptItem.promptLabel(forSource: resolvedSource))
        let item = PCodeTranscriptItem(
            id: "stream-turn-\(streamingTurnCounter)-prompt",
            payload: .prompt(label: resolvedLabel, text: prompt, isSide: isSide),
            spacingAfter: 12,
            turnID: turnID,
            isMainTurnPrompt: isMainTurn && !isSide,
            promptSource: resolvedSource)
        upsertItem(item, insertAt: nil, reveal: reveal)
    }

    func beginContinuationTurn(
        kind: PCodeContinuationKind,
        turnID: String?,
        forcePin: Bool,
        reveal: Bool
    ) {
        finishStreamingMessage(reveal: reveal)
        lastTurnAnswer = nil
        streamingTurnCounter += 1
        failedTurnTail = nil
        let item = PCodeTranscriptItem(
            id: "stream-turn-\(streamingTurnCounter)-continuation",
            payload: .continuation(kind),
            spacingAfter: 10,
            turnID: turnID,
            isMainTurnPrompt: false)
        upsertItem(item, insertAt: nil, reveal: reveal)
    }

    func appendCompleteMessage(id: String, markdown: String, reveal: Bool) {
        finishStreamingMessage(reveal: reveal)
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let blocks = PCodeTranscriptMarkdown.parseBlocks(markdown)
        let finalItems = PCodeTranscriptDocumentView.streamingItems(
            from: blocks, messageID: id, copyMarkdown: markdown)
        guard !finalItems.isEmpty else { return }
        for item in finalItems {
            let rawIdx = rawItems.count
            rawItems.append(item)
            rawItemIndexByID[item.id] = rawIdx
        }
        if let last = finalItems.last {
            lastTurnAnswer = (id, last.id, markdown)
        }
    }

    func beginStreamingMessage(id: String) {
        finishStreamingMessage(reveal: false)
        activeMessageID = id
        activeMessageMarkdown = ""
    }

    func appendStreamingDelta(_ delta: String, reveal: Bool) {
        guard !delta.isEmpty else { return }
        if activeMessageID == nil {
            streamingMessageCounter += 1
            activeMessageID = "stream-msg-\(streamingMessageCounter)"
            activeMessageMarkdown = ""
        }
        activeMessageMarkdown.append(delta)
    }

    func finishStreamingMessage(reveal: Bool) {
        guard let id = activeMessageID else { return }
        let markdown = activeMessageMarkdown
        activeMessageID = nil
        activeMessageMarkdown = ""
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let blocks = PCodeTranscriptMarkdown.parseBlocks(markdown)
        let finalItems = PCodeTranscriptDocumentView.streamingItems(
            from: blocks, messageID: id, copyMarkdown: markdown)
        guard !finalItems.isEmpty else { return }
        for item in finalItems {
            let rawIdx = rawItems.count
            rawItems.append(item)
            rawItemIndexByID[item.id] = rawIdx
        }
        if let last = finalItems.last {
            lastTurnAnswer = (id, last.id, markdown)
        }
    }

    func finishStreamingTurn(status: PCodePeekTurn.Status, reveal: Bool, suppressStatusBadge: Bool) {
        finishStreamingMessage(reveal: reveal)
        let answer = lastTurnAnswer
        lastTurnAnswer = nil
        if status != .complete {
            if !suppressStatusBadge {
                let item = PCodeTranscriptItem(
                    id: "stream-turn-\(streamingTurnCounter)-status-\(rawItems.count)",
                    payload: .status(status),
                    spacingAfter: 22)
                upsertItem(item, insertAt: nil, reveal: reveal)
            } else if let lastRawIdx = rawItems.indices.last {
                let last = rawItems[lastRawIdx]
                failedTurnTail = (id: last.id, spacingAfter: last.spacingAfter)
                rawItems[lastRawIdx] = last.withSpacingAfter(PCodeTranscriptDocumentView.turnEndSpacing)
            }
        } else {
            if let answer,
               let lastRawIdx = rawItems.indices.last,
               rawItems[lastRawIdx].id == answer.lastItemID
            {
                if case .prose(let md, let refDefs, let copyMD, _, let indent, nil) = rawItems[lastRawIdx].payload,
                   indent.quoteDepth == 0
                {
                    rawItems[lastRawIdx] = PCodeTranscriptItem(
                        id: answer.lastItemID,
                        payload: .prose(
                            markdown: md,
                            referenceDefinitions: refDefs,
                            copyMarkdown: copyMD ?? answer.fullMarkdown,
                            showCopyButton: true,
                            indent: indent,
                            quoteCopyText: nil),
                        spacingAfter: 28,
                        revision: rawItems[lastRawIdx].revision &+ 1,
                        depth: rawItems[lastRawIdx].depth,
                        turnID: rawItems[lastRawIdx].turnID)
                    return
                } else {
                    rawItems[lastRawIdx] = rawItems[lastRawIdx].withSpacingAfter(4)
                    let actionsItem = PCodeTranscriptItem(
                        id: "\(answer.messageID)-actions",
                        payload: .answerActions(copyMarkdown: answer.fullMarkdown),
                        spacingAfter: 28)
                    let rawIdx = rawItems.count
                    rawItems.append(actionsItem)
                    rawItemIndexByID[actionsItem.id] = rawIdx
                    return
                }
            }
            if let lastRawIdx = rawItems.indices.last {
                rawItems[lastRawIdx] = rawItems[lastRawIdx].withSpacingAfter(28)
            }
        }
    }

    func markErrorNotesResolved(_ ids: [String]) {
        for id in ids {
            guard let rawIdx = rawItemIndexByID[id],
                  case .note(let text, .error) = rawItems[rawIdx].payload
            else { continue }
            upsertItem(rawItems[rawIdx].withPayload(.note(text: text, tone: .resolvedError)), insertAt: nil, reveal: false)
        }
    }

    @discardableResult
    func upsertItem(_ item: PCodeTranscriptItem, insertAt: Int?, reveal: Bool) -> Int {
        if let rawIdx = rawItemIndexByID[item.id] {
            let prev = rawItems[rawIdx]
            let bumpedRev = (prev.kind == item.kind) ? max(item.revision, prev.revision &+ 1) : item.revision
            rawItems[rawIdx] = PCodeTranscriptItem(
                id: item.id,
                payload: item.payload,
                spacingAfter: item.spacingAfter,
                revision: bumpedRev,
                depth: item.depth)
            return rawIdx
        }
        let targetIdx = insertAt.map { min(max(0, $0), rawItems.count) } ?? rawItems.count
        if targetIdx == rawItems.count {
            rawItems.append(item)
            rawItemIndexByID[item.id] = targetIdx
        } else {
            rawItems.insert(item, at: targetIdx)
            for idx in targetIdx..<rawItems.count {
                rawItemIndexByID[rawItems[idx].id] = idx
            }
        }
        return targetIdx
    }

    func upsertNote(_ item: PCodeTranscriptItem, reveal: Bool) {
        if let tail = failedTurnTail,
           rawItems.last?.id == tail.id,
           rawItemIndexByID[item.id] == nil
        {
            let lastIdx = rawItems.count - 1
            rawItems[lastIdx] = rawItems[lastIdx].withSpacingAfter(tail.spacingAfter)
            failedTurnTail = (id: item.id, spacingAfter: item.spacingAfter)
            upsertItem(item.withSpacingAfter(PCodeTranscriptDocumentView.turnEndSpacing), insertAt: nil, reveal: reveal)
            return
        }
        upsertItem(item, insertAt: nil, reveal: reveal)
    }

    func replaceItem(id oldID: String, with item: PCodeTranscriptItem) {
        guard oldID != item.id, let rawIdx = rawItemIndexByID[oldID], rawItemIndexByID[item.id] == nil else {
            upsertItem(item, insertAt: nil, reveal: false)
            return
        }
        rawItems[rawIdx] = item
        rawItemIndexByID.removeValue(forKey: oldID)
        rawItemIndexByID[item.id] = rawIdx
    }

    func removeItem(id: String) {
        guard let rawIdx = rawItemIndexByID.removeValue(forKey: id) else { return }
        rawItems.remove(at: rawIdx)
        for idx in rawIdx..<rawItems.count {
            rawItemIndexByID[rawItems[idx].id] = idx
        }
    }
}

/// Stateful event reducer that maps `PCodeHostEvent`s into ID-addressed mutations on
/// `PCodeTranscriptDocumentView`:
/// - `call_id` upserts (`ToolStarted` -> `CommandOutput`/`EditPreview` -> `ToolSummary`/`JobFinished`/`EditCompleted`)
/// - `parent_call_id` flattened nesting (`depth = 1`, with orphan buffering when child arrives before parent)
/// - `ThinkingDelta` / `Thinking` collapsed-by-default thinking cards
final class PCodeTranscriptEventReducer {
    static let maxCommandOutputLines = 80

    struct State {
        let messageCounter: Int
        let toolCounter: Int
        let thinkingCounter: Int
        let noteCounter: Int
        let streamedTextInCurrentMessage: Bool
        let turnAlreadyTerminated: Bool
        let emittedErrorNoteInCurrentTurn: Bool
        let failureNoteIDs: [String]
        let retriedFailureNoteIDs: [String]
        let hostTurnOutcome: String
        let currentTurnIsSide: Bool
        let activeThinkingID: String?
        let activeThinkingText: String
        let activeThinkingStartedAt: Date?
        let activeShellModeCallID: String?
        let toolCallsByID: [String: PCodePeekToolCall]
        let diffsByCallID: [String: PCodeDiffPayload]
        let toolDepthByID: [String: Int]
        let pendingChildrenByParent: [String: [PCodeTranscriptItem]]
        let handoffPreviewIDBySuccessor: [String: String]
        let jobCallIDByJobID: [String: String]
        let activeBackgroundJobCallIDs: Set<String>
        let jobWaitTargetByCallID: [String: (target: String, streams: Bool)]
        let jobCallIDsLaunchedThisTurn: Set<String>
        let pendingJobHandleStarts: [String: (startedAt: Date?, command: String, purpose: String)]
    }

    private weak var documentView: PCodeTranscriptDocumentView?
    private weak var targetOverride: (any PCodeTranscriptTarget)?
    private var currentTarget: (any PCodeTranscriptTarget)? { targetOverride ?? documentView }
    private var messageCounter = 0
    private var toolCounter = 0
    private var thinkingCounter = 0
    private var noteCounter = 0
    private var streamedTextInCurrentMessage = false
    private var turnAlreadyTerminated = false
    private var emittedErrorNoteInCurrentTurn = false
    /// Error notes since the last turn began, and those of a failure a running retry
    /// (`/continue`, or the automatic one after signing in again) is trying to get past.
    /// When the retry completes, its failure is history: the notes turn calm.
    private var failureNoteIDs: [String] = []
    private var retriedFailureNoteIDs: [String] = []
    /// The host's `turn_outcome`, from its state pushes. A live `after_turn` carries no
    /// outcome (it decodes as complete), and the host pushes `"failed"` before it, so this
    /// is how a live failure ends as one, as it does when replayed from the journal.
    private var hostTurnOutcome = ""
    /// Whether the turn running now is a side thread's, whose end says nothing about a retry.
    private var currentTurnIsSide = false
    private var activeThinkingID: String?
    private var activeThinkingText: String = ""
    /// Wall-clock start of the live thinking block (nil while replaying history).
    private var activeThinkingStartedAt: Date?
    private var activeShellModeCallID: String?
    private var toolCallsByID: [String: PCodePeekToolCall] = [:]
    // Count the same live calls as the transcript. A worker status can arrive
    // before its final tool summary; the Inspector has its own lifecycle.
    var onActiveAgentCount: ((Int) -> Void)?
    var onWorkerActivity: (([PCodeWorkerActivity]) -> Void)?
    private var activeWorkers: [String: PCodeWorkerActivity] = [:] {
        didSet {
            guard oldValue != activeWorkers else { return }
            let ordered = activeWorkers.keys.sorted { (toolCallsByID[$0]?.id ?? 0) < (toolCallsByID[$1]?.id ?? 0) }
            onWorkerActivity?(ordered.compactMap { activeWorkers[$0] })
        }
    }
    private var liveDelegates: Set<String> = [] {
        didSet {
            if oldValue.count != liveDelegates.count { onActiveAgentCount?(liveDelegates.count) }
        }
    }
    private var diffsByCallID: [String: PCodeDiffPayload] = [:]
    private var toolDepthByID: [String: Int] = [:]
    private var pendingChildrenByParent: [String: [PCodeTranscriptItem]] = [:]
    /// A cleared edit preview (`edit-preview:N`) still shown, keyed by the `call_id` about to
    /// run it: that call's `ToolStarted` turns the preview row into its own row, so an edit
    /// is one row from its first streamed line to its result rather than a row that vanishes
    /// and another that appears.
    private var handoffPreviewIDBySuccessor: [String: String] = [:]
    /// Maps a registry background job ID (e.g. `"j42"`) to the `call_id` that launched it,
    /// so its later `JobFinished` updates that row in place instead of appending beneath the answer.
    private var jobCallIDByJobID: [String: String] = [:]
    /// `call_id`s of background shell jobs still running (kept spinning across `turnEnded`
    /// until `JobFinished` settles them in place).
    private var activeBackgroundJobCallIDs: Set<String> = []
    /// A `wait_for_job` or `job_output` call folded into the row of the job it inspects,
    /// keyed by that call's `call_id` (`foldedJobWaitTarget`).
    private var jobWaitTargetByCallID: [String: (target: String, streams: Bool)] = [:]
    /// Only nearby launch rows from this turn may grow a live output line.
    private var jobCallIDsLaunchedThisTurn: Set<String> = []
    /// Top-level `wait_for_job`/`job_output` calls whose first `ToolStarted` did not name a
    /// job id yet; held off-screen until the id arrives so a folded wait never flashes a row.
    private var pendingJobHandleStarts: [String: (startedAt: Date?, command: String, purpose: String)] = [:]

    init(documentView: PCodeTranscriptDocumentView) {
        self.documentView = documentView
    }

    private init(target: any PCodeTranscriptTarget) {
        self.targetOverride = target
    }

    private func snapshotState() -> State {
        State(
            messageCounter: messageCounter,
            toolCounter: toolCounter,
            thinkingCounter: thinkingCounter,
            noteCounter: noteCounter,
            streamedTextInCurrentMessage: streamedTextInCurrentMessage,
            turnAlreadyTerminated: turnAlreadyTerminated,
            emittedErrorNoteInCurrentTurn: emittedErrorNoteInCurrentTurn,
            failureNoteIDs: failureNoteIDs,
            retriedFailureNoteIDs: retriedFailureNoteIDs,
            hostTurnOutcome: hostTurnOutcome,
            currentTurnIsSide: currentTurnIsSide,
            activeThinkingID: activeThinkingID,
            activeThinkingText: activeThinkingText,
            activeThinkingStartedAt: activeThinkingStartedAt,
            activeShellModeCallID: activeShellModeCallID,
            toolCallsByID: toolCallsByID,
            diffsByCallID: diffsByCallID,
            toolDepthByID: toolDepthByID,
            pendingChildrenByParent: pendingChildrenByParent,
            handoffPreviewIDBySuccessor: handoffPreviewIDBySuccessor,
            jobCallIDByJobID: jobCallIDByJobID,
            activeBackgroundJobCallIDs: activeBackgroundJobCallIDs,
            jobWaitTargetByCallID: jobWaitTargetByCallID,
            jobCallIDsLaunchedThisTurn: jobCallIDsLaunchedThisTurn,
            pendingJobHandleStarts: pendingJobHandleStarts)
    }

    private func restoreState(_ state: State) {
        messageCounter = state.messageCounter
        toolCounter = state.toolCounter
        thinkingCounter = state.thinkingCounter
        noteCounter = state.noteCounter
        streamedTextInCurrentMessage = state.streamedTextInCurrentMessage
        turnAlreadyTerminated = state.turnAlreadyTerminated
        emittedErrorNoteInCurrentTurn = state.emittedErrorNoteInCurrentTurn
        failureNoteIDs = state.failureNoteIDs
        retriedFailureNoteIDs = state.retriedFailureNoteIDs
        hostTurnOutcome = state.hostTurnOutcome
        currentTurnIsSide = state.currentTurnIsSide
        activeThinkingID = state.activeThinkingID
        activeThinkingText = state.activeThinkingText
        activeThinkingStartedAt = state.activeThinkingStartedAt
        activeShellModeCallID = state.activeShellModeCallID
        toolCallsByID = state.toolCallsByID
        activeWorkers.removeAll()
        liveDelegates.removeAll()
        diffsByCallID = state.diffsByCallID
        toolDepthByID = state.toolDepthByID
        pendingChildrenByParent = state.pendingChildrenByParent
        handoffPreviewIDBySuccessor = state.handoffPreviewIDBySuccessor
        jobCallIDByJobID = state.jobCallIDByJobID
        activeBackgroundJobCallIDs = state.activeBackgroundJobCallIDs
        jobWaitTargetByCallID = state.jobWaitTargetByCallID
        jobCallIDsLaunchedThisTurn = state.jobCallIDsLaunchedThisTurn
        pendingJobHandleStarts = state.pendingJobHandleStarts
    }

    /// Reduce settled history events into raw rows and a default projection off the main thread.
    static func prepareHistory(
        _ events: [PCodeHostEvent],
        showThinking: Bool? = nil,
        preproject: Bool = true
    ) -> PCodePreparedHistory {
        let builder = PCodeTranscriptRawBuilder(showThinking: showThinking ?? true)
        let reducer = PCodeTranscriptEventReducer(target: builder)
        for event in events {
            reducer.apply(event, reveal: false, isLive: false)
        }
        reducer.finishActiveStreamIfNeeded(in: builder, reveal: false)
        reducer.settleRunningItems(failed: false, includeBackgroundJobs: true, in: builder)

        let projectShowThinking = builder.showThinkingOverride ?? showThinking ?? PCodeThinkingVisibility.loadDefaultFromPreferences()
        let projection: PCodeToolGrouper.Projection?
        let autoExpand = PCodeAutoExpand.load()
        if preproject {
            let rawProjection = PCodeToolGrouper.project(
                rawItems: builder.rawItems,
                groupTools: true,
                hideThinking: !projectShowThinking,
                expandedGroupIDs: [],
                absorbPulses: [:],
                heldOpenIDs: [],
                demoteNotes: true,
                expandedNoteIDs: [], expansion: .init(automatic: autoExpand))
            var items = rawProjection.items
            PCodeTranscriptDocumentView.normalizeStackedToolSpacings(&items)
            projection = PCodeToolGrouper.Projection(
                items: items,
                groupIDByRawItemID: rawProjection.groupIDByRawItemID,
                narrationIDByRawItemID: rawProjection.narrationIDByRawItemID)
        } else {
            projection = nil
        }

        return PCodePreparedHistory(
            rawItems: builder.rawItems,
            streamingTurnCounter: builder.streamingTurnCounter,
            streamingMessageCounter: builder.streamingMessageCounter,
            showThinkingOverride: builder.showThinkingOverride,
            reducerState: reducer.snapshotState(),
            precomputedProjection: projection,
            projectedAutoExpand: autoExpand,
            projectedGroupTools: true,
            projectedDemoteNotes: true,
            projectedShowThinking: projectShowThinking)
    }

    /// Apply a history that was pre-reduced off the main thread in `prepareHistory`.
    func loadPreparedHistory(_ prepared: PCodePreparedHistory, showThinking: Bool? = nil) {
        guard let doc = documentView else { return }
        restoreState(prepared.reducerState)
        doc.setPreparedHistory(prepared, showThinking: showThinking, pinToBottom: true)
    }

    func reset() {
        messageCounter = 0
        toolCounter = 0
        thinkingCounter = 0
        noteCounter = 0
        streamedTextInCurrentMessage = false
        turnAlreadyTerminated = false
        emittedErrorNoteInCurrentTurn = false
        failureNoteIDs.removeAll()
        retriedFailureNoteIDs.removeAll()
        hostTurnOutcome = ""
        currentTurnIsSide = false
        activeThinkingID = nil
        activeThinkingText = ""
        activeThinkingStartedAt = nil
        activeShellModeCallID = nil
        toolCallsByID.removeAll()
        activeWorkers.removeAll()
        liveDelegates.removeAll()
        diffsByCallID.removeAll()
        toolDepthByID.removeAll()
        pendingChildrenByParent.removeAll()
        handoffPreviewIDBySuccessor.removeAll()
        jobCallIDByJobID.removeAll()
        activeBackgroundJobCallIDs.removeAll()
        jobWaitTargetByCallID.removeAll()
        jobCallIDsLaunchedThisTurn.removeAll()
        pendingJobHandleStarts.removeAll()
    }

    /// Replace the transcript with settled history and land on its bottom, settling any tools
    /// or edit previews it leaves running. Built in one batch (`reloadHistory`).
    func loadHistory(_ events: [PCodeHostEvent], showThinking: Bool? = nil) {
        guard let doc = documentView else { return }
        reset()
        doc.replaceHostHistory(showThinking: showThinking) { target in
            documentView = target
            defer { documentView = doc }
            for event in events {
                apply(event, reveal: false, isLive: false)
            }
            settleRunningItems(failed: false, includeBackgroundJobs: true, in: target)
        }
    }

    func apply(_ event: PCodeHostEvent, reveal: Bool, isLive: Bool? = nil) {
        guard let doc = currentTarget else { return }
        let liveClock = isLive ?? reveal
        switch event {
        case .conversationReset:
            reset()
            doc.setItems([], pinToBottom: true)

        case .history(let events):
            if documentView != nil && targetOverride == nil {
                loadHistory(events)
            } else {
                reset()
                doc.setItems([], pinToBottom: true)
                for historical in events {
                    apply(historical, reveal: false, isLive: false)
                }
                finishActiveStreamIfNeeded(in: doc, reveal: false)
                settleRunningItems(failed: false, includeBackgroundJobs: true, in: doc)
            }

        case .turnStarted(let prompt, let isSide, let runID, let continuation, let source):
            doc.flushDeferredSettles()
            doc.flushHeldOpenToolFolds()
            settleRunningItems(failed: false, in: doc)
            settleActiveThinking(in: doc, reveal: reveal)
            // A continuation draws into the same turn; a side thread has its own.
            if continuation == nil && !isSide {
                jobCallIDsLaunchedThisTurn.removeAll()
            }
            activeShellModeCallID = nil
            streamedTextInCurrentMessage = false
            turnAlreadyTerminated = false
            emittedErrorNoteInCurrentTurn = false
            hostTurnOutcome = ""
            currentTurnIsSide = isSide
            if !isSide {
                retriedFailureNoteIDs = continuation?.retriesAFailure == true ? failureNoteIDs : []
                failureNoteIDs.removeAll()
            }
            if let continuation, !isSide {
                doc.beginContinuationTurn(
                    kind: continuation,
                    turnID: runID.isEmpty ? nil : runID,
                    forcePin: false,
                    reveal: reveal)
            } else {
                let promptSource = isSide ? "" : source
                doc.beginStreamingTurn(
                    prompt: prompt,
                    isSide: isSide,
                    turnID: runID.isEmpty ? nil : runID,
                    forcePin: false,
                    reveal: reveal,
                    label: PCodeTranscriptItem.promptLabel(forSource: promptSource),
                    promptSource: promptSource)
            }

        case .textDelta(let delta):
            settleActiveThinking(in: doc, reveal: reveal)
            if !streamedTextInCurrentMessage {
                messageCounter += 1
                doc.beginStreamingMessage(id: "host-msg-\(messageCounter)")
                streamedTextInCurrentMessage = true
            }
            doc.appendStreamingDelta(delta, reveal: reveal)

        case .message(let markdown):
            settleActiveThinking(in: doc, reveal: reveal)
            if streamedTextInCurrentMessage {
                // Deltas already carried this assistant message; settle the tail without duplicating.
                streamedTextInCurrentMessage = false
                doc.finishStreamingMessage(reveal: reveal)
            } else {
                messageCounter += 1
                doc.appendCompleteMessage(id: "host-msg-\(messageCounter)", markdown: markdown, reveal: reveal)
            }

        case .thinkingDelta(let delta):
            guard !delta.isEmpty else { return }
            if activeThinkingID == nil {
                thinkingCounter += 1
                activeThinkingID = "host-thinking-\(thinkingCounter)"
                activeThinkingText = ""
                // Only a block streaming in front of the user: a connect's catch-up replay
                // is live but instant, so timing it would always say "1s".
                activeThinkingStartedAt = reveal ? Date() : nil
            }
            let id = activeThinkingID!
            activeThinkingText.append(delta)
            upsertThinking(
                id: id,
                PCodeThinkingPayload(text: activeThinkingText, isStreaming: true),
                in: doc,
                reveal: reveal)

        case .thinking(let text, let elapsedSeconds):
            let id: String
            if let existing = activeThinkingID {
                id = existing
            } else {
                thinkingCounter += 1
                id = "host-thinking-\(thinkingCounter)"
            }
            let measured = elapsedSeconds ?? activeThinkingStartedAt.map { Date().timeIntervalSince($0) }
            activeThinkingID = nil
            activeThinkingText = ""
            activeThinkingStartedAt = nil
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            upsertThinking(
                id: id,
                PCodeThinkingPayload(text: text, isStreaming: false, elapsedSeconds: measured),
                in: doc,
                reveal: reveal)

        case .toolStarted(let callID, let parentCallID, let name, let detail, let command, let purpose, let arguments, _, _, _, let isBackgroundJob, let toolKind, _, _):
            if appendsTopLevelRow(callID: callID, parentCallID: parentCallID, in: doc) {
                // A retried request can skip the `Thinking` marker; never leave a block pulsing.
                settleActiveThinking(in: doc, reveal: reveal)
                finishActiveStreamIfNeeded(in: doc, reveal: reveal)
            }
            if let target = foldedJobWaitTarget(
                callID: callID, parentCallID: parentCallID, name: name, detail: detail)
            {
                pendingJobHandleStarts.removeValue(forKey: callID)
                jobWaitTargetByCallID[callID] = (
                    target, name.lowercased() == "wait_for_job" && canStreamJobWait(into: target, in: doc))
                // An earlier `ToolStarted` that did not name the job yet may have drawn a row.
                if toolCallsByID.removeValue(forKey: callID) != nil {
                    toolDepthByID.removeValue(forKey: callID)
                    doc.removeItem(id: "call-\(callID)")
                }
                return
            }
            // Wait until a top-level `wait_for_job` / `job_output` names its job before drawing
            // a row, so an early `ToolStarted` with empty detail does not flash and vanish.
            let lowerToolName = name.lowercased()
            if !callID.isEmpty, parentCallID.isEmpty,
               (lowerToolName == "wait_for_job" || lowerToolName == "job_output"),
               detail.trimmingCharacters(in: .whitespaces).isEmpty,
               toolCallsByID[callID] == nil
            {
                let prior = pendingJobHandleStarts[callID]
                pendingJobHandleStarts[callID] = (
                    startedAt: prior?.startedAt ?? (liveClock ? Date() : nil),
                    command: command.isEmpty ? (prior?.command ?? "") : command,
                    purpose: purpose.isEmpty ? (prior?.purpose ?? "") : purpose)
                return
            }
            let pendingHandle = pendingJobHandleStarts.removeValue(forKey: callID)
            if let previewID = handoffPreviewIDBySuccessor.removeValue(forKey: callID) {
                if parentCallID.isEmpty, adoptEditPreview(previewID, as: callID, toolName: name, in: doc) {
                    return
                }
                diffsByCallID.removeValue(forKey: previewID)
                doc.removeItem(id: "call-\(previewID)")
            }
            let existing = toolCallsByID[callID]
            if existing == nil {
                toolCounter += 1
            }
            let resolvedBackground = isBackgroundJob
                || (existing?.isBackgroundJob ?? false)
                || PCodeInspectorCommandsStore.looksLikeBackgroundJob(name: name, callID: callID)
            let resolvedCommand = !command.isEmpty ? command : (existing?.command.isEmpty == false ? existing!.command : (pendingHandle?.command ?? ""))
            let resolvedPurpose = !purpose.isEmpty ? purpose : (existing?.purpose.isEmpty == false ? existing!.purpose : (pendingHandle?.purpose ?? ""))
            var workerPrompt = existing?.workerPrompt
            if workerPrompt == nil, var prompt = PCodeWorkerPrompt.started(
                name: name, arguments: arguments, parentWorkerID: toolCallsByID[parentCallID]?.workerID)
            {
                if !parentCallID.isEmpty { prompt.afterItemID = doc.rawItems.last?.id }
                workerPrompt = prompt
            }
            let call = PCodePeekToolCall(
                id: existing?.id ?? toolCounter,
                name: name.isEmpty ? (existing?.name ?? "tool") : name,
                detail: detail.isEmpty ? (existing?.detail ?? "") : detail,
                failed: false,
                elapsedSeconds: nil,
                command: resolvedCommand,
                output: existing?.output ?? "",
                isRunning: true,
                startedAt: existing?.startedAt ?? pendingHandle?.startedAt ?? (liveClock ? Date() : nil),
                isBackgroundJob: resolvedBackground,
                purpose: resolvedPurpose,
                toolKind: toolKind.isEmpty ? (existing?.toolKind ?? "") : toolKind,
                streamsOutput: existing?.streamsOutput ?? false,
                workerIdentity: existing?.workerIdentity,
                workerID: existing?.workerID,
                workerPrompt: workerPrompt)
            toolCallsByID[callID] = call
            if liveClock && call.isDelegate { liveDelegates.insert(callID) }
            let depth = parentCallID.isEmpty ? 0 : 1
            toolDepthByID[callID] = depth
            let itemID = "call-\(callID)"
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(call, isExpanded: doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: depth)
            insertWithParentNesting(item: item, parentCallID: parentCallID, reveal: reveal, in: doc)
            flushOrphans(forParentCallID: callID, reveal: reveal, in: doc)

        case .toolSummary(let callID, let parentCallID, let name, let detail, let command, let failed, let elapsed, let error, let result, let isBackgroundJob, let exitCode, let isJobFinished, let toolKind, _, _, let outcome, let purpose):
            let pendingHandle = callID.isEmpty ? nil : pendingJobHandleStarts.removeValue(forKey: callID)
            // A folded wait or `job_output` leaves no row: the job's row settles from the job's
            // own `JobFinished`, or keeps running if the wait ended first. Helper errors and
            // retries (non-"success" outcomes) still get a row so the failure shows.
            let foldedTarget: String? = {
                guard !callID.isEmpty else { return nil }
                if let mapped = jobWaitTargetByCallID.removeValue(forKey: callID) {
                    return mapped.target
                }
                // A wait or `job_output` whose `ToolStarted` arrived with empty detail (or was
                // skipped) can still fold once the summary names the running job.
                if pendingHandle != nil || toolCallsByID[callID] == nil {
                    return foldedJobWaitTarget(
                        callID: callID, parentCallID: parentCallID, name: name, detail: detail)
                }
                return nil
            }()
            if let target = foldedTarget {
                quietFoldedJobRow(target, in: doc)
                // Match TUI (`ui.py:summarizes`): when `outcome == "success"`, the helper call
                // succeeded (exit 127 / signal deaths belong to the job, not the wait). For
                // legacy/synthetic events with empty `outcome`, fall back to the exit marker.
                if outcome == "success" { return }
                if outcome.isEmpty {
                    let reportsJobExit = PCodeInspectorCommandsStore.lastJobMarker(in: result).map {
                        $0.outcome != "running" && $0.id == toolCallsByID[target]?.jobID
                    } ?? false
                    if !failed || reportsJobExit { return }
                }
            }
            // A delayed `JobFinished` notice updates the launching shell row in place and never
            // appends a new row beneath later transcript content or the final answer.
            if isJobFinished || (callID.isEmpty && isBackgroundJob) {
                if let matchedCallID = matchingBackgroundJobCallID(result: result, detail: detail, command: command),
                   let existing = toolCallsByID[matchedCallID]
                {
                    activeBackgroundJobCallIDs.remove(matchedCallID)
                    // Clear the job ID mapping once settled so a future host restart reusing
                    // `j1` cannot overwrite this historical row via an orphan `JobFinished`.
                    jobCallIDByJobID = jobCallIDByJobID.filter { $0.value != matchedCallID }
                    let resolvedOutput = result ?? existing.output
                    let resolvedExitCode = exitCode
                        ?? existing.exitCode
                        ?? PCodePeekToolCall.inferredExitCode(fromOutput: resolvedOutput)
                    let mergedDetail: String
                    if !detail.isEmpty {
                        mergedDetail = detail
                    } else if !error.isEmpty {
                        mergedDetail = error
                    } else {
                        mergedDetail = existing.detail
                    }
                    let updated = PCodePeekToolCall(
                        id: existing.id,
                        name: existing.name,
                        detail: mergedDetail,
                        failed: failed,
                        elapsedSeconds: elapsed ?? existing.elapsedSeconds,
                        command: command.isEmpty ? existing.command : command,
                        output: resolvedOutput,
                        isRunning: false,
                        startedAt: nil,
                        isBackgroundJob: true,
                        isJobFinished: false,
                        exitCode: resolvedExitCode,
                        purpose: !purpose.isEmpty ? purpose : existing.purpose,
                        toolKind: existing.toolKind.isEmpty ? "shell" : existing.toolKind)
                    toolCallsByID[matchedCallID] = updated
                    let itemID = "call-\(matchedCallID)"
                    let depth = toolDepthByID[matchedCallID] ?? 0
                    let item = PCodeTranscriptItem(
                        id: itemID,
                        payload: .tool(updated, isExpanded: updated.canExpand && doc.isItemExpanded(id: itemID)),
                        spacingAfter: 5,
                        depth: depth)
                    doc.upsertItem(item, reveal: false)
                }
                return
            }

            if appendsTopLevelRow(callID: callID, parentCallID: parentCallID, in: doc) {
                finishActiveStreamIfNeeded(in: doc, reveal: reveal)
            }
            toolCounter += 1
            let key = callID.isEmpty ? "anon-\(toolCounter)" : callID
            let itemID = "call-\(key)"
            if let previewID = handoffPreviewIDBySuccessor.removeValue(forKey: key) {
                if !(parentCallID.isEmpty && adoptEditPreview(previewID, as: key, toolName: name, in: doc)) {
                    diffsByCallID.removeValue(forKey: previewID)
                    doc.removeItem(id: "call-\(previewID)")
                }
            }
            // An adopted edit preview that never got its `EditCompleted` shows arguments that
            // were not applied (the edit failed, or changed nothing): the row becomes a plain
            // tool row again, with the result's own detail or error.
            if diffsByCallID[key]?.isPreview == true {
                diffsByCallID.removeValue(forKey: key)
            }
            // If an `EditCompleted` diff already owns this `call_id`, merge
            // tool name / status / elapsed onto the collapsible diff row instead of replacing it.
            if let existingDiff = diffsByCallID[key] {
                let merged = PCodeDiffPayload(
                    callID: existingDiff.callID,
                    path: existingDiff.path,
                    operation: existingDiff.operation,
                    patch: existingDiff.patch,
                    added: existingDiff.added,
                    removed: existingDiff.removed,
                    isPreview: false,
                    truncated: existingDiff.truncated,
                    depth: existingDiff.depth,
                    toolName: name.isEmpty ? existingDiff.toolName : name,
                    failed: failed,
                    elapsedSeconds: elapsed ?? existingDiff.elapsedSeconds)
                diffsByCallID[key] = merged
                toolCallsByID.removeValue(forKey: key)
                let item = PCodeTranscriptItem(
                    id: itemID,
                    payload: .diff(merged, isExpanded: doc.isItemExpanded(id: itemID)),
                    spacingAfter: 5,
                    depth: merged.depth)
                insertWithParentNesting(item: item, parentCallID: parentCallID, reveal: reveal, in: doc)
                if !callID.isEmpty {
                    flushOrphans(forParentCallID: callID, reveal: reveal, in: doc)
                }
                return
            }

            let existing = toolCallsByID[key]
            let mergedDetail: String
            if !detail.isEmpty {
                mergedDetail = detail
            } else if !error.isEmpty {
                mergedDetail = error
            } else {
                mergedDetail = existing?.detail ?? ""
            }
            let resolvedOutput = result ?? existing?.output ?? ""
            var workerPrompt = existing?.workerPrompt
            if workerPrompt == nil, var report = PCodeWorkerPrompt.report(name: name, result: resolvedOutput) {
                if existing != nil { report.afterItemID = doc.rawItems.last?.id }
                workerPrompt = report
            }
            let resolvedToolKind = toolKind.isEmpty ? (existing?.toolKind ?? "") : toolKind
            let isShellTool = PCodeInspectorCommandsStore.classifyActivityTool(
                name: name.isEmpty ? (existing?.name ?? "") : name,
                command: command.isEmpty ? (existing?.command ?? "") : command,
                toolKind: resolvedToolKind,
                isBackgroundJob: isBackgroundJob || (existing?.isBackgroundJob ?? false)
            ) == .shell
            let resolvedExitCode: Int? = isShellTool
                ? (exitCode ?? existing?.exitCode ?? PCodePeekToolCall.inferredExitCode(fromOutput: resolvedOutput))
                : nil
            // A main-session shell launch that returned a still-running background job stays
            // running in place until its `JobFinished` notice updates it. Sub-agents have their
            // own `j1..` job registry and do not emit parent-level `JobFinished`, so nested calls
            // must never enter the main-session job maps or block parent settlement.
            let launchesJob = ["shell", "start_command", "run_command"].contains(name.lowercased())
            let leftRunningJobID = (callID.isEmpty || !parentCallID.isEmpty || failed || !launchesJob)
                ? nil
                : PCodeInspectorCommandsStore.runningJobID(in: result)
            if let jobID = leftRunningJobID {
                jobCallIDByJobID[jobID] = key
                activeBackgroundJobCallIDs.insert(key)
                jobCallIDsLaunchedThisTurn.insert(key)
            } else {
                activeBackgroundJobCallIDs.remove(key)
            }
            let stillRunningBackgroundJob = leftRunningJobID != nil
            let resolvedSummaryCommand = !command.isEmpty ? command : (existing?.command.isEmpty == false ? existing!.command : (pendingHandle?.command ?? ""))
            let resolvedSummaryPurpose = !purpose.isEmpty ? purpose : (existing?.purpose.isEmpty == false ? existing!.purpose : (pendingHandle?.purpose ?? ""))
            let call = PCodePeekToolCall(
                id: existing?.id ?? toolCounter,
                name: name.isEmpty ? (existing?.name ?? "tool") : name,
                detail: mergedDetail,
                failed: failed,
                elapsedSeconds: stillRunningBackgroundJob ? nil : elapsed,
                command: resolvedSummaryCommand,
                output: resolvedOutput,
                isRunning: stillRunningBackgroundJob,
                startedAt: stillRunningBackgroundJob ? (existing?.startedAt ?? (liveClock ? Date() : nil)) : nil,
                isBackgroundJob: isBackgroundJob || stillRunningBackgroundJob || (existing?.isBackgroundJob ?? false),
                isJobFinished: false,
                exitCode: stillRunningBackgroundJob ? nil : resolvedExitCode,
                purpose: resolvedSummaryPurpose,
                toolKind: resolvedToolKind,
                workerIdentity: existing?.workerIdentity,
                workerID: existing?.workerID,
                workerPrompt: workerPrompt)
            toolCallsByID[key] = call
            if call.isDelegate {
                liveDelegates.remove(key)
                activeWorkers.removeValue(forKey: key)
            }
            let depth = toolDepthByID[key] ?? (parentCallID.isEmpty ? 0 : 1)
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(call, isExpanded: (call.canExpand || call.isDelegate) && doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: depth)
            insertWithParentNesting(item: item, parentCallID: parentCallID, reveal: reveal, in: doc)
            if !callID.isEmpty {
                flushOrphans(forParentCallID: callID, reveal: reveal, in: doc)
            }

        case .commandOutput(let rawCallID, let command, let output):
            // Watched background-job streams (`job:jN`) update the launching shell row in
            // place and never append a synthetic row beneath later transcript content.
            // A folded `wait_for_job` streams into the job's row the same way, while it runs.
            let callID: String
            let streamsJob: Bool
            if rawCallID.hasPrefix(PCodeInspectorCommandsStore.watchedJobPrefix) {
                let jobID = PCodeInspectorCommandsStore.registryJobID(for: rawCallID)
                guard let mapped = jobCallIDByJobID[jobID], toolCallsByID[mapped]?.isRunning == true else {
                    return
                }
                callID = mapped
                // A watched job can sit above the final answer, long after the turn: it
                // keeps its fixed one-line height rather than growing a live line there.
                streamsJob = false
            } else if let wait = jobWaitTargetByCallID[rawCallID] {
                guard toolCallsByID[wait.target]?.isRunning == true else { return }
                callID = wait.target
                streamsJob = wait.streams
            } else {
                callID = rawCallID
                streamsJob = false
            }
            // Count lines before clipping so the trailing label reflects real progress rather
            // than stalling at `maxCommandOutputLines`, while keeping rendered output bounded.
            let rawLineCount = PCodeToolCardView.countLines(output)
            let capped = Self.capTailLines(output, maxLines: Self.maxCommandOutputLines)
            let existing = toolCallsByID[callID]
            if existing == nil {
                toolCounter += 1
            }
            if callID.hasPrefix("shell_mode_") {
                activeShellModeCallID = callID
            }
            let stillRunning = existing?.isRunning ?? true
            let call = PCodePeekToolCall(
                id: existing?.id ?? toolCounter,
                name: existing?.name ?? "shell",
                detail: existing?.detail ?? command,
                failed: existing?.failed ?? false,
                elapsedSeconds: existing?.elapsedSeconds,
                command: command.isEmpty ? (existing?.command ?? "") : command,
                output: capped,
                isRunning: stillRunning,
                startedAt: stillRunning ? (existing?.startedAt ?? (liveClock ? Date() : nil)) : nil,
                isBackgroundJob: existing?.isBackgroundJob ?? false,
                exitCode: existing?.exitCode,
                purpose: existing?.purpose ?? "",
                toolKind: existing?.toolKind ?? "",
                streamsOutput: streamsJob || (existing?.streamsOutput ?? false),
                jobID: existing?.jobID,
                outputLineCount: rawLineCount > 0 ? rawLineCount : nil)
            toolCallsByID[callID] = call
            let depth = toolDepthByID[callID] ?? 0
            let itemID = "call-\(callID)"
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(call, isExpanded: doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: depth)
            doc.upsertItem(item, reveal: false)

        case .editPreview(let callID, let path, let text, let kind, let successor):
            let itemID = "call-\(callID)"
            // Whatever happens to this preview now, an earlier handoff of it is over.
            handoffPreviewIDBySuccessor = handoffPreviewIDBySuccessor.filter { $0.value != callID }
            if path.isEmpty {
                // Its call is about to start: keep the row for that call's `ToolStarted` to
                // take over, rather than removing one row and adding another.
                if !successor.isEmpty, diffsByCallID[callID]?.isPreview == true,
                   doc.indexOfRawItem(id: itemID) != nil
                {
                    handoffPreviewIDBySuccessor[successor] = callID
                    return
                }
                diffsByCallID.removeValue(forKey: callID)
                doc.removeItem(id: itemID)
                return
            }
            guard kind == "edit" else { return }
            if doc.indexOfRawItem(id: itemID) == nil {
                // A new row at the tail: whatever streamed above it is complete.
                settleActiveThinking(in: doc, reveal: reveal)
                finishActiveStreamIfNeeded(in: doc, reveal: reveal)
            }
            let depth = toolDepthByID[callID] ?? 0
            let existingTool = toolCallsByID.removeValue(forKey: callID)
            let existingDiff = diffsByCallID[callID]
            let payload = PCodeDiffPayload(
                callID: callID,
                path: path,
                operation: "edit",
                patch: text,
                added: 0,
                removed: 0,
                isPreview: true,
                truncated: false,
                depth: depth,
                toolName: existingTool?.name ?? existingDiff?.toolName ?? "edit_file",
                failed: existingTool?.failed ?? existingDiff?.failed ?? false,
                elapsedSeconds: existingTool?.elapsedSeconds ?? existingDiff?.elapsedSeconds)
            diffsByCallID[callID] = payload
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .diff(payload, isExpanded: doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: depth)
            doc.upsertItem(item, reveal: reveal)

        case .editCompleted(let callID, let parentCallID, let path, let operation, let patch, let added, let removed, let truncated):
            if appendsTopLevelRow(callID: callID, parentCallID: parentCallID, in: doc) {
                finishActiveStreamIfNeeded(in: doc, reveal: reveal)
            }
            toolCounter += 1
            let key = callID.isEmpty ? "edit-\(toolCounter)" : callID
            if let previewID = handoffPreviewIDBySuccessor.removeValue(forKey: key) {
                if !(parentCallID.isEmpty && adoptEditPreview(previewID, as: key, toolName: "", in: doc)) {
                    diffsByCallID.removeValue(forKey: previewID)
                    doc.removeItem(id: "call-\(previewID)")
                }
            }
            let depth = parentCallID.isEmpty ? (toolDepthByID[key] ?? 0) : 1
            let existingTool = toolCallsByID.removeValue(forKey: key)
            let existingDiff = diffsByCallID[key]
            let itemID = "call-\(key)"
            let payload = PCodeDiffPayload(
                callID: key,
                path: path,
                operation: operation,
                patch: patch,
                added: added,
                removed: removed,
                isPreview: false,
                truncated: truncated,
                depth: depth,
                toolName: existingTool?.name ?? existingDiff?.toolName ?? "",
                failed: existingTool?.failed ?? existingDiff?.failed ?? false,
                elapsedSeconds: existingTool?.elapsedSeconds ?? existingDiff?.elapsedSeconds)
            diffsByCallID[key] = payload
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .diff(payload, isExpanded: doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: depth)
            insertWithParentNesting(item: item, parentCallID: parentCallID, reveal: reveal, in: doc)

        case .workerStatus(let callID, let workerID, _, _, let status, _, _, _, let workspace, let model, let lead, let reason):
            guard var call = toolCallsByID[callID], call.isDelegate else { return }
            if !workerID.isEmpty, call.workerID != workerID {
                call.workerID = workerID
                toolCallsByID[callID] = call
            }
            // The initial running notice can still carry an unresolved menu key.
            // Workspace selection is emitted after resolution, before the first request.
            if status == "running", workspace == nil { return }
            if let model, !model.isEmpty {
                let identity = PCodeWorkerIdentity(
                    model: model, lead: lead ?? call.workerIdentity?.lead ?? "",
                    reason: reason ?? call.workerIdentity?.reason ?? "")
                if identity != call.workerIdentity {
                    call.workerIdentity = identity
                    toolCallsByID[callID] = call
                    let id = "call-\(callID)"
                    let item = PCodeTranscriptItem(
                        id: id, payload: .tool(call, isExpanded: doc.isItemExpanded(id: id)),
                        spacingAfter: 5, depth: toolDepthByID[callID] ?? 0)
                    doc.upsertItem(item, reveal: false)
                }
            }
            guard liveClock, liveDelegates.contains(callID) else { return }
            if let status, !["running", "waiting"].contains(status) {
                activeWorkers.removeValue(forKey: callID)
            } else if let identity = call.workerIdentity, model != nil || status == "running" {
                activeWorkers[callID] = PCodeWorkerActivity(identity: identity, purpose: call.purpose)
            }

        case .turnEnded(let reportedStatus, let errorText):
            let status: PCodePeekTurn.Status =
                reportedStatus == .complete && hostTurnOutcome == "failed" ? .failed : reportedStatus
            settleActiveThinking(in: doc, reveal: reveal)
            finishActiveStreamIfNeeded(in: doc, reveal: reveal)
            activeShellModeCallID = nil
            streamedTextInCurrentMessage = false
            // Flush any unresolved orphan children BEFORE settling running items so flushed
            // orphans are settled too and cannot overwrite settled items back to `isRunning`.
            if !pendingChildrenByParent.isEmpty {
                let leftovers = pendingChildrenByParent.values.flatMap { $0 }
                pendingChildrenByParent.removeAll()
                for orphan in leftovers {
                    doc.upsertItem(orphan, reveal: reveal)
                }
            }
            // Settle any tool calls or edit previews that were still running when the turn ended
            // (e.g. cancelled or failed turns, or historical replays without a closing ToolSummary).
            settleRunningItems(failed: status != .complete, cancelled: status == .cancelled, reveal: reveal, in: doc)
            if turnAlreadyTerminated && status == .complete {
                // `cancelled` was already emitted right before `after_turn`; don't overwrite with `.complete`.
                doc.flushDeferredSettles()
                doc.flushHeldOpenToolFolds()
                return
            }
            if status != .complete {
                turnAlreadyTerminated = true
            }
            if let errorText, !errorText.isEmpty {
                appendNote(errorText, tone: .error, reveal: reveal, in: doc)
            }
            let suppressFailedBadge = status == .failed && emittedErrorNoteInCurrentTurn
            doc.finishStreamingTurn(status: status, reveal: reveal, suppressStatusBadge: suppressFailedBadge)
            if !currentTurnIsSide {
                if status == .complete && !emittedErrorNoteInCurrentTurn {
                    doc.markErrorNotesResolved(retriedFailureNoteIDs)
                }
                retriedFailureNoteIDs.removeAll()
            }
            currentTurnIsSide = false
            hostTurnOutcome = ""

        case .user(let text, let source):
            // `!command` shell mode emits `user` outside a model turn; a steering
            // message emits it mid-turn, when it joins the next model request.
            // Either way it is a prompt row, and a running turn carries on below it.
            activeShellModeCallID = nil
            settleActiveThinking(in: doc, reveal: reveal)
            streamedTextInCurrentMessage = false
            doc.beginStreamingTurn(
                prompt: text,
                isSide: false,
                forcePin: false,
                reveal: reveal,
                isMainTurn: false,
                label: PCodeTranscriptItem.promptLabel(forSource: source),
                promptSource: source)

        case .shellResult(let command, let output, let failed, let elapsedSeconds):
            let key: String
            if let active = activeShellModeCallID {
                key = active
                activeShellModeCallID = nil
            } else {
                toolCounter += 1
                key = "shell_mode_\(toolCounter)"
            }
            let existing = toolCallsByID[key]
            let call = PCodePeekToolCall(
                id: existing?.id ?? toolCounter,
                name: "shell",
                detail: command.isEmpty ? (existing?.detail ?? "") : command,
                failed: failed,
                elapsedSeconds: elapsedSeconds,
                command: command.isEmpty ? (existing?.command ?? "") : command,
                output: Self.capTailLines(output, maxLines: Self.maxCommandOutputLines),
                isRunning: false,
                startedAt: nil,
                isBackgroundJob: false)
            toolCallsByID[key] = call
            let itemID = "call-\(key)"
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(call, isExpanded: call.canExpand && doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: 0)
            doc.upsertItem(item, reveal: reveal)
            doc.finishStreamingTurn(status: failed ? .failed : .complete, reveal: reveal)

        case .dropOutput(let callID):
            // Unwatching a running background job also emits `drop_output`; keep its row
            // running in place until `JobFinished` settles it.
            if callID.hasPrefix(PCodeInspectorCommandsStore.watchedJobPrefix)
                || activeBackgroundJobCallIDs.contains(callID)
                || toolCallsByID[callID]?.isBackgroundJob == true
            {
                return
            }
            // `drop_output` always fires in `run_shell`'s finally block before `shell_result`;
            // stop the spinner without prematurely flashing red (a real failure sets `failed`
            // in `shell_result` or `turnEnded`).
            guard let existing = toolCallsByID[callID], existing.isRunning else { return }
            let settled = PCodePeekToolCall(
                id: existing.id,
                name: existing.name,
                detail: existing.detail,
                failed: existing.failed,
                elapsedSeconds: existing.elapsedSeconds,
                command: existing.command,
                output: existing.output,
                isRunning: false,
                startedAt: nil,
                isBackgroundJob: existing.isBackgroundJob,
                isJobFinished: existing.isJobFinished,
                exitCode: existing.exitCode,
                purpose: existing.purpose,
                toolKind: existing.toolKind)
            toolCallsByID[callID] = settled
            let itemID = "call-\(callID)"
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(settled, isExpanded: (settled.canExpand || settled.isDelegate) && doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: toolDepthByID[callID] ?? 0)
            doc.upsertItem(item, reveal: false)

        case .note(let text):
            appendNote(text, tone: .info, reveal: reveal, in: doc)

        case .warning(let text):
            appendNote(text, tone: .warning, reveal: reveal, in: doc)

        case .error(let text):
            appendNote(text, tone: .error, reveal: reveal, in: doc)

        case .sessionState(let delta):
            if let outcome = delta.turnOutcome {
                hostTurnOutcome = outcome
            }

        case .sessionChanged, .sessionMetadata, .sessionContext, .childText, .childPlan:
            // Session changes, titlebar metadata, session context, and live child-worker
            // telemetry: not transcript content.
            break

        case .thinkingMode(let mode):
            doc.showThinking = PCodeThinkingVisibility.isShown(mode: mode)
        }
    }

    private func appendNote(
        _ text: String, tone: PCodeNoteTone, reveal: Bool, in doc: any PCodeTranscriptTarget
    ) {
        noteCounter += 1
        let id = "host-note-\(noteCounter)"
        if tone == .error {
            emittedErrorNoteInCurrentTurn = true
            failureNoteIDs.append(id)
        }
        let item = PCodeTranscriptItem(
            id: id,
            payload: .note(text: text, tone: tone),
            spacingAfter: tone == .error ? 6 : 4)
        doc.upsertNote(item, reveal: reveal)
    }

    /// How many transcript items may sit below a job's row for a wait to show a live line.
    static let jobWaitFoldReach = 4

    /// The launching row a main-session `wait_for_job` or `job_output` folds into: the job
    /// already has a spinning row with its purpose and clock, so a second row would only
    /// repeat it. Distance affects the live line, never the identity or clock of the job.
    private func foldedJobWaitTarget(
        callID: String, parentCallID: String, name: String, detail: String
    ) -> String? {
        let lower = name.lowercased()
        let isWait = lower == "wait_for_job"
        let isOutputCheck = lower == "job_output"
        guard !callID.isEmpty, parentCallID.isEmpty, (isWait || isOutputCheck) else { return nil }
        if let known = jobWaitTargetByCallID[callID] { return known.target }
        let jobID = detail.trimmingCharacters(in: .whitespaces)
            .split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard jobID.hasPrefix("j"),
              let target = jobCallIDByJobID[jobID],
              activeBackgroundJobCallIDs.contains(target),
              toolCallsByID[target]?.isRunning == true
        else { return nil }
        return target
    }

    /// A distant wait still updates the launch row's expandable output, like a watch,
    /// without resizing a row above settled content. Use raw rows during batched replay.
    private func canStreamJobWait(into target: String, in doc: any PCodeTranscriptTarget) -> Bool {
        guard jobCallIDsLaunchedThisTurn.contains(target),
              let index = doc.indexOfRawItem(id: "call-\(target)") else { return false }
        return doc.rawItems[(index + 1)...].lazy.filter { $0.depth == 0 }
            .prefix(Self.jobWaitFoldReach + 1).count <= Self.jobWaitFoldReach
    }

    /// With nobody waiting on it, a still-running job's row goes back to its single line,
    /// so it can't shrink later beneath content (or a final answer) laid out under it.
    private func quietFoldedJobRow(_ target: String, in doc: any PCodeTranscriptTarget) {
        guard let job = toolCallsByID[target], job.isRunning, job.streamsOutput,
              !jobWaitTargetByCallID.values.contains(where: { $0.target == target && $0.streams })
        else { return }
        let quiet = job.withStreamsOutput(false)
        toolCallsByID[target] = quiet
        let itemID = "call-\(target)"
        doc.upsertItem(PCodeTranscriptItem(
            id: itemID,
            payload: .tool(quiet, isExpanded: doc.isItemExpanded(id: itemID)),
            spacingAfter: 5,
            depth: toolDepthByID[target] ?? 0), reveal: false)
    }

    private func matchingBackgroundJobCallID(result: String?, detail: String, command: String) -> String? {
        if let jobID = PCodeInspectorCommandsStore.lastJobMarker(in: result)?.id,
           let callID = jobCallIDByJobID[jobID]
        {
            return callID
        }
        if let jobID = PCodePeekToolCall.extractDetailJobID(detail),
           let callID = jobCallIDByJobID[jobID]
        {
            return callID
        }
        if !command.isEmpty {
            let matched = activeBackgroundJobCallIDs
                .compactMap { id -> (String, Int)? in
                    guard let call = toolCallsByID[id], call.command == command else { return nil }
                    return (id, call.id)
                }
                .max { $0.1 < $1.1 }?
                .0
            if let matched { return matched }
        }
        return nil
    }

    /// Turn a cleared edit preview's row into `callID`'s own row, still previewing: the call's
    /// `EditCompleted` and `ToolSummary` then settle that same row in place.
    private func adoptEditPreview(
        _ previewID: String,
        as callID: String,
        toolName: String,
        in doc: any PCodeTranscriptTarget
    ) -> Bool {
        let previewItemID = "call-\(previewID)"
        let itemID = "call-\(callID)"
        guard let preview = diffsByCallID[previewID], preview.isPreview,
              doc.indexOfRawItem(id: previewItemID) != nil,
              doc.indexOfRawItem(id: itemID) == nil
        else { return false }
        diffsByCallID.removeValue(forKey: previewID)
        let adopted = PCodeDiffPayload(
            callID: callID,
            path: preview.path,
            operation: preview.operation,
            patch: preview.patch,
            added: preview.added,
            removed: preview.removed,
            isPreview: true,
            truncated: preview.truncated,
            depth: preview.depth,
            toolName: toolName.isEmpty ? preview.toolName : toolName)
        diffsByCallID[callID] = adopted
        toolCallsByID.removeValue(forKey: callID)
        toolDepthByID[callID] = preview.depth
        let item = PCodeTranscriptItem(
            id: itemID,
            payload: .diff(adopted, isExpanded: doc.isItemExpanded(id: previewItemID)),
            spacingAfter: 5,
            depth: preview.depth)
        doc.replaceItem(id: previewItemID, with: item)
        return true
    }

    private func settleRunningItems(
        failed: Bool,
        cancelled: Bool = false,
        includeBackgroundJobs: Bool = false,
        reveal: Bool = false,
        in doc: any PCodeTranscriptTarget
    ) {
        liveDelegates.removeAll()
        activeWorkers.removeAll()
        // A wait cannot outlive its turn, even one cancelled before the wait's own result.
        let folded = Set(jobWaitTargetByCallID.values.map { $0.target })
        jobWaitTargetByCallID.removeAll()
        pendingJobHandleStarts.removeAll()
        for target in folded { quietFoldedJobRow(target, in: doc) }
        for (callID, call) in toolCallsByID where call.isRunning && diffsByCallID[callID] == nil {
            if !includeBackgroundJobs && activeBackgroundJobCallIDs.contains(callID) {
                continue
            }
            activeBackgroundJobCallIDs.remove(callID)
            // The turn ending isn't evidence that an unfinished delegate succeeded.
            let outcome = cancelled ? "Cancelled" : (failed ? "Failed" : "Did not complete")
            let settled = PCodePeekToolCall(
                id: call.id,
                name: call.name,
                detail: call.isDelegate ? "\(call.detail) → \(outcome)" : call.detail,
                failed: call.failed || failed || call.isDelegate,
                elapsedSeconds: call.elapsedSeconds,
                command: call.command,
                output: call.output,
                isRunning: false,
                startedAt: nil,
                isBackgroundJob: call.isBackgroundJob,
                isJobFinished: call.isJobFinished,
                exitCode: call.exitCode,
                purpose: call.purpose,
                toolKind: call.toolKind,
                workerIdentity: call.workerIdentity,
                workerID: call.workerID,
                workerPrompt: call.workerPrompt)
            toolCallsByID[callID] = settled
            let itemID = "call-\(callID)"
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(settled, isExpanded: (settled.canExpand || settled.isDelegate) && doc.isItemExpanded(id: itemID)),
                spacingAfter: 5,
                depth: toolDepthByID[callID] ?? 0)
            doc.upsertItem(item, reveal: reveal)
        }
        handoffPreviewIDBySuccessor.removeAll()
        for (callID, diff) in diffsByCallID where diff.isPreview {
            let itemID = "call-\(callID)"
            diffsByCallID.removeValue(forKey: callID)
            if callID.hasPrefix("edit-preview:") || !failed {
                // Unapplied preview arguments must never freeze into a settled diff card.
                doc.removeItem(id: itemID)
                continue
            }
            // An adopted edit preview interrupted before `EditCompleted` becomes a plain
            // failed tool row (mirroring `toolSummary`), rather than showing unapplied diff lines.
            toolCounter += 1
            let settled = PCodePeekToolCall(
                id: toolCounter,
                name: diff.toolName.isEmpty ? "edit_file" : diff.toolName,
                detail: diff.path,
                failed: true,
                elapsedSeconds: diff.elapsedSeconds,
                command: "",
                isRunning: false,
                startedAt: nil)
            toolCallsByID[callID] = settled
            let item = PCodeTranscriptItem(
                id: itemID,
                payload: .tool(settled, isExpanded: false),
                spacingAfter: 5,
                depth: diff.depth)
            doc.upsertItem(item, reveal: reveal)
        }
    }

    private func upsertThinking(
        id: String,
        _ thinking: PCodeThinkingPayload,
        in doc: any PCodeTranscriptTarget,
        reveal: Bool
    ) {
        let item = PCodeTranscriptItem(
            id: id,
            payload: .thinking(thinking),
            spacingAfter: 6)
        doc.upsertItem(item, reveal: reveal)
    }

    /// Settle a streamed thinking block that ended without its `Thinking` marker
    /// (answer text started, or the turn ended or was cancelled mid-thought).
    private func settleActiveThinking(in doc: any PCodeTranscriptTarget, reveal: Bool) {
        guard let id = activeThinkingID else { return }
        let text = activeThinkingText
        let elapsed = activeThinkingStartedAt.map { Date().timeIntervalSince($0) }
        activeThinkingID = nil
        activeThinkingText = ""
        activeThinkingStartedAt = nil
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        upsertThinking(
            id: id,
            PCodeThinkingPayload(text: text, isStreaming: false, elapsedSeconds: elapsed),
            in: doc,
            reveal: reveal)
    }

    /// Whether a tool event adds a new row at the tail, so the thinking and answer text
    /// streaming above it must be committed first. A worker's nested calls and updates to
    /// a row already shown (a background worker re-announcing its `delegate_task` as its
    /// activity changes, a call settling) change rows in place, and often land mid-word:
    /// cutting the stream there split one thought into a stub and a full copy.
    private func appendsTopLevelRow(callID: String, parentCallID: String, in doc: any PCodeTranscriptTarget) -> Bool {
        guard parentCallID.isEmpty else { return false }
        return callID.isEmpty || doc.indexOfRawItem(id: "call-\(callID)") == nil
    }

    private func finishActiveStreamIfNeeded(in doc: any PCodeTranscriptTarget, reveal: Bool) {
        streamedTextInCurrentMessage = false
        doc.finishStreamingMessage(reveal: reveal)
    }

    private func flushOrphans(forParentCallID parentCallID: String, reveal: Bool, in doc: any PCodeTranscriptTarget) {
        if let orphans = pendingChildrenByParent.removeValue(forKey: parentCallID) {
            for orphan in orphans {
                insertWithParentNesting(item: orphan, parentCallID: parentCallID, reveal: reveal, in: doc)
            }
        }
    }

    private func insertWithParentNesting(
        item: PCodeTranscriptItem,
        parentCallID: String,
        reveal: Bool,
        in doc: any PCodeTranscriptTarget
    ) {
        guard !parentCallID.isEmpty else {
            doc.upsertItem(item, reveal: reveal)
            return
        }
        let parentItemID = "call-\(parentCallID)"
        if let parentIdx = doc.indexOfRawItem(id: parentItemID) {
            // Insert right after the parent and any already-nested siblings.
            var insertIdx = parentIdx + 1
            while insertIdx < doc.rawItems.count && doc.rawItems[insertIdx].depth > 0 {
                insertIdx += 1
            }
            doc.upsertItem(item, insertAt: insertIdx, reveal: reveal)
        } else {
            // Orphan child arrived before parent in catch-up: buffer until parent arrives.
            pendingChildrenByParent[parentCallID, default: []].append(item)
        }
    }

    static func capTailLines(_ text: String, maxLines: Int) -> String {
        guard maxLines > 0 else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > maxLines else { return text }
        return "… (\(lines.count - maxLines) earlier lines omitted)\n" + lines.suffix(maxLines).joined(separator: "\n")
    }
}

/// Read-only Unix-socket client for `pcode.host` (`observe_transcript` handshake v1).
///
/// Reuses `PCodePicker`'s socket safety pattern: `AF_UNIX`, `SO_NOSIGPIPE`, `getpeereid`
/// same-user check, and a dedicated background reader thread with a growable buffer so
/// multi-megabyte welcome snapshots never block the main thread.
final class PCodeHostSocketClient {
    static let observerVersion = 1

    struct Welcome {
        let hostID: String
        let sessionID: String
        let title: String
        /// The host entry's state at handshake (`working`, `idle`, ...).
        let hostState: String
        let pacedScrollback: PCodeStreamingPaceMode
        /// The host's `show_thinking` mode; nil from a host too old to report it.
        var showThinking: String? = nil
        var model: String = ""
        var rateLimitFallbackFrom: String = ""
        var team: PCodeModelTeamInfo? = nil
        var effort: String = ""
        var context: String = ""
        /// What the session started with (`session_context`); empty from a host too old to say.
        var sessionContext = PCodeSessionContext()
        var queuedPrompts: [String] = []
        var queuedModes: [String] = []
        let history: [PCodeHostEvent]
        let catchUpCalls: [PCodeHostEvent]
        /// Pre-reduced transcript built off the main thread on the socket reader thread.
        var preparedHistory: PCodePreparedHistory? = nil
    }

    /// Scoped per-connection state so `close()` only calls `shutdown` while the reader thread
    /// exclusively owns `Darwin.close(sock)` (eliminating FD-reuse and reconnect races).
    private final class ConnectionSession {
        let lock = NSLock()
        var fd: Int32 = -1
        var isClosed = false

        func requestShutdown() {
            lock.lock()
            isClosed = true
            let current = fd
            lock.unlock()
            if current >= 0 {
                Darwin.shutdown(current, SHUT_RDWR)
            }
        }
    }

    private let lock = NSLock()
    private var activeSession: ConnectionSession?

    deinit {
        close()
    }

    /// Connect to a running host's `<id>.sock` and stream welcome + live events on the main queue.
    /// Pass `expectedHistoryCount` when a disk preload already rendered history of that length so
    /// the reader thread skips eager `prepareHistory` when the welcome is likely identical.
    func connect(
        socketPath: String,
        expectedHistoryCount: Int? = nil,
        onReady: @escaping (Welcome) -> Void,
        onEvent: @escaping (PCodeHostEvent) -> Void,
        onError: @escaping (String) -> Void,
        onClosed: @escaping () -> Void
    ) {
        let session = ConnectionSession()
        lock.lock()
        let previous = activeSession
        activeSession = session
        lock.unlock()
        previous?.requestShutdown()

        let thread = Thread { [weak self] in
            self?.runReaderLoop(
                session: session,
                socketPath: socketPath,
                expectedHistoryCount: expectedHistoryCount,
                onReady: onReady,
                onEvent: onEvent,
                onError: onError,
                onClosed: onClosed)
        }
        thread.name = "pcode.host.observer"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func close() {
        lock.lock()
        let current = activeSession
        activeSession = nil
        lock.unlock()
        current?.requestShutdown()
    }

    private func isCurrent(_ session: ConnectionSession) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeSession === session
    }

    private func runReaderLoop(
        session: ConnectionSession,
        socketPath: String,
        expectedHistoryCount: Int?,
        onReady: @escaping (Welcome) -> Void,
        onEvent: @escaping (PCodeHostEvent) -> Void,
        onError: @escaping (String) -> Void,
        onClosed: @escaping () -> Void
    ) {
        func emitError(_ msg: String) {
            guard isCurrent(session) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(session) else { return }
                onError(msg)
            }
        }

        let sock: Int32
        switch PCodeHostLineSocket.connect(path: socketPath) {
        case .success(let fd): sock = fd
        case .failure(let error):
            emitError(error.message)
            return
        }
        // Reader thread exclusively owns `Darwin.close(sock)`.
        defer {
            session.lock.lock()
            session.fd = -1
            session.isClosed = true
            session.lock.unlock()
            Darwin.close(sock)
        }

        session.lock.lock()
        if session.isClosed {
            session.lock.unlock()
            return
        }
        session.fd = sock
        session.lock.unlock()

        // Send `observe_transcript` handshake.
        let helloLine = "{\"type\":\"observe_transcript\",\"version\":\(Self.observerVersion)}\n"
        if !PCodeHostLineSocket.writeAll(sock, Data(helloLine.utf8)) {
            emitError("Failed to send observe_transcript handshake.")
            return
        }

        // Read newline-delimited JSON off the main thread.
        var lines = PCodeLineBuffer()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var receivedHandshake = false

        while true {
            let n = Darwin.read(sock, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            if !lines.append(chunk[0..<n]) {
                emitError("Host message exceeded maximum line limit.")
                return
            }

            // `JSONSerialization` autoreleases each parsed message, and this thread's own
            // pool only drains when the connection ends: without a pool per read, every
            // event of a streaming session stayed in memory until its host went away.
            let failed: Bool = autoreleasepool {
                while let obj = lines.nextObject() {
                    if !receivedHandshake {
                        receivedHandshake = true
                        let type = (obj["type"] as? String) ?? ""
                        if type == "error" {
                            let msg = (obj["message"] as? String) ?? "Host rejected transcript observer."
                            emitError(msg)
                            return true
                        }
                        guard type == "ready" else {
                            emitError("Unexpected host handshake response.")
                            return true
                        }
                        let welcome = Self.decodeWelcome(obj, expectedHistoryCount: expectedHistoryCount)
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.isCurrent(session) else { return }
                            onReady(welcome)
                        }
                        continue
                    }

                    let msgType = (obj["type"] as? String) ?? ""
                    if msgType == "notify" {
                        let method = (obj["method"] as? String) ?? ""
                        let args = (obj["args"] as? [Any]) ?? []
                        let kwargs = (obj["kwargs"] as? [String: Any]) ?? [:]
                        if let event = PCodeHostEventDecoder.decodeRPCCall(method: method, args: args, kwargs: kwargs) {
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.isCurrent(session) else { return }
                                onEvent(event)
                            }
                        }
                    } else if msgType == "request", let reqID = obj["id"] as? Int {
                        let reply = "{\"type\":\"reply\",\"id\":\(reqID),\"error\":{\"type\":\"PermissionError\",\"message\":\"Transcript observer is read-only.\"}}\n"
                        _ = PCodeHostLineSocket.writeAll(sock, Data(reply.utf8))
                    }
                }
                return false
            }
            if failed { return }
        }

        if isCurrent(session) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(session) else { return }
                onClosed()
            }
        }
    }

    static func decodeWelcome(_ obj: [String: Any], expectedHistoryCount: Int? = nil) -> Welcome {
        let rawPace = (obj["paced_scrollback"] as? String) ?? "rows"
        let pace = PCodeStreamingPaceMode(rawValue: rawPace) ?? .rows
        let rawHistory = (obj["history"] as? [[String: Any]]) ?? []
        let history = rawHistory.compactMap { PCodeHostEventDecoder.decodeJournalRecord($0) }

        let rawCalls = (obj["calls"] as? [[Any]]) ?? []
        let catchUp = rawCalls.compactMap { call -> PCodeHostEvent? in
            guard call.count >= 3,
                  let method = call[0] as? String,
                  let args = call[1] as? [Any],
                  let kwargs = call[2] as? [String: Any]
            else { return nil }
            return PCodeHostEventDecoder.decodeRPCCall(method: method, args: args, kwargs: kwargs)
        }

        let showThinking = obj["show_thinking"] as? String
        let shouldPrepare = !history.isEmpty && (expectedHistoryCount == nil || history.count != expectedHistoryCount)
        let prepared = shouldPrepare
            ? PCodeTranscriptEventReducer.prepareHistory(
                history,
                showThinking: PCodeThinkingVisibility.isShown(optionalMode: showThinking))
            : nil

        return Welcome(
            hostID: (obj["id"] as? String) ?? "",
            sessionID: (obj["session_id"] as? String) ?? "",
            title: (obj["title"] as? String) ?? "",
            hostState: (obj["state"] as? String) ?? "",
            pacedScrollback: pace,
            showThinking: showThinking,
            model: (obj["model"] as? String) ?? "",
            rateLimitFallbackFrom: (obj["rate_limit_fallback_from"] as? String) ?? "",
            team: PCodeModelTeamInfo.decode(obj["team"]),
            effort: (obj["effort"] as? String) ?? "",
            context: (obj["context"] as? String) ?? "",
            sessionContext: PCodeSessionContext(
                payload: (obj["session_context"] as? [String: Any]) ?? [:]),
            queuedPrompts: (obj["queued_prompts"] as? [String]) ?? [],
            queuedModes: (obj["queued_modes"] as? [String]) ?? [],
            history: history,
            catchUpCalls: catchUp,
            preparedHistory: prepared)
    }
}
