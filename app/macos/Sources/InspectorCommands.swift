import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

// MARK: - Commands Store

/// Per-session live store tracking shell commands, background jobs, `!command` shell mode
/// executions, MCP calls, and allowlisted external tools shown in Activity.
@MainActor
final class InspectorCommandsStore: ObservableObject {
    @Published private(set) var commands: [InspectorCommandItem] = []
    /// Background job record IDs that exited failed or non-zero after the last turn ended,
    /// surfaced in the status strip's jobs badge until acknowledged or a new turn begins.
    @Published private(set) var postTurnFailedJobIDs: [String] = []

    /// Main-session tools/commands (excluding calls executed inside delegated sub-agents).
    var mainSessionCommands: [InspectorCommandItem] {
        commands.filter { $0.parentCallID.isEmpty }
    }

    /// Number of tools/commands belonging to delegated sub-agents.
    var workerCommandsCount: Int {
        commands.reduce(0) { $0 + ($1.parentCallID.isEmpty ? 0 : 1) }
    }

    /// Count of tools matching a tool filter (and optional sub-agent inclusion).
    func count(for toolFilter: ActivityToolFilter, includeWorkerCommands: Bool) -> Int {
        let base = includeWorkerCommands ? commands : mainSessionCommands
        guard toolFilter != .all else { return base.count }
        return base.reduce(0) { $0 + (toolFilter.matches($1) ? 1 : 0) }
    }

    /// Non-empty tool kinds present in the store (preserving canonical order).
    func availableToolKinds(includeWorkerCommands: Bool) -> [ActivityToolKind] {
        let base = includeWorkerCommands ? commands : mainSessionCommands
        let present = Set(base.map(\.toolKind))
        return ActivityToolKind.allCases.filter { present.contains($0) }
    }

    /// Distinct MCP servers invoked in the store with their call counts (most frequent first).
    func availableMCPServers(includeWorkerCommands: Bool) -> [(server: String, count: Int)] {
        let base = includeWorkerCommands ? commands : mainSessionCommands
        var counts: [String: (display: String, count: Int)] = [:]
        for item in base where item.toolKind == .mcp && !item.mcpServer.isEmpty {
            let key = item.mcpServer.lowercased()
            if var entry = counts[key] {
                entry.count += 1
                counts[key] = entry
            } else {
                counts[key] = (item.mcpServer, 1)
            }
        }
        return counts.values
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.display.localizedCaseInsensitiveCompare(rhs.display) == .orderedAscending
            }
            .map { ($0.display, $0.count) }
    }

    /// Number of currently running commands/tools, used for the Inspector tab badge.
    var runningCount: Int {
        commands.reduce(0) { $0 + ($1.isRunning ? 1 : 0) }
    }

    private struct CommandRecord {
        let id: String
        var parentCallID: String
        var toolName: String
        var toolKind: ActivityToolKind
        var mcpServer: String
        var mcpTool: String
        var command: String
        var purpose: String
        var detail: String
        var arguments: String
        var output: String
        var status: InspectorCommandItem.Status
        var isBackgroundJob: Bool
        var exitCode: Int?
        var startedAt: Date?
        var elapsedSeconds: Double?
        var lastActivityAt: Date
        var sequence: Int
        var createdSequence: Int
        /// The registry job (`j3`) this call left running, so its later output and exit land here.
        var jobID: String? = nil
        var turnID: String? = nil
        var turnIndex: Int? = nil
        var turnTitle: String? = nil

        func makeItem() -> InspectorCommandItem {
            InspectorCommandItem(
                id: id,
                parentCallID: parentCallID,
                toolName: toolName,
                toolKind: toolKind,
                mcpServer: mcpServer,
                mcpTool: mcpTool,
                command: command,
                purpose: purpose,
                detail: detail,
                arguments: arguments,
                output: output,
                status: status,
                isBackgroundJob: isBackgroundJob,
                exitCode: exitCode,
                startedAt: startedAt,
                elapsedSeconds: elapsedSeconds,
                lastActivityAt: lastActivityAt,
                sequence: sequence,
                createdSequence: createdSequence,
                jobID: jobID,
                turnID: turnID,
                turnIndex: turnIndex,
                turnTitle: turnTitle
            )
        }
    }

    private var recordsByID: [String: CommandRecord] = [:]
    private var activeShellModeCallID: String?
    private var syntheticCounter: Int = 0
    private var sequence: Int = 0
    private var currentTurnIndex: Int = 0
    private var currentTurnID: String?
    private var currentTurnTitle: String?
    private var turnActive: Bool = false
    private var pendingPostTurnFailedJobIDs: [String] = []

    /// Orders this store's records among the session's other activity (the pane hands its
    /// agents and commands stores one sequencer between them).
    private let sequencer: ActivitySequencer

    init(sequencer: ActivitySequencer = ActivitySequencer()) {
        self.sequencer = sequencer
    }

    // MARK: - Queries

    func command(for id: String) -> InspectorCommandItem? {
        recordsByID[id]?.makeItem()
    }

    func reset() {
        resetInternal()
        commands = []
        postTurnFailedJobIDs = []
    }

    func clearPostTurnFailedJobs() {
        pendingPostTurnFailedJobIDs.removeAll()
        if !postTurnFailedJobIDs.isEmpty {
            postTurnFailedJobIDs = []
        }
    }

    // MARK: - Event Ingestion

    private var rebuildBatchDepth = 0
    private var rebuildPending = false

    /// Apply a burst of live events (a host's catch-up on connect) with one rebuild of
    /// `commands` at the end instead of a full re-sort per event.
    func coalescingRebuilds(_ body: () -> Void) {
        rebuildBatchDepth += 1
        defer {
            rebuildBatchDepth -= 1
            if rebuildBatchDepth == 0, rebuildPending {
                rebuildPending = false
                rebuildCommands()
            }
        }
        body()
    }

    func apply(_ event: HostEvent, now: Date = Date()) {
        applyInternal(event, now: now, replayingHistory: false)
    }

    private func applyInternal(_ event: HostEvent, now: Date, replayingHistory: Bool) {
        switch event {
        case .turnStarted(let prompt, let isSide, let runID, let continuation, _):
            guard !isSide else { return }
            turnActive = true
            pendingPostTurnFailedJobIDs.removeAll()
            if !replayingHistory && !postTurnFailedJobIDs.isEmpty {
                postTurnFailedJobIDs = []
            }
            if continuation != nil, currentTurnIndex > 0 {
                if !runID.isEmpty { currentTurnID = runID }
                return
            }
            currentTurnIndex += 1
            currentTurnID = runID.isEmpty ? nil : runID
            currentTurnTitle = InspectorAgentsStore.firstLineSnippet(prompt)

        case .user(let text, _):
            if currentTurnIndex == 0 {
                currentTurnIndex = 1
            }
            if currentTurnTitle == nil || currentTurnTitle?.isEmpty == true {
                currentTurnTitle = InspectorAgentsStore.firstLineSnippet(text)
            }

        case .toolStarted(
            let callID,
            let parentCallID,
            let name,
            let detail,
            let command,
            let purpose,
            let arguments,
            _,
            _,
            _,
            let isBackgroundJob,
            let rawToolKind,
            let rawMCPServer,
            let rawMCPTool
        ):
            guard !callID.isEmpty,
                  let toolKind = Self.classifyActivityTool(
                      name: name,
                      command: command,
                      toolKind: rawToolKind,
                      arguments: arguments,
                      isBackgroundJob: isBackgroundJob
                  )
            else { return }

            let isShell = toolKind == .shell
            if isShell && callID.hasPrefix("shell_mode_") {
                activeShellModeCallID = callID
            }

            sequence = sequencer.next()
            let existing = recordsByID[callID]
            let resolvedParentCallID = !parentCallID.isEmpty ? parentCallID : (existing?.parentCallID ?? "")
            let resolvedToolName = !name.isEmpty ? name : (existing?.toolName ?? "")
            let resolvedToolKind: ActivityToolKind = existing?.toolKind == .shell ? .shell : toolKind
            let resolvedIsShell = resolvedToolKind == .shell
            let resolvedCommand: String
            if resolvedIsShell {
                resolvedCommand = !command.isEmpty ? command : (existing?.command.isEmpty == false ? existing!.command : detail)
            } else {
                resolvedCommand = !command.isEmpty ? command : (existing?.command ?? "")
            }
            let resolvedDetail = !detail.isEmpty ? detail : (existing?.detail ?? "")
            let resolvedArguments: String
            if resolvedIsShell {
                resolvedArguments = ""
            } else if !arguments.isEmpty {
                resolvedArguments = Self.boundedArguments(arguments)
            } else {
                resolvedArguments = existing?.arguments ?? ""
            }
            let mcpIdentity = resolvedToolKind == .mcp
                ? Self.resolveMCPIdentity(
                    name: resolvedToolName,
                    detail: resolvedDetail,
                    arguments: resolvedArguments,
                    mcpServer: !rawMCPServer.isEmpty ? rawMCPServer : (existing?.mcpServer ?? ""),
                    mcpTool: !rawMCPTool.isEmpty ? rawMCPTool : (existing?.mcpTool ?? "")
                )
                : (server: "", tool: "")
            let isBackground = resolvedIsShell && (
                isBackgroundJob
                    || (existing?.isBackgroundJob ?? false)
                    || Self.looksLikeBackgroundJob(name: name, callID: callID)
            )

            recordsByID[callID] = CommandRecord(
                id: callID,
                parentCallID: resolvedParentCallID,
                toolName: resolvedToolName,
                toolKind: resolvedToolKind,
                mcpServer: mcpIdentity.server,
                mcpTool: mcpIdentity.tool,
                command: resolvedCommand,
                purpose: purpose.isEmpty ? (existing?.purpose ?? "") : purpose,
                detail: resolvedDetail,
                arguments: resolvedArguments,
                output: existing?.output ?? "",
                status: .running,
                isBackgroundJob: isBackground,
                exitCode: nil,
                startedAt: existing?.startedAt ?? (replayingHistory ? nil : now),
                elapsedSeconds: nil,
                lastActivityAt: now,
                sequence: sequence,
                createdSequence: existing?.createdSequence ?? sequence,
                jobID: resolvedIsShell ? existing?.jobID : nil,
                turnID: existing?.turnID ?? currentTurnID,
                turnIndex: existing?.turnIndex ?? (currentTurnIndex > 0 ? currentTurnIndex : nil),
                turnTitle: existing?.turnTitle ?? currentTurnTitle
            )

            if !replayingHistory {
                rebuildCommands()
            }

        case .commandOutput(let rawCallID, let command, let output):
            guard !rawCallID.isEmpty else { return }
            if rawCallID.hasPrefix("shell_mode_") {
                activeShellModeCallID = rawCallID
            }
            // A watched job's output belongs to the call that started it, not a row of its own.
            let callID = recordID(forWatchedJob: rawCallID) ?? rawCallID

            sequence = sequencer.next()
            let existing = recordsByID[callID]
            let resolvedCommand = !command.isEmpty ? command : (existing?.command ?? "")
            let resolvedDetail = (existing?.detail.isEmpty == false) ? existing!.detail : resolvedCommand
            let status = existing?.status ?? .running
            let startedAt: Date?
            if status == .running {
                startedAt = existing?.startedAt ?? (replayingHistory ? nil : now)
            } else {
                startedAt = existing?.startedAt
            }

            recordsByID[callID] = CommandRecord(
                id: callID,
                parentCallID: existing?.parentCallID ?? "",
                toolName: existing?.toolName ?? "shell",
                toolKind: .shell,
                mcpServer: "",
                mcpTool: "",
                command: resolvedCommand,
                purpose: existing?.purpose ?? "",
                detail: resolvedDetail,
                arguments: "",
                output: output,
                status: status,
                isBackgroundJob: (existing?.isBackgroundJob ?? false) || Self.looksLikeBackgroundJob(name: "", callID: callID),
                exitCode: existing?.exitCode,
                startedAt: startedAt,
                elapsedSeconds: existing?.elapsedSeconds,
                lastActivityAt: now,
                sequence: sequence,
                createdSequence: existing?.createdSequence ?? sequence,
                jobID: existing?.jobID,
                turnID: existing?.turnID ?? currentTurnID,
                turnIndex: existing?.turnIndex ?? (currentTurnIndex > 0 ? currentTurnIndex : nil),
                turnTitle: existing?.turnTitle ?? currentTurnTitle
            )

            if !replayingHistory {
                rebuildCommands()
            }

        case .toolSummary(
            let callID,
            let parentCallID,
            let name,
            let detail,
            let command,
            let failed,
            let elapsedSeconds,
            let error,
            let result,
            let isBackgroundJob,
            let exitCode,
            let isJobFinished,
            let rawToolKind,
            let rawMCPServer,
            let rawMCPTool,
            _,
            let purpose,
            _
        ):
            let isTracked = !callID.isEmpty && recordsByID[callID] != nil
            let classified = Self.classifyActivityTool(
                name: name,
                command: command,
                toolKind: rawToolKind,
                isBackgroundJob: isBackgroundJob || isJobFinished
            )
            guard isTracked || classified != nil else {
                return
            }

            let key: String
            if !callID.isEmpty {
                key = callID
            } else if isBackgroundJob, let matchedID = recordID(forFinishedJobIn: result) {
                key = matchedID
            } else if isBackgroundJob,
                      let matchedID = matchingRunningBackgroundJobID(command: command, detail: detail)
            {
                key = matchedID
            } else {
                syntheticCounter += 1
                key = "cmd-\(syntheticCounter)"
            }

            if key == activeShellModeCallID {
                activeShellModeCallID = nil
            }

            sequence = sequencer.next()
            let existing = recordsByID[key]
            let resolvedKind: ActivityToolKind = existing?.toolKind == .shell
                ? .shell
                : (classified ?? existing?.toolKind ?? .shell)
            let isShell = resolvedKind == .shell
            let resolvedParentCallID = !parentCallID.isEmpty ? parentCallID : (existing?.parentCallID ?? "")
            let resolvedToolName = !name.isEmpty ? name : (existing?.toolName ?? "")
            let resolvedCommand: String
            if isShell {
                if !command.isEmpty {
                    resolvedCommand = command
                } else if let existingCommand = existing?.command, !existingCommand.isEmpty {
                    resolvedCommand = existingCommand
                } else {
                    resolvedCommand = detail
                }
            } else {
                resolvedCommand = !command.isEmpty ? command : (existing?.command ?? "")
            }

            let resolvedDetail: String
            if !detail.isEmpty {
                resolvedDetail = detail
            } else if let existingDetail = existing?.detail, !existingDetail.isEmpty {
                resolvedDetail = existingDetail
            } else if isShell && !error.isEmpty {
                resolvedDetail = error
            } else {
                resolvedDetail = ""
            }

            let resolvedOutput: String
            if let result, !result.isEmpty {
                resolvedOutput = result
            } else if let existingOutput = existing?.output, !existingOutput.isEmpty {
                resolvedOutput = existingOutput
            } else if !error.isEmpty {
                resolvedOutput = error
            } else {
                resolvedOutput = ""
            }

            let resolvedExitCode: Int? = isShell
                ? (exitCode ?? existing?.exitCode ?? PeekToolCall.inferredExitCode(fromOutput: resolvedOutput))
                : nil
            // A call that handed back a still-running job (`background=true`, or a wait that
            // ended first) stays running until the job's own `JobFinished` settles it.
            // Only the call that launched the command: a `wait_for_job` that timed out reports
            // the same marker, but its own row is done, and the job's row is elsewhere.
            let launchesJob = isShell && ["shell", "start_command", "run_command"].contains(name.lowercased())
            let leftRunningJobID = (callID.isEmpty || !resolvedParentCallID.isEmpty || failed || !launchesJob)
                ? nil
                : Self.runningJobID(in: result)
            let resolvedStatus = leftRunningJobID != nil
                ? .running
                : Self.settledStatus(failed: failed, exitCode: resolvedExitCode)
            let resolvedElapsed: Double?
            if leftRunningJobID != nil {
                resolvedElapsed = nil
            } else if let elapsedSeconds {
                resolvedElapsed = elapsedSeconds
            } else if let startedAt = existing?.startedAt, !replayingHistory {
                resolvedElapsed = max(0, now.timeIntervalSince(startedAt))
            } else {
                resolvedElapsed = existing?.elapsedSeconds
            }

            let resolvedArguments = isShell ? "" : (existing?.arguments ?? "")
            let mcpIdentity = resolvedKind == .mcp
                ? Self.resolveMCPIdentity(
                    name: resolvedToolName,
                    detail: resolvedDetail,
                    arguments: resolvedArguments,
                    mcpServer: !rawMCPServer.isEmpty ? rawMCPServer : (existing?.mcpServer ?? ""),
                    mcpTool: !rawMCPTool.isEmpty ? rawMCPTool : (existing?.mcpTool ?? "")
                )
                : (server: "", tool: "")

            recordsByID[key] = CommandRecord(
                id: key,
                parentCallID: resolvedParentCallID,
                toolName: resolvedToolName,
                toolKind: resolvedKind,
                mcpServer: mcpIdentity.server,
                mcpTool: mcpIdentity.tool,
                command: resolvedCommand,
                purpose: purpose.isEmpty ? (existing?.purpose ?? "") : purpose,
                detail: resolvedDetail,
                arguments: resolvedArguments,
                output: resolvedOutput,
                status: resolvedStatus,
                isBackgroundJob: isShell && (
                    isBackgroundJob
                        || leftRunningJobID != nil
                        || (existing?.isBackgroundJob ?? false)
                        || Self.looksLikeBackgroundJob(name: name, callID: key)
                ),
                exitCode: leftRunningJobID != nil ? nil : resolvedExitCode,
                startedAt: existing?.startedAt,
                elapsedSeconds: resolvedElapsed,
                lastActivityAt: now,
                sequence: sequence,
                createdSequence: existing?.createdSequence ?? sequence,
                jobID: isShell ? (leftRunningJobID ?? existing?.jobID) : nil,
                turnID: existing?.turnID ?? currentTurnID,
                turnIndex: existing?.turnIndex ?? (currentTurnIndex > 0 ? currentTurnIndex : nil),
                turnTitle: existing?.turnTitle ?? currentTurnTitle
            )

            if isShell,
               !replayingHistory,
               (isJobFinished || (callID.isEmpty && isBackgroundJob)),
               !turnActive,
               (resolvedStatus == .failed || resolvedStatus == .exitedNonZero),
               !pendingPostTurnFailedJobIDs.contains(key)
            {
                pendingPostTurnFailedJobIDs.append(key)
            }

            if !replayingHistory {
                rebuildCommands()
            }

        case .shellResult(let command, let output, let failed, let elapsedSeconds):
            let key: String
            if let active = activeShellModeCallID {
                key = active
                activeShellModeCallID = nil
            } else {
                syntheticCounter += 1
                key = "shell_mode_\(syntheticCounter)"
            }

            sequence = sequencer.next()
            let existing = recordsByID[key]
            let resolvedCommand = !command.isEmpty ? command : (existing?.command ?? "")
            let resolvedOutput = !output.isEmpty ? output : (existing?.output ?? "")
            let resolvedElapsed = elapsedSeconds ?? existing?.startedAt.flatMap { replayingHistory ? nil : max(0, now.timeIntervalSince($0)) }

            recordsByID[key] = CommandRecord(
                id: key,
                parentCallID: existing?.parentCallID ?? "",
                toolName: existing?.toolName ?? "shell",
                toolKind: .shell,
                mcpServer: "",
                mcpTool: "",
                command: resolvedCommand,
                purpose: existing?.purpose ?? "",
                detail: resolvedCommand.isEmpty ? (existing?.detail ?? "") : resolvedCommand,
                arguments: "",
                output: resolvedOutput,
                status: failed ? .failed : .succeeded,
                isBackgroundJob: false,
                exitCode: existing?.exitCode,
                startedAt: existing?.startedAt,
                elapsedSeconds: resolvedElapsed,
                lastActivityAt: now,
                sequence: sequence,
                createdSequence: existing?.createdSequence ?? sequence,
                jobID: existing?.jobID,
                turnID: existing?.turnID ?? currentTurnID,
                turnIndex: existing?.turnIndex ?? (currentTurnIndex > 0 ? currentTurnIndex : nil),
                turnTitle: existing?.turnTitle ?? currentTurnTitle
            )

            if !replayingHistory {
                rebuildCommands()
            }

        case .dropOutput(let rawCallID):
            let callID = recordID(forWatchedJob: rawCallID) ?? rawCallID
            guard var record = recordsByID[callID], record.status == .running else { return }
            if callID.hasPrefix(Self.watchedJobPrefix) || record.isBackgroundJob {
                // Unwatching a still-running background job also emits `drop_output`;
                // leave its status untouched until `JobFinished` / `toolSummary` settles it.
                return
            }
            record.status = .succeeded
            if record.elapsedSeconds == nil, let startedAt = record.startedAt, !replayingHistory {
                record.elapsedSeconds = max(0, now.timeIntervalSince(startedAt))
            }
            sequence = sequencer.next()
            record.lastActivityAt = now
            record.sequence = sequence
            recordsByID[callID] = record
            if !replayingHistory {
                rebuildCommands()
            }

        case .turnEnded(let status, _):
            turnActive = false
            activeShellModeCallID = nil
            let settled = settleRunningCommands(
                failed: status != .complete,
                includeBackgroundJobs: false,
                now: now,
                replayingHistory: replayingHistory
            )
            if settled && !replayingHistory {
                rebuildCommands()
            }

        case .history(let events):
            resetInternal()
            for historical in events {
                applyInternal(historical, now: now, replayingHistory: true)
            }
            _ = settleRunningCommands(
                failed: false,
                includeBackgroundJobs: true,
                now: now,
                replayingHistory: true
            )
            turnActive = false
            rebuildCommands()

        case .conversationReset:
            resetInternal()
            commands = []
            postTurnFailedJobIDs = []

        default:
            break
        }
    }

    // MARK: - Internal Helpers

    private func resetInternal() {
        recordsByID.removeAll()
        activeShellModeCallID = nil
        syntheticCounter = 0
        sequence = 0
        currentTurnIndex = 0
        currentTurnID = nil
        currentTurnTitle = nil
        turnActive = false
        pendingPostTurnFailedJobIDs.removeAll()
    }

    private func settleRunningCommands(
        failed: Bool,
        includeBackgroundJobs: Bool,
        now: Date,
        replayingHistory: Bool
    ) -> Bool {
        var changed = false
        for (id, var record) in recordsByID where record.status == .running {
            if record.isBackgroundJob && !includeBackgroundJobs {
                continue
            }
            record.status = failed ? .failed : .succeeded
            if record.elapsedSeconds == nil, let startedAt = record.startedAt, !replayingHistory {
                record.elapsedSeconds = max(0, now.timeIntervalSince(startedAt))
            }
            recordsByID[id] = record
            changed = true
        }
        return changed
    }

    private func rebuildCommands() {
        guard rebuildBatchDepth == 0 else {
            rebuildPending = true
            return
        }
        let sorted = recordsByID.values.sorted { lhs, rhs in
            let lhsRunning = lhs.status == .running
            let rhsRunning = rhs.status == .running
            if lhsRunning != rhsRunning {
                return lhsRunning && !rhsRunning
            }
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt > rhs.lastActivityAt
            }
            return lhs.sequence > rhs.sequence
        }
        commands = sorted.map { $0.makeItem() }
        if postTurnFailedJobIDs != pendingPostTurnFailedJobIDs {
            postTurnFailedJobIDs = pendingPostTurnFailedJobIDs
        }
    }

    /// Tight fallback allowlist for older journals/hosts that omit `tool_kind`.
    private nonisolated static let fallbackOtherToolNames: Set<String> = [
        "web_search", "search_web", "web_fetch", "fetch_url", "get_page", "read_url_content",
        "run_code", "run_workflow", "advisor",
    ]

    /// Job-control polling/stop tools excluded so background jobs stay in place on their launching row.
    private nonisolated static let excludedJobControlTools: Set<String> = [
        "check_command", "stop_command", "job_output", "stop_job",
    ]

    /// Strips Antigravity's `mcp_pcode_` bridge prefix (preserving original casing).
    nonisolated static func unwrapAntigravityBridgeName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "mcp_pcode_"
        if trimmed.lowercased().hasPrefix(prefix), trimmed.count > prefix.count {
            return String(trimmed.dropFirst(prefix.count))
        }
        return trimmed
    }

    nonisolated static func isCommandTool(name: String, command: String) -> Bool {
        let inner = unwrapAntigravityBridgeName(name).lowercased()
        if excludedJobControlTools.contains(inner) {
            return false
        }
        if !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        switch inner {
        case "shell", "run_command", "bash", "start_command", "wait_for_job":
            return true
        default:
            return false
        }
    }

    /// Classify a tool call for the Activity tab, or return `nil` if it does not belong in Tools.
    /// Trusts the host's explicit `toolKind` when present, falling back to a tight allowlist
    /// for older saved journals and hosts.
    nonisolated static func classifyActivityTool(
        name: String,
        command: String,
        toolKind: String = "",
        arguments: String = "",
        isBackgroundJob: Bool = false
    ) -> ActivityToolKind? {
        let inner = unwrapAntigravityBridgeName(name)
        let lower = inner.lowercased()
        if ToolGrouper.isDelegateTool(inner) || ToolGrouper.isDelegateTool(name) {
            return nil
        }
        let trimmedKind = toolKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let explicit = ActivityToolKind(rawValue: trimmedKind) {
            return explicit
        }
        if excludedJobControlTools.contains(lower) {
            return nil
        }
        if isCommandTool(name: name, command: command) || isBackgroundJob {
            return .shell
        }
        guard !lower.isEmpty else { return nil }
        if lower == "mcp_call" || lower == "mcp_search" || (lower.hasPrefix("mcp_") && inner.count > 4) {
            return .mcp
        }
        if lower == "read_resource" || lower == "list_resources" {
            let server = Self.mcpResourceServerName(in: arguments)
            return !server.isEmpty && server.lowercased() != "pcode" ? .mcp : nil
        }
        if fallbackOtherToolNames.contains(lower) {
            return .other
        }
        return nil
    }

    nonisolated private static func mcpResourceServerName(in arguments: String) -> String {
        guard !arguments.isEmpty,
              let data = arguments.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return ""
        }
        let raw = (dict["serverName"] as? String) ?? (dict["ServerName"] as? String) ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func isActivityTool(
        name: String,
        command: String,
        toolKind: String = "",
        isBackgroundJob: Bool = false
    ) -> Bool {
        classifyActivityTool(
            name: name,
            command: command,
            toolKind: toolKind,
            isBackgroundJob: isBackgroundJob
        ) != nil
    }

    /// Allowlisted non-shell Activity tools keep bounded `ToolStarted.arguments` for display.
    nonisolated static func wantsToolArguments(
        name: String,
        command: String,
        toolKind: String = "",
        arguments: String = ""
    ) -> Bool {
        guard let kind = classifyActivityTool(
            name: name,
            command: command,
            toolKind: toolKind,
            arguments: arguments
        ) else {
            return false
        }
        return kind != .shell
    }

    /// Hard per-item memory cap for stored non-shell tool arguments.
    nonisolated static let maxStoredArgumentChars = 16 * 1024

    nonisolated static func boundedArguments(_ raw: String) -> String {
        guard raw.count > maxStoredArgumentChars else { return raw }
        return String(raw.prefix(maxStoredArgumentChars)) + "\n… [arguments truncated at 16 KiB]"
    }

    /// Derives `(server, tool)` for an MCP entry when the host didn't populate explicit fields
    /// (for example when replaying a saved journal from before `mcp_server`/`mcp_tool` existed).
    nonisolated static func resolveMCPIdentity(
        name: String,
        detail: String,
        arguments: String,
        mcpServer: String,
        mcpTool: String
    ) -> (server: String, tool: String) {
        var server = mcpServer.trimmingCharacters(in: .whitespacesAndNewlines)
        var tool = mcpTool.trimmingCharacters(in: .whitespacesAndNewlines)
        let unwrapped = unwrapAntigravityBridgeName(name)
        let lower = unwrapped.lowercased()

        if lower == "mcp_call" || lower == "mcp_search" {
            if (server.isEmpty || (lower == "mcp_call" && tool.isEmpty)),
               let data = arguments.data(using: .utf8),
               let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            {
                if server.isEmpty, let s = dict["server"] as? String {
                    server = s.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if lower == "mcp_call", tool.isEmpty, let t = dict["tool"] as? String {
                    tool = t.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if lower == "mcp_call", (server.isEmpty || tool.isEmpty), !detail.isEmpty {
                let parts = detail.split(separator: "/", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if parts.count == 2 {
                    if server.isEmpty { server = parts[0] }
                    if tool.isEmpty { tool = parts[1] }
                }
            }
            return (server, lower == "mcp_search" ? "" : tool)
        }

        if lower == "read_resource" || lower == "list_resources" {
            if server.isEmpty {
                server = Self.mcpResourceServerName(in: arguments)
            }
            if tool.isEmpty {
                tool = lower
            }
            return (server, tool)
        }

        if server.isEmpty && tool.isEmpty, lower.hasPrefix("mcp_"), unwrapped.count > 4 {
            let rest = String(unwrapped.dropFirst(4))
            if let idx = rest.firstIndex(of: "_") {
                let candidateServer = String(rest[..<idx])
                let candidateTool = String(rest[rest.index(after: idx)...])
                if !candidateServer.isEmpty && !candidateTool.isEmpty {
                    server = candidateServer
                    tool = candidateTool
                } else {
                    tool = rest
                }
            } else {
                tool = rest
            }
        }
        return (server, tool)
    }

    /// Pretty-prints JSON tool arguments on demand; returns empty for `{}` / whitespace.
    /// When `unwrapMCPCall` is true, unwraps the inner `"arguments"` field of `mcp_call`.
    nonisolated static func formattedArguments(_ raw: String, unwrapMCPCall: Bool = false) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let data = trimmed.data(using: .utf8),
              var json = try? JSONSerialization.jsonObject(with: data)
        else {
            return trimmed
        }
        if unwrapMCPCall, let dict = json as? [String: Any] {
            guard let inner = dict["arguments"], !(inner is NSNull) else {
                return ""
            }
            json = inner
        }
        if let dict = json as? [String: Any], dict.isEmpty {
            return ""
        }
        if let arr = json as? [Any], arr.isEmpty {
            return ""
        }
        if JSONSerialization.isValidJSONObject(json),
           let prettyData = try? JSONSerialization.data(
               withJSONObject: json,
               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
           ),
           let pretty = String(data: prettyData, encoding: .utf8)
        {
            return pretty
        }
        if let str = json as? String {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    /// Host `WATCHED_PREFIX` prepended to watched background job `CommandOutput` call IDs (e.g. `"job:j3"`).
    nonisolated static let watchedJobPrefix = "job:"

    /// Strips the host's `"job:"` watched-job prefix so `stop_jobs` receives the bare registry ID (e.g. `"job:j3"` -> `"j3"`).
    nonisolated static func registryJobID(for callID: String) -> String {
        if callID.hasPrefix(watchedJobPrefix) {
            return String(callID.dropFirst(watchedJobPrefix.count))
        }
        return callID
    }

    nonisolated static func looksLikeBackgroundJob(name: String, callID: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "start_command" {
            return true
        }
        return callID.hasPrefix(watchedJobPrefix)
            || callID.hasPrefix("job_")
            || callID.hasPrefix("bg_")
    }

    private func matchingRunningBackgroundJobID(command: String, detail: String) -> String? {
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else { return nil }

        let commandMatches = recordsByID.values.filter { record in
            record.parentCallID.isEmpty
                && record.status == .running
                && record.isBackgroundJob
                && record.command.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedCommand
        }
        guard !commandMatches.isEmpty else { return nil }

        if let exactJobMatch = commandMatches.first(where: { record in
            let bareID = record.jobID
                ?? (record.id.hasPrefix(Self.watchedJobPrefix) ? Self.registryJobID(for: record.id) : "")
            return !bareID.isEmpty && Self.detail(detail, referencesJobID: bareID)
        }) {
            return exactJobMatch.id
        }

        return commandMatches.sorted { lhs, rhs in
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt > rhs.lastActivityAt
            }
            return lhs.sequence > rhs.sequence
        }.first?.id
    }

    /// The record of the call that started a watched job (`job:j3`), if this store saw it.
    /// Job ids restart with each host, so only a running record counts, the newest first.
    private func recordID(forWatchedJob callID: String) -> String? {
        guard callID.hasPrefix(Self.watchedJobPrefix) else { return nil }
        return newestRecordID(forJob: Self.registryJobID(for: callID), runningOnly: true)
    }

    private func newestRecordID(forJob jobID: String, runningOnly: Bool) -> String? {
        recordsByID.values
            .filter { $0.parentCallID.isEmpty && $0.jobID == jobID && (!runningOnly || $0.status == .running) }
            .max { $0.sequence < $1.sequence }?
            .id
    }

    /// The row a job's exit (`JobFinished`, which has no call id) belongs to: the call that
    /// started that job, matched by job id even if a history replay already settled it.
    private func recordID(forFinishedJobIn result: String?) -> String? {
        guard let jobID = Self.lastJobMarker(in: result)?.id else { return nil }
        return newestRecordID(forJob: jobID, runningOnly: true)
            ?? newestRecordID(forJob: jobID, runningOnly: false)
    }

    /// The job id when a command result's last `[jN · outcome · elapsed]` marker says the
    /// job is still running (the host's `job_status` reads the same marker).
    nonisolated static func runningJobID(in result: String?) -> String? {
        guard let marker = lastJobMarker(in: result), marker.outcome == "running" else { return nil }
        return marker.id
    }

    private nonisolated static let jobRunningBytes: [UInt8] = [0x72, 0x75, 0x6E, 0x6E, 0x69, 0x6E, 0x67] // "running"
    private nonisolated static let jobStoppedBytes: [UInt8] = [0x73, 0x74, 0x6F, 0x70, 0x70, 0x65, 0x64] // "stopped"
    private nonisolated static let jobExitBytes: [UInt8] = [0x65, 0x78, 0x69, 0x74, 0x20] // "exit "

    /// The job id and outcome (`running`, `stopped`, `exit 0`) of a result's last job marker.
    /// Scans UTF-8 bytes backwards from the rightmost `]` so markers at the tail of multi-MB
    /// outputs match in O(1) and unclosed markers remain O(N) worst-case with zero allocations.
    nonisolated static func lastJobMarker(in result: String?) -> (id: String, outcome: String)? {
        guard let result, !result.isEmpty else { return nil }
        let utf8 = result.utf8
        let start = utf8.startIndex
        let end = utf8.endIndex
        guard utf8.distance(from: start, to: end) >= 14 else { return nil }

        // Matches `\[(j\d+) · (running|stopped|exit -?\d+) · [^\]]*\]` from the right.
        func matchDelimiter(at idx: String.UTF8View.Index, limit: String.UTF8View.Index) -> String.UTF8View.Index? {
            var cur = idx
            // " · " = 0x20, 0xC2, 0xB7, 0x20
            guard cur < limit, utf8[cur] == 0x20 else { return nil }
            cur = utf8.index(after: cur)
            guard cur < limit, utf8[cur] == 0xC2 else { return nil }
            cur = utf8.index(after: cur)
            guard cur < limit, utf8[cur] == 0xB7 else { return nil }
            cur = utf8.index(after: cur)
            guard cur < limit, utf8[cur] == 0x20 else { return nil }
            return utf8.index(after: cur)
        }

        func matchLiteral(_ bytes: [UInt8], at idx: String.UTF8View.Index, limit: String.UTF8View.Index) -> String.UTF8View.Index? {
            var cur = idx
            for b in bytes {
                guard cur < limit, utf8[cur] == b else { return nil }
                cur = utf8.index(after: cur)
            }
            return cur
        }

        // Track the rightmost `]` seen so far; anything after it can never close a marker,
        // and any `[j` only needs to check up to `lastClose` (keeping worst-case O(N)).
        var lastClose: String.UTF8View.Index?
        var scan = utf8.index(before: end)
        while true {
            if utf8[scan] == 0x5D { // ']'
                lastClose = scan
            } else if let closeIdx = lastClose, scan > start {
                let prev = utf8.index(before: scan)
                if utf8[prev] == 0x5B && utf8[scan] == 0x6A { // "[j"
                    let idStart = scan
                    var cur = utf8.index(after: scan)
                    let digitsStart = cur
                    while cur < closeIdx, utf8[cur] >= 0x30 && utf8[cur] <= 0x39 {
                        cur = utf8.index(after: cur)
                    }
                    if cur > digitsStart, let afterSep1 = matchDelimiter(at: cur, limit: closeIdx) {
                        let idEnd = cur
                        let outcomeStart = afterSep1
                        var outcomeEnd: String.UTF8View.Index?
                        if let next = matchLiteral(jobRunningBytes, at: afterSep1, limit: closeIdx) {
                            outcomeEnd = next
                        } else if let next = matchLiteral(jobStoppedBytes, at: afterSep1, limit: closeIdx) {
                            outcomeEnd = next
                        } else if var next = matchLiteral(jobExitBytes, at: afterSep1, limit: closeIdx) {
                            if next < closeIdx, utf8[next] == 0x2D { // '-'
                                next = utf8.index(after: next)
                            }
                            let exitDigitsStart = next
                            while next < closeIdx, utf8[next] >= 0x30 && utf8[next] <= 0x39 {
                                next = utf8.index(after: next)
                            }
                            if next > exitDigitsStart {
                                outcomeEnd = next
                            }
                        }
                        if let outcomeEnd, matchDelimiter(at: outcomeEnd, limit: closeIdx) != nil {
                            let id = String(decoding: utf8[idStart..<idEnd], as: UTF8.self)
                            let outcome = String(decoding: utf8[outcomeStart..<outcomeEnd], as: UTF8.self)
                            return (id, outcome)
                        }
                    }
                }
            }
            if scan == start { break }
            scan = utf8.index(before: scan)
        }
        return nil
    }

    private static func detail(_ detail: String, referencesJobID jobID: String) -> Bool {
        guard !detail.isEmpty, !jobID.isEmpty else { return false }
        var searchStart = detail.startIndex
        while let range = detail.range(of: jobID, range: searchStart..<detail.endIndex) {
            let beforeOK: Bool = {
                guard range.lowerBound > detail.startIndex else { return true }
                let prev = detail[detail.index(before: range.lowerBound)]
                return !(prev.isLetter || prev.isNumber || prev == "_")
            }()
            let afterOK: Bool = {
                guard range.upperBound < detail.endIndex else { return true }
                let next = detail[range.upperBound]
                return !(next.isLetter || next.isNumber || next == "_")
            }()
            if beforeOK && afterOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    static func settledStatus(failed: Bool, exitCode: Int?) -> InspectorCommandItem.Status {
        if failed {
            return .failed
        }
        if let exitCode, exitCode != 0 {
            return .exitedNonZero
        }
        return .succeeded
    }
}

// MARK: - Command Detail (Activity tab)

/// The parts of the Activity tab that are about one command: its status and duration in
/// the list, and its detail (live output, Kill / Copy / Reference) when expanded.
extension InspectorActivityView {

    // MARK: - Composer Reference Formatting

    /// Builds a clean summary + excerpt of a command or tool call and its output for `⌘L` composer injection.
    static func promptReference(
        for item: InspectorCommandItem,
        maxLines: Int = 30,
        maxCharacters: Int = 1500
    ) -> String {
        var statusParts: [String] = []
        switch item.status {
        case .running:
            statusParts.append("running")
        case .succeeded:
            break
        case .failed:
            statusParts.append("failed")
        case .exitedNonZero:
            if let code = item.exitCode {
                statusParts.append("exit \(code)")
            } else {
                statusParts.append("non-zero exit")
            }
        }
        if item.status == .failed, let code = item.exitCode {
            statusParts.append("exit \(code)")
        }

        let headerSuffix = statusParts.isEmpty ? "" : " (\(statusParts.joined(separator: ", ")))"
        let header: String
        if item.isShell {
            let title = item.command.isEmpty ? item.displayTitle : item.command
            header = "Command `\(title)`\(headerSuffix):"
        } else {
            let prefix = item.toolKind == .mcp ? "MCP tool" : "Tool"
            let subject: String
            if let subtitle = item.displaySubtitle {
                subject = "\(item.displayTitle) — \(subtitle)"
            } else {
                subject = item.displayTitle
            }
            header = "\(prefix) `\(subject)`\(headerSuffix):"
        }

        let trimmedOutput = item.output.trimmingCharacters(in: .newlines)
        guard !trimmedOutput.isEmpty else {
            return header
        }

        let lines = trimmedOutput.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var wasTruncated = false
        var excerptLines = lines
        if lines.count > maxLines {
            excerptLines = Array(lines.suffix(maxLines))
            wasTruncated = true
        }
        var excerpt = excerptLines.joined(separator: "\n")
        if excerpt.count > maxCharacters {
            excerpt = String(excerpt.suffix(maxCharacters))
            wasTruncated = true
        }
        if wasTruncated {
            excerpt = "… (truncated)\n" + excerpt
        }

        return "\(header)\n```\n\(excerpt)\n```"
    }

    @ViewBuilder
    func commandStatusIcon(for status: InspectorCommandItem.Status) -> some View {
        switch status {
        case .running:
            ProgressView()
                .controlSize(.mini)
                .tint(.pcodeRunning)
                .frame(width: 13, height: 13)
        case .succeeded:
            EmptyView()
        case .exitedNonZero:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.pcodeAttention)
                .frame(width: 13, height: 13)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.pcodeError)
                .frame(width: 13, height: 13)
        }
    }

    @ViewBuilder
    func commandElapsedLabel(for item: InspectorCommandItem) -> some View {
        let prominence = ActivityRowProminence.forCommand(
            status: item.status, elapsedSeconds: item.elapsedSeconds)
        if item.isRunning, let startedAt = item.startedAt {
            AppKitElapsedLabel(
                startedAt: startedAt,
                minWidth: 30,
                alignment: .right
            ) { elapsed in
                let isSlow = ActivityRowProminence.isSlow(elapsed)
                let color: NSColor = isSlow
                    ? .labelColor
                    : (prominence.isQuiet ? .tertiaryLabelColor : .secondaryLabelColor)
                return ElapsedLabelStyle(
                    text: PeekToolCall.formatDuration(elapsed),
                    fontSize: 10,
                    weight: isSlow ? .semibold : .regular,
                    color: color
                )
            }
            .fixedSize()
        } else if let elapsed = item.elapsedSeconds, elapsed >= 0.05 {
            ActivityDurationText(seconds: elapsed, prominence: prominence)
        }
    }

    // MARK: - Detail & Live Output Tailer

    func commandDetailPane(for item: InspectorCommandItem) -> some View {
        let isCopied = copiedCommandID == item.id
        let fullCommand = Self.fullCommand(item)
        let isCommandCopied = copiedCommandLineID == item.id
        let showExpandedCommand = item.isShell && (
            fullCommand.contains("\n")
                || fullCommand.count > 64
                || fullCommand != (item.displaySubtitle ?? item.displayTitle)
        )
        let formattedArgs = item.isShell
            ? ""
            : InspectorCommandsStore.formattedArguments(
                item.arguments, unwrapMCPCall: item.isMCPProxyCall
            )
        let showStatusPill = item.status != .succeeded || item.isBackgroundJob || item.jobID != nil
        let isFollowingTail = followingTailCommandIDs.contains(item.id)
        let followBinding = Binding<Bool>(
            get: { followingTailCommandIDs.contains(item.id) },
            set: { following in
                if following {
                    followingTailCommandIDs.insert(item.id)
                } else {
                    followingTailCommandIDs.remove(item.id)
                }
            }
        )
        let scrollToken = scrollToBottomTokens[item.id] ?? 0

        let rawOutput = resolvedSpilledCommandOutputs[item.id] ?? item.output
        let pcodeSpill = resolvedSpilledCommandOutputs[item.id] == nil
            ? AgentReportResolver.parseSpill(item.output)
            : nil
        let antigravitySpillPath = resolvedSpilledCommandOutputs[item.id] == nil
            ? Self.parseAntigravitySpillPath(item.output)
            : nil
        let spillFailed = failedSpilledCommandIDs.contains(item.id)

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if showExpandedCommand {
                    // The row above cuts long/multiline commands to one line; here it is whole.
                    HStack(alignment: .top, spacing: 6) {
                        Text(fullCommand)
                            .font(Font(resolvedCodeFont as CTFont))
                            .foregroundStyle(.primary)
                            .lineLimit(Self.commandLineLimit)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            actions.copyToClipboard(fullCommand)
                            copiedCommandLineID = item.id
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                if copiedCommandLineID == item.id {
                                    copiedCommandLineID = nil
                                }
                            }
                        } label: {
                            Image(systemName: isCommandCopied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(isCommandCopied ? AnyShapeStyle(.pcodeSuccess) : AnyShapeStyle(.secondary))
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Copy command")
                        .accessibilityLabel("Copy command")
                    }
                } else if !item.isShell && !formattedArgs.isEmpty {
                    toolArgumentsSection(
                        itemID: item.id,
                        formattedArgs: formattedArgs,
                        isCopied: isCommandCopied
                    )
                }

                HStack(spacing: 5) {
                    if showStatusPill {
                        statusPill(for: item)
                    }

                    if let jobID = item.jobID, !jobID.isEmpty {
                        ActivityChip(text: jobID)
                    }

                    Spacer(minLength: 4)

                    Button {
                        state.wrapCommandOutput.toggle()
                    } label: {
                        Label("Wrap", systemImage: "text.word.spacing")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .tint(state.wrapCommandOutput ? .accentColor : nil)
                    .controlSize(.mini)
                    .help(state.wrapCommandOutput ? "Disable line wrapping" : "Wrap long output lines")

                    if item.isShell && item.isRunning && !isFollowingTail {
                        Button {
                            followingTailCommandIDs.insert(item.id)
                            scrollToBottomTokens[item.id, default: 0] &+= 1
                        } label: {
                            Label("Tail", systemImage: "arrow.down.to.line")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("Resume auto-scrolling output")
                    }

                    if item.isShell && item.isRunning && item.isBackgroundJob {
                        Button(role: .destructive) {
                            actions.stopJob(item.jobID ?? InspectorCommandsStore.registryJobID(for: item.id))
                        } label: {
                            Label("Kill", systemImage: "stop.circle.fill")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .tint(.pcodeError)
                        .controlSize(.mini)
                        .help("Stop running background job")
                    }

                    if item.isShell && !showExpandedCommand {
                        Button {
                            actions.copyToClipboard(fullCommand)
                            copiedCommandLineID = item.id
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                if copiedCommandLineID == item.id {
                                    copiedCommandLineID = nil
                                }
                            }
                        } label: {
                            Label(isCommandCopied ? "Copied" : "Copy Cmd", systemImage: isCommandCopied ? "checkmark" : "terminal")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("Copy command")
                    }

                    Button {
                        actions.copyToClipboard(rawOutput)
                        copiedCommandID = item.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if copiedCommandID == item.id {
                                copiedCommandID = nil
                            }
                        }
                    } label: {
                        Label(
                            isCopied ? "Copied" : (item.isShell ? "Copy Output" : "Copy Result"),
                            systemImage: isCopied ? "checkmark" : "doc.on.doc"
                        )
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(rawOutput.isEmpty)
                    .help(item.isShell ? "Copy command output" : "Copy tool result")

                    Button {
                        actions.insertIntoComposer(Self.promptReference(for: item))
                    } label: {
                        Label("Reference", systemImage: "text.insert")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(item.isShell ? "Reference command and output in prompt" : "Reference tool call and output in prompt")

                    Button {
                        actions.revealInTranscript(item.id)
                    } label: {
                        Image(systemName: "arrow.up.backward.square")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show in Transcript")
                    .accessibilityLabel("Show in Transcript")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(isDark ? 0.03 : 0.025))

            Divider()

            if rawOutput.isEmpty {
                VStack(spacing: 6) {
                    if item.isRunning {
                        ProgressView()
                            .controlSize(.small)
                        Text(item.isShell ? "Waiting for output…" : "Waiting for result…")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    } else {
                        Text(item.isShell ? "No output" : "No result")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                let shown = Self.trimmingTrailingNewlines(rawOutput)
                CommandOutputTailView(
                    commandID: item.id,
                    text: shown,
                    font: resolvedCodeFont,
                    textColor: foregroundColor
                        ?? (isDark ? NSColor(white: 0.90, alpha: 1.0) : NSColor(white: 0.12, alpha: 1.0)),
                    isRunning: item.isRunning,
                    wrapLines: state.wrapCommandOutput,
                    isFollowingTail: followBinding,
                    scrollToBottomToken: scrollToken
                )
                .frame(maxWidth: .infinity)
                .frame(height: Self.commandOutputHeight(
                    for: shown,
                    font: resolvedCodeFont,
                    wrapLines: state.wrapCommandOutput
                ))

                if pcodeSpill != nil || antigravitySpillPath != nil {
                    Divider().opacity(0.4)
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(spillFailed ? "Full output unavailable" : "Output truncated")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if !spillFailed {
                            Button("Load full output") {
                                loadSpilledCommandOutput(
                                    commandID: item.id,
                                    pcodeHandle: pcodeSpill?.handle,
                                    filePath: antigravitySpillPath
                                )
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)

                            if let filePath = antigravitySpillPath {
                                Button("Open file") {
                                    actions.openSource(filePath, nil, nil)
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(isDark ? 0.03 : 0.02))
                }
            }
        }
    }

    @ViewBuilder
    private func toolArgumentsSection(
        itemID: String,
        formattedArgs: String,
        isCopied: Bool
    ) -> some View {
        let lineCount = formattedArgs.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Arguments")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button {
                    actions.copyToClipboard(formattedArgs)
                    copiedCommandLineID = itemID
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedCommandLineID == itemID {
                            copiedCommandLineID = nil
                        }
                    }
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isCopied ? AnyShapeStyle(.pcodeSuccess) : AnyShapeStyle(.secondary))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy arguments")
                .accessibilityLabel("Copy arguments")
            }

            let codeText = Text(formattedArgs)
                .font(Font(resolvedCodeFont as CTFont))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if lineCount > 7 || formattedArgs.count > 360 {
                    ScrollView {
                        codeText
                            .padding(.horizontal, 7)
                            .padding(.vertical, 5)
                    }
                    .frame(maxHeight: 132)
                } else {
                    codeText
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.045 : 0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isDark ? 0.08 : 0.06), lineWidth: 1)
            )
        }
    }

    private func loadSpilledCommandOutput(
        commandID: String,
        pcodeHandle: String?,
        filePath: String?
    ) {
        Task {
            let loaded: String? = await Task.detached(priority: .userInitiated) {
                if let handle = pcodeHandle {
                    return AgentReportResolver.loadRawSpilledText(handle: handle)
                }
                if let path = filePath {
                    return Self.loadSafeSpilledOutputFile(atPath: path)
                }
                return nil
            }.value
            await MainActor.run {
                if let loaded {
                    resolvedSpilledCommandOutputs[commandID] = loaded
                } else {
                    failedSpilledCommandIDs.insert(commandID)
                }
            }
        }
    }

    private static let antigravitySpillRegex = try? NSRegularExpression(
        pattern: #"You can find the full output in a file at (file://[^\s]+)"#
    )

    private nonisolated static func canonicalSpillRoots(_ allowedRoots: [String]?) -> [String] {
        let rawRoots: [String]
        if let allowedRoots {
            rawRoots = allowedRoots
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            let stateRoot = AgentReportResolver.defaultToolResultsDirectory
                .deletingLastPathComponent()
                .standardizedFileURL.path
            rawRoots = [
                URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".gemini").standardizedFileURL.path,
                stateRoot,
                NSTemporaryDirectory(),
            ]
        }
        return rawRoots.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("/") else { return nil }
            let canonical = URL(fileURLWithPath: trimmed, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            guard !canonical.isEmpty, canonical != "/" else { return nil }
            return canonical.hasSuffix("/") ? canonical : canonical + "/"
        }
    }

    /// Extracts and validates a local `file://` spill path from an Antigravity truncation notice
    /// near the head or tail of command output.
    nonisolated static func parseAntigravitySpillPath(
        _ output: String,
        allowedRoots: [String]? = nil
    ) -> String? {
        guard let regex = antigravitySpillRegex else { return nil }
        let nonEmptyLines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let candidates = Array(nonEmptyLines.prefix(6)) + Array(nonEmptyLines.suffix(6))
        let roots = canonicalSpillRoots(allowedRoots)
        guard !roots.isEmpty else { return nil }

        for line in candidates {
            let ns = line as NSString
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges > 1
            else { continue }
            var rawURL = ns.substring(with: match.range(at: 1))
            while let last = rawURL.last, last == "." || last == ")" || last == "]" || last == "," {
                rawURL.removeLast()
            }
            guard let url = URL(string: rawURL), url.isFileURL else { continue }
            if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
                continue
            }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix("/") else { continue }
            let resolvedParent = URL(fileURLWithPath: path)
                .deletingLastPathComponent()
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            let canonicalPath = URL(fileURLWithPath: resolvedParent, isDirectory: true)
                .appendingPathComponent((path as NSString).lastPathComponent)
                .standardizedFileURL.path
            guard roots.contains(where: { canonicalPath.hasPrefix($0) }) else { continue }
            return path
        }
        return nil
    }

    /// Reads an Antigravity spilled output file after strictly validating via the opened fd
    /// (`O_NOFOLLOW | O_NONBLOCK`, `fstat`, and `fcntl(F_GETPATH)`) that it is a regular
    /// non-symlink file owned by `getuid()`, <= `maxSpillBytes`, under `~/.gemini`,
    /// `~/.local/state/pcode`, or `NSTemporaryDirectory()`.
    nonisolated static func loadSafeSpilledOutputFile(
        atPath path: String,
        allowedRoots: [String]? = nil
    ) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let roots = canonicalSpillRoots(allowedRoots)
        guard !roots.isEmpty else { return nil }

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid()
        else { return nil }

        var realBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &realBuf) == 0 else { return nil }
        let realPath = String(cString: realBuf)
        guard roots.contains(where: { realPath.hasPrefix($0) }) else { return nil }

        let maxBytes = AgentReportResolver.maxSpillBytes
        let fileSize = Int(st.st_size)
        guard fileSize >= 0, fileSize <= maxBytes else { return nil }

        var data = Data()
        data.reserveCapacity(min(fileSize, maxBytes))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while data.count <= maxBytes {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                if data.count + n > maxBytes { return nil }
                data.append(contentsOf: buffer.prefix(n))
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return String(data: data, encoding: .utf8)
    }

    static func fullCommand(_ item: InspectorCommandItem) -> String {
        item.command.isEmpty ? item.displayTitle : item.command
    }

    /// Enough for any one-liner; a longer script (a heredoc) is cut, and Copy still takes all of it.
    static let commandLineLimit = 8

    /// Output text never scrolls past this; longer output scrolls inside it.
    static let commandOutputMaxHeight: CGFloat = 280
    /// The output view's `textContainerInset`; its height counts twice in the pane height.
    static let commandOutputInset = NSSize(width: 10, height: 8)

    /// A trailing newline would leave an empty last line in the output view.
    static func trimmingTrailingNewlines(_ text: String) -> String {
        guard let last = text.lastIndex(where: { !$0.isNewline }) else { return "" }
        return String(text[...last])
    }

    /// Height that shows `text` without scrolling, capped at `commandOutputMaxHeight`, so a
    /// three-line command gets a three-line pane instead of a mostly empty box. Every newline
    /// counts, so callers trim trailing ones first. Scrollers are overlay-style and take no room.
    static func commandOutputHeight(
        for text: String,
        font: NSFont,
        wrapLines: Bool = false,
        estimatedCharsPerLine: Int = 72
    ) -> CGFloat {
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let verticalInset = commandOutputInset.height * 2
        let maxLines = Int(((commandOutputMaxHeight - verticalInset) / lineHeight).rounded(.up))
        var lines = 0
        if wrapLines {
            let widthChars = max(20, estimatedCharsPerLine)
            for segment in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let visual = max(1, (segment.count + widthChars - 1) / widthChars)
                lines += visual
                if lines >= maxLines { break }
            }
            lines = max(1, lines)
        } else {
            lines = 1
            for byte in text.utf8 where byte == 0x0A {
                lines += 1
                if lines >= maxLines { break }
            }
        }
        return min(commandOutputMaxHeight, CGFloat(lines) * lineHeight + verticalInset)
    }

    func statusPill(for item: InspectorCommandItem) -> some View {
        let label: String
        let color: Color
        switch item.status {
        case .running:
            label = item.isBackgroundJob ? "Background · Running" : "Running"
            color = .accentColor
        case .succeeded:
            label = item.isBackgroundJob ? "Background · Done" : "Succeeded"
            color = .pcodeSuccess
        case .exitedNonZero:
            if let code = item.exitCode {
                label = "Exit \(code)"
            } else {
                label = "Exited non-zero"
            }
            color = .pcodeAttention
        case .failed:
            if let code = item.exitCode {
                label = "Failed · Exit \(code)"
            } else {
                label = "Failed"
            }
            color = .pcodeError
        }

        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(color.opacity(isDark ? 0.2 : 0.12))
            )
    }
}

// MARK: - AppKit Monospace Live Output Tailer

/// Read-only selectable monospace `NSTextView` inside an `NSScrollView` that auto-scrolls
/// to the bottom while a command is running unless the user manually scrolls up.
private struct CommandOutputTailView: NSViewRepresentable {
    let commandID: String
    let text: String
    let font: NSFont
    let textColor: NSColor
    let isRunning: Bool
    let wrapLines: Bool
    @Binding var isFollowingTail: Bool
    let scrollToBottomToken: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(isFollowingTail: $isFollowingTail)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wrapLines
        scrollView.autohidesScrollers = true
        // Overlay even with "Show scroll bars: Always": the pane is sized to its text and has
        // no room reserved for a legacy scroller.
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = false
        textView.drawsBackground = false
        textView.textContainerInset = InspectorActivityView.commandOutputInset
        textView.font = font
        textView.textColor = textColor
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        applyWrapConfiguration(scrollView: scrollView, textView: textView)

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true

        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        context.coordinator.lastWrapLines = wrapLines
        context.coordinator.startObservingScroll(of: scrollView)

        updateContent(scrollView: scrollView, textView: textView, coordinator: context.coordinator, forceScrollToBottom: isRunning)
        return scrollView
    }

    private func applyWrapConfiguration(scrollView: NSScrollView, textView: NSTextView) {
        if wrapLines {
            let clipWidth = scrollView.contentView.bounds.width
            scrollView.hasHorizontalScroller = false
            textView.isHorizontallyResizable = false
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(
                width: clipWidth > 0 ? clipWidth : CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            if clipWidth > 0 {
                var frame = textView.frame
                frame.size.width = clipWidth
                textView.frame = frame
            }
        } else {
            scrollView.hasHorizontalScroller = true
            textView.isHorizontallyResizable = true
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.isFollowingTail = $isFollowingTail

        let clipWidth = scrollView.contentView.bounds.width
        if context.coordinator.lastWrapLines != wrapLines
            || (wrapLines && clipWidth > 0 && abs(textView.frame.width - clipWidth) > 0.5)
        {
            context.coordinator.lastWrapLines = wrapLines
            applyWrapConfiguration(scrollView: scrollView, textView: textView)
            if let textContainer = textView.textContainer {
                textView.layoutManager?.ensureLayout(for: textContainer)
            }
        }

        let switchedCommand = context.coordinator.lastCommandID != commandID
        let explicitScrollRequest = context.coordinator.lastScrollToken != scrollToBottomToken
        context.coordinator.lastScrollToken = scrollToBottomToken

        let shouldForceBottom = explicitScrollRequest || (switchedCommand && isRunning)
        updateContent(
            scrollView: scrollView,
            textView: textView,
            coordinator: context.coordinator,
            forceScrollToBottom: shouldForceBottom
        )
    }

    private func updateContent(
        scrollView: NSScrollView,
        textView: NSTextView,
        coordinator: Coordinator,
        forceScrollToBottom: Bool
    ) {
        let commandChanged = coordinator.lastCommandID != commandID
        let textChanged = coordinator.lastText != text
        let fontChanged = textView.font != font

        if fontChanged {
            textView.font = font
        }
        if textView.textColor != textColor {
            textView.textColor = textColor
        }

        if commandChanged || textChanged {
            let previousOrigin = scrollView.contentView.bounds.origin
            let shouldTail = forceScrollToBottom || (isRunning && isFollowingTail)

            coordinator.suppressScrollObservation = true
            textView.string = text
            textView.textColor = textColor
            textView.font = font
            coordinator.lastCommandID = commandID
            coordinator.lastText = text

            if shouldTail {
                if let textContainer = textView.textContainer {
                    textView.layoutManager?.ensureLayout(for: textContainer)
                }
                textView.scrollToEndOfDocument(nil)
            } else if !commandChanged {
                scrollView.contentView.scroll(to: previousOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            } else {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
            coordinator.suppressScrollObservation = false
        } else if forceScrollToBottom {
            coordinator.suppressScrollObservation = true
            textView.scrollToEndOfDocument(nil)
            coordinator.suppressScrollObservation = false
        }
    }

    final class Coordinator: NSObject {
        weak var scrollView: NSScrollView?
        weak var textView: NSTextView?
        var isFollowingTail: Binding<Bool>
        var lastCommandID: String?
        var lastText: String = ""
        var lastScrollToken: Int = 0
        var lastWrapLines: Bool = false
        var suppressScrollObservation = false
        private var observer: NSObjectProtocol?

        init(isFollowingTail: Binding<Bool>) {
            self.isFollowingTail = isFollowingTail
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func startObservingScroll(of scrollView: NSScrollView) {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            observer = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: nil
            ) { [weak self] _ in
                self?.handleBoundsDidChange()
            }
        }

        private func handleBoundsDidChange() {
            guard !suppressScrollObservation,
                  let scrollView,
                  let documentView = scrollView.documentView
            else { return }

            let visibleMaxY = scrollView.contentView.bounds.maxY
            let documentHeight = documentView.bounds.height
            let atBottom = documentHeight <= scrollView.contentView.bounds.height
                || visibleMaxY >= documentHeight - 24

            if isFollowingTail.wrappedValue != atBottom {
                DispatchQueue.main.async { [weak self] in
                    self?.isFollowingTail.wrappedValue = atBottom
                }
            }
        }
    }
}
