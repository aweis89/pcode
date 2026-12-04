import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

// MARK: - Agents Store

/// Per-session live store aggregating delegated sub-agents and their nested tool calls
/// from `PCodeHostEvent` streams.
@MainActor
final class PCodeInspectorAgentsStore: ObservableObject {
    @Published private(set) var agents: [PCodeInspectorAgentItem] = []

    /// Number of active (`.running` or `.waiting`) sub-agents, used for the Inspector tab badge.
    var activeCount: Int {
        agents.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
    }

    private struct NestedCallRecord {
        let callID: String
        var call: PCodePeekToolCall
    }

    private struct AgentRecord {
        let id: String
        var parentAgentID: String?
        var workerID: String?
        var role: String
        var detail: String
        var agentType: String
        var taskPrompt: String
        var activityPhase: String
        var model: String?
        var workspaceMode: String?
        var branch: String?
        var planStep: String?
        var tokens: Int?
        var review: String?
        var fallback: String?
        var livePlan: [PCodePlanItem]
        var liveThinking: String
        var liveText: String
        var status: PCodeInspectorAgentItem.Status
        var startedAt: Date?
        var elapsedSeconds: Double?
        var nestedCalls: [NestedCallRecord]
        var reportMarkdown: String
        var pendingQuestion: String?
        var error: String?
        var lastActivityAt: Date
        var sequence: Int
        var createdSequence: Int
        var turnID: String?
        var turnIndex: Int?
        var turnTitle: String?

        func makeItem() -> PCodeInspectorAgentItem {
            PCodeInspectorAgentItem(
                id: id,
                parentAgentID: parentAgentID,
                workerID: workerID,
                role: role,
                detail: detail,
                agentType: agentType,
                taskPrompt: taskPrompt,
                activityPhase: activityPhase,
                model: model,
                workspaceMode: workspaceMode,
                branch: branch,
                planStep: planStep,
                tokens: tokens,
                review: review,
                fallback: fallback,
                livePlan: livePlan,
                liveThinking: liveThinking,
                liveText: liveText,
                status: status,
                startedAt: startedAt,
                elapsedSeconds: elapsedSeconds,
                nestedCalls: nestedCalls.map(\.call),
                reportMarkdown: reportMarkdown,
                pendingQuestion: pendingQuestion,
                error: error,
                lastActivityAt: lastActivityAt,
                sequence: sequence,
                createdSequence: createdSequence,
                turnID: turnID,
                turnIndex: turnIndex,
                turnTitle: turnTitle
            )
        }
    }

    private var recordsByID: [String: AgentRecord] = [:]
    private var pendingChildrenByParent: [String: [NestedCallRecord]] = [:]
    private var childParentByCallID: [String: String] = [:]
    private var nestedIntIDByCallID: [String: Int] = [:]
    private var nextNestedIntID: Int = 1
    private var syntheticAgentCounter: Int = 0
    private var sequence: Int = 0
    private var currentTurnIndex: Int = 0
    private var currentTurnID: String?
    private var currentTurnTitle: String?

    /// Orders this store's records among the session's other activity (the pane hands its
    /// agents and commands stores one sequencer between them).
    private let sequencer: PCodeActivitySequencer

    init(sequencer: PCodeActivitySequencer = PCodeActivitySequencer()) {
        self.sequencer = sequencer
    }

    // MARK: - Queries

    func agent(for id: String) -> PCodeInspectorAgentItem? {
        recordsByID[id]?.makeItem()
    }

    /// Top-level agents (those with no parent agent, or whose parent isn't tracked in this store).
    var rootAgents: [PCodeInspectorAgentItem] {
        agents.filter { item in
            guard let parentID = item.parentAgentID, !parentID.isEmpty else { return true }
            return recordsByID[parentID] == nil
        }
    }

    /// Direct child sub-agents spawned by `parentID`, in chronological order.
    func childAgents(of parentID: String) -> [PCodeInspectorAgentItem] {
        agents.filter { $0.parentAgentID == parentID }
    }

    /// Ancestor agent IDs from immediate parent upward (cycle-safe), for auto-expanding nested focus targets.
    func ancestorIDs(of agentID: String) -> [String] {
        var result: [String] = []
        var visited: Set<String> = [agentID]
        var current = recordsByID[agentID]?.parentAgentID
        while let parentID = current, !parentID.isEmpty, !visited.contains(parentID), recordsByID[parentID] != nil {
            result.append(parentID)
            visited.insert(parentID)
            current = recordsByID[parentID]?.parentAgentID
        }
        return result
    }

    func reset() {
        resetInternal()
        agents = []
    }

    // MARK: - Event Ingestion

    func apply(_ event: PCodeHostEvent, now: Date = Date()) {
        applyInternal(event, now: now, replayingHistory: false)
    }

    /// Optional hook for `WorkerStatus` notifications (waiting question, worker ID, status, metadata).
    func updateWorkerState(
        callID: String,
        workerID: String? = nil,
        status: PCodeInspectorAgentItem.Status? = nil,
        pendingQuestion: String? = nil,
        fallback: String? = nil,
        tokens: Int? = nil,
        review: String? = nil,
        workspace: String? = nil,
        clearPendingQuestion: Bool = false,
        now: Date = Date(),
        replayingHistory: Bool = false
    ) {
        guard var record = recordsByID[callID] else { return }
        var changed = false
        if let workerID, !workerID.isEmpty, record.workerID != workerID {
            record.workerID = workerID
            changed = true
        }
        if let tokens, record.tokens != tokens {
            record.tokens = tokens
            changed = true
        }
        if let review {
            let trimmed = review.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, record.review != trimmed {
                record.review = trimmed
                changed = true
            }
        }
        if let workspace {
            let trimmed = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, record.workspaceMode != trimmed {
                record.workspaceMode = trimmed
                changed = true
            }
        }
        let isAlreadySettled = record.status != .running && record.status != .waiting
        if let status, record.status != status {
            let statusIsActive = (status == .running || status == .waiting)
            if !(isAlreadySettled && statusIsActive) {
                record.status = status
                changed = true
                if !statusIsActive {
                    if record.pendingQuestion != nil {
                        record.pendingQuestion = nil
                    }
                    if record.fallback != nil {
                        record.fallback = nil
                    }
                    if !record.activityPhase.isEmpty {
                        record.activityPhase = ""
                    }
                    let childFailed = (status == .failed || status == .cancelled)
                    for idx in record.nestedCalls.indices where record.nestedCalls[idx].call.isRunning {
                        record.nestedCalls[idx].call = Self.settling(record.nestedCalls[idx].call, failed: childFailed)
                    }
                }
            }
        }
        let isCurrentlyActive = record.status == .running || record.status == .waiting
        if clearPendingQuestion {
            if record.pendingQuestion != nil {
                record.pendingQuestion = nil
                changed = true
            }
            if record.fallback != nil {
                record.fallback = nil
                changed = true
            }
            if record.status == .waiting {
                record.status = .running
                changed = true
            }
        } else if isCurrentlyActive, let pendingQuestion {
            let trimmed = pendingQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if record.pendingQuestion != nil {
                    record.pendingQuestion = nil
                    changed = true
                }
                if record.fallback != nil {
                    record.fallback = nil
                    changed = true
                }
                if record.status == .waiting {
                    record.status = .running
                    changed = true
                }
            } else {
                if record.pendingQuestion != trimmed {
                    record.pendingQuestion = trimmed
                    changed = true
                }
                if let fallback {
                    let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedFallback.isEmpty, record.fallback != trimmedFallback {
                        record.fallback = trimmedFallback
                        changed = true
                    }
                }
                if record.status == .running {
                    record.status = .waiting
                    changed = true
                }
            }
        } else if isCurrentlyActive, let fallback {
            let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFallback.isEmpty, record.fallback != trimmedFallback {
                record.fallback = trimmedFallback
                changed = true
            }
        }
        guard changed else { return }
        sequence = sequencer.next()
        record.lastActivityAt = now
        record.sequence = sequence
        recordsByID[callID] = record
        if !replayingHistory {
            rebuildAgents()
        }
    }

    /// Backfills metadata recovered asynchronously from a spilled report's YAML frontmatter.
    func applySpilledMetadata(callID: String, metadata: PCodeAgentReportResolver.FrontmatterMetadata) {
        guard var record = recordsByID[callID] else { return }
        var changed = false
        if (record.workerID ?? "").isEmpty, let workerID = metadata.workerID, !workerID.isEmpty {
            record.workerID = workerID
            changed = true
        }
        if (record.workspaceMode ?? "").isEmpty, let mode = metadata.workspaceMode, !mode.isEmpty {
            record.workspaceMode = mode
            changed = true
        }
        if (record.branch ?? "").isEmpty, let branch = metadata.branch, !branch.isEmpty {
            record.branch = branch
            changed = true
        }
        if (record.model ?? "").isEmpty, let model = metadata.model, !model.isEmpty {
            record.model = model
            changed = true
        }
        guard changed else { return }
        recordsByID[callID] = record
        rebuildAgents()
    }

    private func applyInternal(_ event: PCodeHostEvent, now: Date, replayingHistory: Bool) {
        switch event {
        case .turnStarted(let prompt, let isSide, let runID):
            guard !isSide else { return }
            currentTurnIndex += 1
            currentTurnID = runID.isEmpty ? nil : runID
            currentTurnTitle = Self.firstLineSnippet(prompt)

        case .user(let text):
            if currentTurnIndex == 0 {
                currentTurnIndex = 1
            }
            if currentTurnTitle == nil || currentTurnTitle?.isEmpty == true {
                currentTurnTitle = Self.firstLineSnippet(text)
            }

        case .toolStarted(
            let callID,
            let parentCallID,
            let name,
            let detail,
            let command,
            let purpose,
            let arguments,
            let agent,
            let task,
            let activity
        ):
            guard !callID.isEmpty else { return }
            var changed = false

            let isDelegate = Self.isDelegateTool(name)
            if isDelegate {
                if upsertAgentStarted(
                    callID: callID,
                    parentCallID: parentCallID,
                    detail: detail,
                    purpose: purpose,
                    arguments: arguments,
                    agent: agent,
                    task: task,
                    activity: activity,
                    now: now,
                    replayingHistory: replayingHistory
                ) {
                    changed = true
                }
            }

            if !parentCallID.isEmpty && !isDelegate {
                let child = makeStartedChildCall(
                    callID: callID,
                    name: name,
                    detail: (detail.isEmpty && name != "wait_for_job") ? purpose : detail,
                    command: command,
                    purpose: purpose,
                    now: now,
                    replayingHistory: replayingHistory
                )
                attachChild(child, toParent: parentCallID, now: now)
                changed = true
            }

            if changed && !replayingHistory {
                rebuildAgents()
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
            let exitCode
        ):
            var changed = false
            let isTrackedAgent = !callID.isEmpty && recordsByID[callID] != nil

            let isDelegateOrTracked = Self.isDelegateTool(name) || isTrackedAgent
            if isDelegateOrTracked {
                let resolvedID: String
                if !callID.isEmpty {
                    resolvedID = callID
                } else {
                    syntheticAgentCounter += 1
                    resolvedID = "agent-\(syntheticAgentCounter)"
                }
                upsertAgentSummary(
                    callID: resolvedID,
                    parentCallID: parentCallID,
                    detail: detail,
                    failed: failed,
                    elapsedSeconds: elapsedSeconds,
                    error: error,
                    result: result,
                    now: now,
                    replayingHistory: replayingHistory
                )
                changed = true
            }

            let resolvedParent = !parentCallID.isEmpty
                ? parentCallID
                : (callID.isEmpty ? "" : (childParentByCallID[callID] ?? ""))

            if !resolvedParent.isEmpty && !isDelegateOrTracked {
                let childKey: String
                if !callID.isEmpty {
                    childKey = callID
                } else {
                    syntheticAgentCounter += 1
                    childKey = "nested-\(syntheticAgentCounter)"
                }
                let child = makeSettledChildCall(
                    callID: childKey,
                    parentCallID: resolvedParent,
                    name: name,
                    detail: detail,
                    command: command,
                    failed: failed,
                    elapsedSeconds: elapsedSeconds,
                    error: error,
                    result: result,
                    isBackgroundJob: isBackgroundJob,
                    exitCode: exitCode
                )
                attachChild(child, toParent: resolvedParent, now: now)
                changed = true
            }

            if changed && !replayingHistory {
                rebuildAgents()
            }

        case .commandOutput(let callID, let command, let output):
            guard !callID.isEmpty, let parentID = childParentByCallID[callID] else { return }
            if updateChildOutput(callID: callID, parentID: parentID, command: command, output: output) {
                if !replayingHistory {
                    rebuildAgents()
                }
            }

        case .dropOutput(let callID):
            guard !callID.isEmpty, let parentID = childParentByCallID[callID] else { return }
            if settleRunningChild(callID: callID, parentID: parentID, failed: false) {
                if !replayingHistory {
                    rebuildAgents()
                }
            }

        case .workerStatus(
            let callID,
            let workerID,
            let question,
            let answered,
            let status,
            let fallback,
            let tokens,
            let review,
            let workspace
        ):
            let mappedStatus: PCodeInspectorAgentItem.Status? = {
                guard let status else { return nil }
                switch status.lowercased() {
                case "running": return .running
                case "waiting": return .waiting
                case "done", "completed": return .completed
                case "failed", "error": return .failed
                case "stopped", "cancelled", "canceled": return .cancelled
                default: return nil
                }
            }()
            updateWorkerState(
                callID: callID,
                workerID: workerID.isEmpty ? nil : workerID,
                status: mappedStatus,
                pendingQuestion: question,
                fallback: fallback,
                tokens: tokens,
                review: review,
                workspace: workspace,
                clearPendingQuestion: answered != nil,
                now: now,
                replayingHistory: replayingHistory
            )

        case .childText(let callID, let text, let thinking, let start):
            guard !callID.isEmpty, !text.isEmpty, var record = recordsByID[callID] else { return }
            let maxChars = 8_000
            if thinking {
                if start && !record.liveThinking.isEmpty {
                    record.liveThinking += "\n\n" + text
                } else {
                    record.liveThinking += text
                }
                if record.liveThinking.count > maxChars {
                    record.liveThinking = String(record.liveThinking.suffix(maxChars))
                }
            } else {
                if start && !record.liveText.isEmpty {
                    record.liveText += "\n\n" + text
                } else {
                    record.liveText += text
                }
                if record.liveText.count > maxChars {
                    record.liveText = String(record.liveText.suffix(maxChars))
                }
            }
            recordsByID[callID] = record
            if !replayingHistory {
                rebuildAgents()
            }

        case .childPlan(let callID, let items):
            guard !callID.isEmpty, var record = recordsByID[callID] else { return }
            guard record.livePlan != items else { return }
            record.livePlan = items
            recordsByID[callID] = record
            if !replayingHistory {
                rebuildAgents()
            }

        case .turnEnded(let status, _):
            let settled = settleActiveAgents(for: status, now: now, replayingHistory: replayingHistory)
            if settled && !replayingHistory {
                rebuildAgents()
            }

        case .history(let events):
            resetInternal()
            for historical in events {
                applyInternal(historical, now: now, replayingHistory: true)
            }
            _ = settleActiveAgents(for: .complete, now: now, replayingHistory: true)
            rebuildAgents()

        case .conversationReset:
            resetInternal()
            agents = []

        default:
            break
        }
    }

    // MARK: - Internal Helpers

    private func resetInternal() {
        recordsByID.removeAll()
        pendingChildrenByParent.removeAll()
        childParentByCallID.removeAll()
        nestedIntIDByCallID.removeAll()
        nextNestedIntID = 1
        syntheticAgentCounter = 0
        sequence = 0
        currentTurnIndex = 0
        currentTurnID = nil
        currentTurnTitle = nil
    }

    @discardableResult
    private func upsertAgentStarted(
        callID: String,
        parentCallID: String,
        detail: String,
        purpose: String,
        arguments: String,
        agent: String,
        task: String,
        activity: String,
        now: Date,
        replayingHistory: Bool
    ) -> Bool {
        let trimmedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedParent = parentCallID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAgent = agent.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedActivity = activity.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedArgs = Self.parseDelegateArguments(arguments)

        let incomingTaskPrompt: String = {
            if let argPrompt = parsedArgs.taskPrompt, !argPrompt.isEmpty { return argPrompt }
            return trimmedTask
        }()
        let incomingAgentType = !trimmedAgent.isEmpty ? trimmedAgent : "worker"
        let cleanedDetail = Self.stripLeadingAgentPrefix(trimmedDetail, agentType: incomingAgentType)

        if var record = recordsByID[callID] {
            // Restated ToolStarted heartbeat (e.g. activity phase change): update metadata/phase
            // in place without bumping createdSequence/sequence/lastActivityAt or clobbering
            // waiting status or errors.
            var changed = false
            if !trimmedActivity.isEmpty && record.activityPhase != trimmedActivity {
                record.activityPhase = trimmedActivity
                changed = true
            }
            if !trimmedAgent.isEmpty && record.agentType == "worker" && trimmedAgent != "worker" {
                record.agentType = trimmedAgent
                changed = true
            }
            if record.taskPrompt.isEmpty && !incomingTaskPrompt.isEmpty {
                record.taskPrompt = incomingTaskPrompt
                changed = true
            }
            if (record.model ?? "").isEmpty, let model = parsedArgs.model, !model.isEmpty {
                record.model = model
                changed = true
            }
            if (record.workspaceMode ?? "").isEmpty, let mode = parsedArgs.workspaceMode, !mode.isEmpty {
                record.workspaceMode = mode
                changed = true
            }
            if (record.planStep ?? "").isEmpty, let step = parsedArgs.planStep, !step.isEmpty {
                record.planStep = step
                changed = true
            }
            if record.parentAgentID == nil && !trimmedParent.isEmpty {
                record.parentAgentID = trimmedParent
                changed = true
            }
            if record.workerID == nil {
                if let extracted = Self.extractWorkerID(from: trimmedDetail) ?? Self.extractWorkerID(from: trimmedPurpose) {
                    record.workerID = extracted
                    changed = true
                }
            }
            if record.role == "Sub-agent" || record.role.isEmpty {
                let candidate = !trimmedPurpose.isEmpty ? trimmedPurpose : (!trimmedTask.isEmpty ? trimmedTask : cleanedDetail)
                if !candidate.isEmpty && candidate != record.role {
                    record.role = candidate
                    changed = true
                }
            }
            if record.detail.isEmpty && !trimmedDetail.isEmpty {
                record.detail = trimmedDetail
                changed = true
            }
            if let buffered = pendingChildrenByParent.removeValue(forKey: callID), !buffered.isEmpty {
                for child in buffered {
                    Self.upsertNestedCall(child, into: &record.nestedCalls)
                }
                changed = true
            }
            if changed {
                recordsByID[callID] = record
            }
            return changed
        }

        sequence = sequencer.next()
        let createdSeq = sequence

        let resolvedRole: String
        if !trimmedPurpose.isEmpty {
            resolvedRole = trimmedPurpose
        } else if !trimmedTask.isEmpty {
            resolvedRole = trimmedTask
        } else if !cleanedDetail.isEmpty {
            resolvedRole = cleanedDetail
        } else {
            resolvedRole = "Sub-agent"
        }

        let workerID = Self.extractWorkerID(from: trimmedDetail)
            ?? Self.extractWorkerID(from: trimmedPurpose)

        let resolvedParentID: String? = !trimmedParent.isEmpty ? trimmedParent : nil

        var record = AgentRecord(
            id: callID,
            parentAgentID: resolvedParentID,
            workerID: workerID,
            role: resolvedRole,
            detail: trimmedDetail,
            agentType: incomingAgentType,
            taskPrompt: incomingTaskPrompt,
            activityPhase: trimmedActivity,
            model: parsedArgs.model,
            workspaceMode: parsedArgs.workspaceMode,
            branch: nil,
            planStep: parsedArgs.planStep,
            tokens: nil,
            review: nil,
            fallback: nil,
            livePlan: [],
            liveThinking: "",
            liveText: "",
            status: .running,
            startedAt: replayingHistory ? nil : now,
            elapsedSeconds: nil,
            nestedCalls: [],
            reportMarkdown: "",
            pendingQuestion: nil,
            error: nil,
            lastActivityAt: now,
            sequence: sequence,
            createdSequence: createdSeq,
            turnID: currentTurnID,
            turnIndex: currentTurnIndex > 0 ? currentTurnIndex : nil,
            turnTitle: currentTurnTitle
        )

        if let buffered = pendingChildrenByParent.removeValue(forKey: callID) {
            for child in buffered {
                Self.upsertNestedCall(child, into: &record.nestedCalls)
            }
        }

        recordsByID[callID] = record
        return true
    }

    private func upsertAgentSummary(
        callID: String,
        parentCallID: String,
        detail: String,
        failed: Bool,
        elapsedSeconds: Double?,
        error: String,
        result: String?,
        now: Date,
        replayingHistory: Bool
    ) {
        sequence = sequencer.next()
        let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedError = error.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedParent = parentCallID.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = recordsByID[callID]

        let resolvedRole: String
        if let existingRole = existing?.role, !existingRole.isEmpty, existingRole != "Sub-agent" {
            resolvedRole = existingRole
        } else if !trimmedDetail.isEmpty {
            resolvedRole = trimmedDetail
        } else if let existingRole = existing?.role, !existingRole.isEmpty {
            resolvedRole = existingRole
        } else {
            resolvedRole = "Sub-agent"
        }

        let resolvedDetail: String
        if !trimmedDetail.isEmpty {
            resolvedDetail = trimmedDetail
        } else if !trimmedError.isEmpty && (existing?.detail.isEmpty ?? true) {
            resolvedDetail = trimmedError
        } else {
            resolvedDetail = existing?.detail ?? ""
        }

        let resolvedReport: String
        if let result, !result.isEmpty {
            resolvedReport = result
        } else {
            resolvedReport = existing?.reportMarkdown ?? ""
        }

        let resolvedError: String?
        if !trimmedError.isEmpty {
            resolvedError = trimmedError
        } else if failed {
            resolvedError = existing?.error
        } else {
            resolvedError = nil
        }

        let resolvedElapsed: Double?
        if let elapsedSeconds {
            resolvedElapsed = elapsedSeconds
        } else if let startedAt = existing?.startedAt, !replayingHistory {
            resolvedElapsed = max(0, now.timeIntervalSince(startedAt))
        } else {
            resolvedElapsed = existing?.elapsedSeconds
        }

        let frontmatter = result.flatMap(PCodeAgentReportResolver.parseFrontmatterMetadata(_:))
        let workerID = existing?.workerID
            ?? frontmatter?.workerID
            ?? Self.extractWorkerID(from: trimmedDetail)
            ?? result.flatMap(Self.extractWorkerID(from:))

        var nestedCalls = existing?.nestedCalls ?? []
        if let buffered = pendingChildrenByParent.removeValue(forKey: callID) {
            for child in buffered {
                Self.upsertNestedCall(child, into: &nestedCalls)
            }
        }
        // Any nested child still marked running when its parent agent finishes is settled too.
        for idx in nestedCalls.indices where nestedCalls[idx].call.isRunning {
            nestedCalls[idx].call = Self.settling(nestedCalls[idx].call, failed: failed)
        }

        let status: PCodeInspectorAgentItem.Status = {
            if failed && existing?.status == .cancelled {
                return .cancelled
            }
            return failed ? .failed : .completed
        }()

        let resolvedParentID: String? = !trimmedParent.isEmpty ? trimmedParent : existing?.parentAgentID

        recordsByID[callID] = AgentRecord(
            id: callID,
            parentAgentID: resolvedParentID,
            workerID: workerID,
            role: resolvedRole,
            detail: resolvedDetail,
            agentType: existing?.agentType ?? "worker",
            taskPrompt: existing?.taskPrompt ?? "",
            activityPhase: "",
            model: existing?.model ?? frontmatter?.model,
            workspaceMode: existing?.workspaceMode ?? frontmatter?.workspaceMode,
            branch: existing?.branch ?? frontmatter?.branch,
            planStep: existing?.planStep,
            tokens: existing?.tokens,
            review: existing?.review,
            fallback: nil,
            livePlan: existing?.livePlan ?? [],
            liveThinking: existing?.liveThinking ?? "",
            liveText: existing?.liveText ?? "",
            status: status,
            startedAt: existing?.startedAt,
            elapsedSeconds: resolvedElapsed,
            nestedCalls: nestedCalls,
            reportMarkdown: resolvedReport,
            pendingQuestion: nil,
            error: resolvedError,
            lastActivityAt: now,
            sequence: sequence,
            createdSequence: existing?.createdSequence ?? sequence,
            turnID: existing?.turnID ?? currentTurnID,
            turnIndex: existing?.turnIndex ?? (currentTurnIndex > 0 ? currentTurnIndex : nil),
            turnTitle: existing?.turnTitle ?? currentTurnTitle
        )
    }

    private func intID(for callID: String) -> Int {
        if let existing = nestedIntIDByCallID[callID] {
            return existing
        }
        let assigned = nextNestedIntID
        nextNestedIntID += 1
        nestedIntIDByCallID[callID] = assigned
        return assigned
    }

    private func existingChildCall(callID: String, parentID: String) -> PCodePeekToolCall? {
        if let record = recordsByID[parentID],
           let found = record.nestedCalls.first(where: { $0.callID == callID })
        {
            return found.call
        }
        if let buffered = pendingChildrenByParent[parentID],
           let found = buffered.first(where: { $0.callID == callID })
        {
            return found.call
        }
        return nil
    }

    private func makeStartedChildCall(
        callID: String,
        name: String,
        detail: String,
        command: String,
        purpose: String,
        now: Date,
        replayingHistory: Bool
    ) -> NestedCallRecord {
        let parentID = childParentByCallID[callID]
        let existing = parentID.flatMap { existingChildCall(callID: callID, parentID: $0) }
        let call = PCodePeekToolCall(
            id: existing?.id ?? intID(for: callID),
            name: name.isEmpty ? (existing?.name ?? "tool") : name,
            detail: detail.isEmpty ? (existing?.detail ?? "") : detail,
            failed: false,
            elapsedSeconds: nil,
            command: command.isEmpty ? (existing?.command ?? "") : command,
            output: existing?.output ?? "",
            isRunning: true,
            startedAt: existing?.startedAt ?? (replayingHistory ? nil : now),
            isBackgroundJob: existing?.isBackgroundJob ?? false,
            exitCode: existing?.exitCode,
            purpose: purpose.isEmpty ? (existing?.purpose ?? "") : purpose
        )
        return NestedCallRecord(callID: callID, call: call)
    }

    private func makeSettledChildCall(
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
        exitCode: Int?
    ) -> NestedCallRecord {
        let existing = existingChildCall(callID: callID, parentID: parentCallID)
        let mergedDetail: String
        if !detail.isEmpty {
            mergedDetail = detail
        } else if !error.isEmpty {
            mergedDetail = error
        } else {
            mergedDetail = existing?.detail ?? ""
        }
        let resolvedOutput = result ?? existing?.output ?? ""
        let resolvedExitCode = exitCode
            ?? existing?.exitCode
            ?? PCodePeekToolCall.inferredExitCode(fromOutput: resolvedOutput)
        let call = PCodePeekToolCall(
            id: existing?.id ?? intID(for: callID),
            name: name.isEmpty ? (existing?.name ?? "tool") : name,
            detail: mergedDetail,
            failed: failed,
            elapsedSeconds: elapsedSeconds ?? existing?.elapsedSeconds,
            command: command.isEmpty ? (existing?.command ?? "") : command,
            output: resolvedOutput,
            isRunning: false,
            startedAt: nil,
            isBackgroundJob: isBackgroundJob || (existing?.isBackgroundJob ?? false),
            exitCode: resolvedExitCode,
            purpose: existing?.purpose ?? ""
        )
        return NestedCallRecord(callID: callID, call: call)
    }

    private func attachChild(_ child: NestedCallRecord, toParent parentCallID: String, now: Date) {
        childParentByCallID[child.callID] = parentCallID
        if var parent = recordsByID[parentCallID] {
            Self.upsertNestedCall(child, into: &parent.nestedCalls)
            sequence = sequencer.next()
            parent.lastActivityAt = now
            parent.sequence = sequence
            recordsByID[parentCallID] = parent
        } else {
            var list = pendingChildrenByParent[parentCallID] ?? []
            Self.upsertNestedCall(child, into: &list)
            pendingChildrenByParent[parentCallID] = list
        }
    }

    private func updateChildOutput(
        callID: String,
        parentID: String,
        command: String,
        output: String
    ) -> Bool {
        func applyUpdate(in list: inout [NestedCallRecord]) -> Bool {
            guard let idx = list.firstIndex(where: { $0.callID == callID }) else { return false }
            let existing = list[idx].call
            list[idx].call = PCodePeekToolCall(
                id: existing.id,
                name: existing.name,
                detail: existing.detail.isEmpty ? command : existing.detail,
                failed: existing.failed,
                elapsedSeconds: existing.elapsedSeconds,
                command: command.isEmpty ? existing.command : command,
                output: output,
                isRunning: existing.isRunning,
                startedAt: existing.startedAt,
                isBackgroundJob: existing.isBackgroundJob,
                exitCode: existing.exitCode,
                purpose: existing.purpose
            )
            return true
        }

        if var parent = recordsByID[parentID] {
            if applyUpdate(in: &parent.nestedCalls) {
                recordsByID[parentID] = parent
                return true
            }
        } else if var buffered = pendingChildrenByParent[parentID] {
            if applyUpdate(in: &buffered) {
                pendingChildrenByParent[parentID] = buffered
                return true
            }
        }
        return false
    }

    private func settleRunningChild(callID: String, parentID: String, failed: Bool) -> Bool {
        if var parent = recordsByID[parentID],
           let idx = parent.nestedCalls.firstIndex(where: { $0.callID == callID }),
           parent.nestedCalls[idx].call.isRunning
        {
            parent.nestedCalls[idx].call = Self.settling(parent.nestedCalls[idx].call, failed: failed)
            recordsByID[parentID] = parent
            return true
        }
        return false
    }

    private func settleActiveAgents(
        for turnStatus: PCodePeekTurn.Status,
        now: Date,
        replayingHistory: Bool
    ) -> Bool {
        let targetStatus: PCodeInspectorAgentItem.Status
        let childFailed: Bool
        switch turnStatus {
        case .cancelled:
            targetStatus = .cancelled
            childFailed = false
        case .failed:
            targetStatus = .failed
            childFailed = true
        case .complete, .running:
            targetStatus = .completed
            childFailed = false
        }

        var changed = false
        for (id, var record) in recordsByID {
            var recordChanged = false
            if record.status == .running || record.status == .waiting {
                record.status = targetStatus
                record.pendingQuestion = nil
                record.fallback = nil
                record.activityPhase = ""
                if record.elapsedSeconds == nil, let startedAt = record.startedAt, !replayingHistory {
                    record.elapsedSeconds = max(0, now.timeIntervalSince(startedAt))
                }
                recordChanged = true
            }
            for idx in record.nestedCalls.indices where record.nestedCalls[idx].call.isRunning {
                record.nestedCalls[idx].call = Self.settling(record.nestedCalls[idx].call, failed: childFailed)
                recordChanged = true
            }
            if recordChanged {
                recordsByID[id] = record
                changed = true
            }
        }
        return changed
    }

    private static func upsertNestedCall(_ record: NestedCallRecord, into list: inout [NestedCallRecord]) {
        if let idx = list.firstIndex(where: { $0.callID == record.callID }) {
            list[idx] = record
        } else {
            list.append(record)
        }
    }

    private static func settling(_ call: PCodePeekToolCall, failed: Bool) -> PCodePeekToolCall {
        PCodePeekToolCall(
            id: call.id,
            name: call.name,
            detail: call.detail,
            failed: call.failed || failed,
            elapsedSeconds: call.elapsedSeconds,
            command: call.command,
            output: call.output,
            isRunning: false,
            startedAt: nil,
            isBackgroundJob: call.isBackgroundJob,
            exitCode: call.exitCode,
            purpose: call.purpose
        )
    }

    private func rebuildAgents() {
        // Chronological oldest → newest with active agents at the bottom,
        // matching the main transcript. (The Activity tab re-sorts across agents and commands.)
        let sorted = recordsByID.values.sorted { lhs, rhs in
            let lhsActive = lhs.status == .running || lhs.status == .waiting
            let rhsActive = rhs.status == .running || rhs.status == .waiting
            if lhsActive != rhsActive {
                return !lhsActive && rhsActive
            }
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt < rhs.lastActivityAt
            }
            return lhs.sequence < rhs.sequence
        }
        agents = sorted.map { $0.makeItem() }
    }

    static func isDelegateTool(_ name: String) -> Bool {
        PCodeToolGrouper.isDelegateTool(name)
    }

    struct DelegateArguments: Equatable, Sendable {
        let model: String?
        let workspaceMode: String?
        let planStep: String?
        let taskPrompt: String?
    }

    /// Parses `delegate_task` JSON `arguments` (mirroring `workers.delegate_options` in Python).
    nonisolated static func parseDelegateArguments(_ raw: String) -> DelegateArguments {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return DelegateArguments(model: nil, workspaceMode: nil, planStep: nil, taskPrompt: nil)
        }
        func stringOption(_ key: String) -> String? {
            guard let val = obj[key], !(val is NSNull) else { return nil }
            let str = (val as? String ?? "\(val)").trimmingCharacters(in: .whitespacesAndNewlines)
            return str.isEmpty ? nil : str
        }
        let prompt = stringOption("task") ?? stringOption("prompt")
        return DelegateArguments(
            model: stringOption("model"),
            workspaceMode: stringOption("workspace_mode"),
            planStep: stringOption("plan_step"),
            taskPrompt: prompt
        )
    }

    /// Strips a redundant leading `"worker · "` or `"\(agentType) · "` prefix from a detail string.
    nonisolated static func stripLeadingAgentPrefix(_ text: String, agentType: String = "worker") -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let prefixes = [
            "worker · ",
            "\(agentType) · ",
        ]
        for prefix in prefixes where trimmed.lowercased().hasPrefix(prefix.lowercased()) {
            let remainder = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty {
                return remainder
            }
        }
        return trimmed
    }

    /// Extracts a concise single-line snippet from a user prompt for Turn section headers.
    nonisolated static func firstLineSnippet(_ prompt: String, maxChars: Int = 80) -> String? {
        let lines = prompt.split(whereSeparator: \.isNewline)
        guard let first = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }
        let cleaned = first.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxChars {
            return cleaned
        }
        return String(cleaned.prefix(maxChars - 1)) + "…"
    }

    /// Extracts an explicit worker handle like `w1` or `w2.1` when present in metadata or report text.
    nonisolated static func extractWorkerID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let patterns = [
            #"^\[?(w\d+(?:\.\d+)*)\]?(?:\s*[·:\-\)]|\s|$)"#,
            #"(?i)\bworker(?:_id|\s+id)?\s*[:=#]?\s*(w\d+(?:\.\d+)*)\b"#,
        ]
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            if let match = regex.firstMatch(in: trimmed, options: [], range: range),
               match.numberOfRanges > 1
            {
                let groupRange = match.range(at: 1)
                if groupRange.location != NSNotFound {
                    return ns.substring(with: groupRange)
                }
            }
        }
        return nil
    }
}

// MARK: - Agent Detail (Activity tab)

/// The parts of the Activity tab that are about one sub-agent: its expanded detail (live
/// nested tool calls, Markdown report, nested sub-agents) and the Stop / Message / Answer
/// actions relayed to it.
extension PCodeInspectorActivityView {
    // MARK: - Relay Prompt Formatters

    static func targetLabel(for agent: PCodeInspectorAgentItem) -> String {
        if let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workerID.isEmpty
        {
            return workerID
        }
        let role = agent.role.trimmingCharacters(in: .whitespacesAndNewlines)
        if !role.isEmpty {
            return role
        }
        return agent.id
    }

    static func stopActionPrompt(for agent: PCodeInspectorAgentItem) -> String {
        PCodeComposerInsertion.workerStopPrompt(
            id: agent.workerID ?? "",
            role: agent.role
        )
    }

    static func messageActionPrompt(for agent: PCodeInspectorAgentItem, body: String = "") -> String {
        PCodeComposerInsertion.workerMessagePrompt(
            id: agent.workerID ?? "",
            role: agent.role,
            message: body
        )
    }

    static func answerActionPrompt(for agent: PCodeInspectorAgentItem, body: String = "") -> String {
        PCodeComposerInsertion.workerAnswerPrompt(
            id: agent.workerID ?? "",
            role: agent.role,
            answer: body
        )
    }


    // MARK: - Agent Card

    func agentCard(
        _ agent: PCodeInspectorAgentItem,
        depth: Int = 0,
        position: PCodeActivityRowPosition = .only
    ) -> AnyView {
        let isExpanded = expandedAgentIDs.contains(agent.id)
        let childAgents = depth < 4 ? agentsStore.childAgents(of: agent.id) : []

        return AnyView(
            PCodeActivityCard(
                isSelected: selectedEntryID == PCodeActivityEntry.id(agent: agent.id),
                isNested: depth > 0,
                isExpanded: isExpanded,
                position: position,
                tint: PCodeActivityRowProminence.forAgent(status: agent.status).tint
            ) {
                agentHeaderRow(agent, isExpanded: isExpanded)
            } detail: {
                VStack(alignment: .leading, spacing: 10) {
                    agentMetaLine(agent, childAgentCount: childAgents.count)

                    let cleanTitle = Self.cleanAgentTitle(for: agent)
                    let trimmedPrompt = agent.taskPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedPrompt.isEmpty && trimmedPrompt != cleanTitle {
                        agentPromptDisclosure(agentID: agent.id, prompt: trimmedPrompt)
                    }

                    if !agent.livePlan.isEmpty {
                        agentLivePlanSection(items: agent.livePlan)
                    }

                    if let question = agent.pendingQuestion, !question.isEmpty {
                        pendingQuestionBanner(agent: agent, question: question)
                    }

                    if agent.isActive {
                        activeActionBar(for: agent)
                    }

                    if let error = agent.error, !error.isEmpty {
                        errorBanner(error)
                    }

                    if !agent.nestedCalls.isEmpty {
                        nestedCallsSection(agentID: agent.id, calls: agent.nestedCalls)
                    }

                    if !childAgents.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(childAgents.count == 1 ? "Sub-agent" : "Sub-agents (\(childAgents.count))")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)

                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(childAgents.enumerated()), id: \.element.id) { index, child in
                                    agentCard(
                                        child, depth: depth + 1,
                                        position: PCodeActivityRowPosition(index: index, count: childAgents.count))
                                        .id(PCodeActivityEntry.id(agent: child.id))
                                }
                            }
                            .padding(.leading, 8)
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(Color.primary.opacity(isDark ? 0.16 : 0.12))
                                    .frame(width: 2)
                            }
                        }
                    }

                    if !agent.reportMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        reportSection(agent: agent)
                    } else if agent.isActive {
                        let hasLiveStream = !agent.liveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !agent.liveThinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        if hasLiveStream {
                            agentLiveStreamBox(liveText: agent.liveText, liveThinking: agent.liveThinking)
                        } else if agent.nestedCalls.isEmpty && childAgents.isEmpty && agent.livePlan.isEmpty {
                            Text("Waiting for agent activity…")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .padding(.vertical, 2)
                        }
                    }
                }
                .padding(10)
            }
        )
    }

    static func cleanAgentTitle(for agent: PCodeInspectorAgentItem) -> String {
        let stripped = PCodeInspectorAgentsStore.stripLeadingAgentPrefix(agent.role, agentType: agent.agentType)
        return stripped.isEmpty ? "Sub-agent" : stripped
    }

    static func shortModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let colon = trimmed.firstIndex(of: ":") {
            let after = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return trimmed
    }

    static func agentSubtitle(for agent: PCodeInspectorAgentItem) -> String? {
        var tokens: [String] = []
        let agentType = agent.agentType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !agentType.isEmpty && agentType.lowercased() != "worker" {
            tokens.append(agentType)
        }
        if let model = agent.model, !model.isEmpty {
            let short = shortModelName(model)
            if !short.isEmpty { tokens.append(short) }
        }
        if let mode = agent.workspaceMode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !mode.isEmpty, mode.lowercased() != "auto" {
            tokens.append(mode)
        }
        if agent.status == .waiting {
            tokens.append("? asks parent")
        } else if agent.isActive {
            let phase = agent.activityPhase.trimmingCharacters(in: .whitespacesAndNewlines)
            if !phase.isEmpty {
                tokens.append(phase)
            } else if !agent.nestedCalls.isEmpty {
                let count = agent.nestedCalls.count
                tokens.append("\(count) \(count == 1 ? "tool" : "tools")")
            }
        } else {
            if !agent.nestedCalls.isEmpty {
                let count = agent.nestedCalls.count
                tokens.append("\(count) \(count == 1 ? "tool" : "tools")")
            }
            if let review = agent.review?.trimmingCharacters(in: .whitespacesAndNewlines), !review.isEmpty {
                tokens.append(review)
            }
        }
        let title = cleanAgentTitle(for: agent)
        let distinct = tokens.filter { $0.caseInsensitiveCompare(title) != .orderedSame }
        return distinct.isEmpty ? nil : distinct.joined(separator: " · ")
    }

    func agentHeaderRow(_ agent: PCodeInspectorAgentItem, isExpanded: Bool) -> some View {
        let title = Self.cleanAgentTitle(for: agent)
        let subtitle = Self.agentSubtitle(for: agent)
        return PCodeActivityRowHeader(
            title: title,
            subtitle: subtitle,
            titleIsCode: false,
            kindSystemImage: "person.2",
            kindLabel: "Sub-agent",
            statusLabel: Self.statusLabel(for: agent.status),
            isExpanded: isExpanded,
            prominence: PCodeActivityRowProminence.forAgent(status: agent.status),
            status: { statusIndicator(for: agent.status) },
            trailing: {
                if let workerID = agent.workerID, !workerID.isEmpty {
                    PCodeActivityChip(text: workerID)
                }
                elapsedLabel(for: agent)
            },
            action: {
                withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                    selectedEntryID = PCodeActivityEntry.id(agent: agent.id)
                    if state.focusedAgentID != agent.id {
                        state.focusedAgentID = agent.id
                    }
                    if expandedAgentIDs.contains(agent.id) {
                        expandedAgentIDs.remove(agent.id)
                    } else {
                        expandedAgentIDs.insert(agent.id)
                    }
                }
            }
        )
        .contextMenu {
            Button("Show in Transcript") {
                actions.revealInTranscript(agent.id)
            }
        }
    }

    func agentPromptDisclosure(agentID: String, prompt: String) -> some View {
        let isOpen = expandedPromptAgentIDs.contains(agentID)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                    if isOpen {
                        expandedPromptAgentIDs.remove(agentID)
                    } else {
                        expandedPromptAgentIDs.insert(agentID)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text("Prompt")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                Text(prompt)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(isDark ? 0.04 : 0.025))
                    )
            }
        }
    }

    func agentLivePlanSection(items: [PCodePlanItem]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Plan (\(PCodePlanProgress.countLabel(items)))")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2.5) {
                ForEach(Array(PCodePlanProgress.rows(items).enumerated()), id: \.offset) { _, entry in
                    let item = entry.item
                    let status = PCodePlanProgress.Status(item.status)
                    HStack(alignment: .top, spacing: 5) {
                        Text(PCodePlanProgress.glyph(item.status))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(status == .completed ? .green : (status == .inProgress ? Color.accentColor : .secondary))
                            .frame(width: 12, alignment: .center)
                        Text(PCodePlanProgress.title(item))
                            .font(.system(size: 11))
                            .foregroundStyle(status.isSettled ? .secondary : .primary)
                            .strikethrough(status == .cancelled)
                            .lineLimit(2)
                    }
                    .padding(.leading, CGFloat(min(entry.depth, 3)) * 10)
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.04 : 0.025))
            )
        }
    }

    func agentLiveStreamBox(liveText: String, liveThinking: String) -> some View {
        let trimmedText = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedThinking = liveThinking.trimmingCharacters(in: .whitespacesAndNewlines)
        let showingText = !trimmedText.isEmpty
        let raw = showingText ? trimmedText : trimmedThinking
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.count > 10 ? lines.suffix(10).joined(separator: "\n") : raw
        return VStack(alignment: .leading, spacing: 4) {
            Text(showingText ? "Live output" : "Thinking")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(tail)
                .font(.system(size: 11))
                .italic(!showingText)
                .foregroundStyle(showingText ? .primary : .secondary)
                .lineLimit(10)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.04 : 0.025))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.primary.opacity(isDark ? 0.09 : 0.07), lineWidth: 1)
        )
    }

    /// Status in words and what the agent has done so far, at the top of its detail.
    func agentMetaLine(_ agent: PCodeInspectorAgentItem, childAgentCount: Int) -> some View {
        HStack(spacing: 8) {
            statusBadgeText(for: agent.status)

            if childAgentCount > 0 {
                Label("\(childAgentCount)", systemImage: "person.2")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(childAgentCount) sub-agents")
            }

            if !agent.nestedCalls.isEmpty {
                Label("\(agent.nestedCalls.count)", systemImage: "wrench.and.screwdriver")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("\(agent.nestedCalls.count) tool calls")
            }

            if let tokens = agent.tokens, tokens > 0 {
                Text(Self.formatTokenCount(tokens))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            if let branch = agent.branch, !branch.isEmpty {
                Text(branch)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            Button {
                actions.revealInTranscript(agent.id)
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

    static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM tok", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fk tok", Double(count) / 1_000.0)
        }
        return "\(count) tok"
    }

    static func statusLabel(for status: PCodeInspectorAgentItem.Status) -> String {
        switch status {
        case .running: return "Running"
        case .waiting: return "Waiting"
        case .completed: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    @ViewBuilder
    func statusIndicator(for status: PCodeInspectorAgentItem.Status) -> some View {
        switch status {
        case .running:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        case .waiting:
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.orange)
                .frame(width: 14, height: 14)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.green)
                .frame(width: 14, height: 14)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.red)
                .frame(width: 14, height: 14)
        case .cancelled:
            Image(systemName: "slash.circle")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: 14)
        }
    }

    func statusBadgeText(for status: PCodeInspectorAgentItem.Status) -> some View {
        let color: Color
        switch status {
        case .running: color = .accentColor
        case .waiting: color = .orange
        case .completed: color = .green
        case .failed: color = .red
        case .cancelled: color = .secondary
        }
        return Text(Self.statusLabel(for: status))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
    }

    @ViewBuilder
    func elapsedLabel(for agent: PCodeInspectorAgentItem) -> some View {
        if agent.isActive, let startedAt = agent.startedAt {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                Text(PCodePeekToolCall.formatDuration(max(0, context.date.timeIntervalSince(startedAt))))
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 30, alignment: .trailing)
            }
        } else if let elapsed = agent.elapsedSeconds, elapsed >= 0.05 {
            Text(PCodePeekToolCall.formatDuration(elapsed))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(minWidth: 30, alignment: .trailing)
        }
    }

    // MARK: - Pending Question & Active Controls

    func pendingQuestionBanner(agent: PCodeInspectorAgentItem, question: String) -> some View {
        let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canSteerDirectly = !workerID.isEmpty && !workerID.contains(".") && actions.manageWorker != nil

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text("Question from \(Self.targetLabel(for: agent))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                Spacer(minLength: 4)
                if !canSteerDirectly {
                    Button("Answer") {
                        let draft = draftMessages[agent.id] ?? ""
                        actions.prefillWorkerAction(Self.answerActionPrompt(for: agent, body: draft))
                        draftMessages[agent.id] = ""
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }

            Text(question)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            if let fallback = agent.fallback, !fallback.isEmpty {
                Text("If unanswered: \(fallback)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.orange.opacity(isDark ? 0.16 : 0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    func activeActionBar(for agent: PCodeInspectorAgentItem) -> some View {
        let isWaiting = agent.status == .waiting || (agent.pendingQuestion?.isEmpty == false)
        let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Nested workers (`w1.1`) live in child hubs and are not directly addressable on the top-level hub.
        let canSteerDirectly = !workerID.isEmpty && !workerID.contains(".") && actions.manageWorker != nil
        let isBusy = inFlightWorkerAgentIDs.contains(agent.id)
        let draftBinding = Binding<String>(
            get: { draftMessages[agent.id] ?? "" },
            set: { draftMessages[agent.id] = $0 }
        )
        let hasDraft = !(draftMessages[agent.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(
                    isWaiting ? "Answer \(Self.targetLabel(for: agent))…" : "Message \(Self.targetLabel(for: agent))…",
                    text: draftBinding
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
                .disabled(isBusy)
                .onSubmit {
                    guard !isBusy else { return }
                    if canSteerDirectly {
                        sendDirectWorkerAction(
                            for: agent,
                            workerID: workerID,
                            action: isWaiting ? "answer" : "message"
                        )
                    } else {
                        submitWorkerPromptViaParent(for: agent, isAnswer: isWaiting)
                    }
                }

                if canSteerDirectly {
                    Button {
                        sendDirectWorkerAction(
                            for: agent,
                            workerID: workerID,
                            action: isWaiting ? "answer" : "message"
                        )
                    } label: {
                        Label(isWaiting ? "Answer" : "Send", systemImage: "paperplane.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy || !hasDraft)
                    .help(
                        isWaiting
                            ? "Answer \(workerID) directly"
                            : "Send directly to \(workerID) before its next step"
                    )

                    Button {
                        submitWorkerPromptViaParent(for: agent, isAnswer: isWaiting)
                    } label: {
                        Label("Via Parent", systemImage: "arrow.turn.up.left")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Prefill in main composer so the parent agent relays it")
                } else {
                    Button {
                        submitWorkerPromptViaParent(for: agent, isAnswer: isWaiting)
                    } label: {
                        Label(isWaiting ? "Answer" : "Message", systemImage: "paperplane")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(isWaiting ? "Prefill answer in composer" : "Prefill message in composer")
                }

                Button(role: .destructive) {
                    if canSteerDirectly {
                        sendDirectWorkerAction(for: agent, workerID: workerID, action: "stop")
                    } else {
                        actions.prefillWorkerAction(Self.stopActionPrompt(for: agent))
                    }
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .controlSize(.small)
                .disabled(isBusy)
                .help(canSteerDirectly ? "Stop \(workerID) directly" : "Prefill stop command in composer")
            }

            if let feedback = workerFeedbackByAgentID[agent.id] {
                HStack(spacing: 4) {
                    Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                    Text(feedback.text)
                        .font(.system(size: 10.5))
                        .lineLimit(2)
                }
                .foregroundStyle(feedback.isError ? Color.red : Color.green)
            }
        }
    }

    func sendDirectWorkerAction(
        for agent: PCodeInspectorAgentItem,
        workerID: String,
        action: String
    ) {
        guard !inFlightWorkerAgentIDs.contains(agent.id) else { return }
        guard let manageWorker = actions.manageWorker else {
            submitWorkerPromptViaParent(for: agent, isAnswer: action == "answer")
            return
        }
        let body = action == "stop" ? "" : (draftMessages[agent.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if action != "stop" && body.isEmpty {
            return
        }
        inFlightWorkerAgentIDs.insert(agent.id)
        workerFeedbackByAgentID.removeValue(forKey: agent.id)
        let feedbackToken = UUID()
        manageWorker(action, workerID, body) { result in
            inFlightWorkerAgentIDs.remove(agent.id)
            switch result {
            case .success(let message):
                if action != "stop" {
                    let currentDraft = (draftMessages[agent.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if currentDraft == body {
                        draftMessages[agent.id] = ""
                    }
                }
                workerFeedbackByAgentID[agent.id] = (token: feedbackToken, text: message, isError: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    if workerFeedbackByAgentID[agent.id]?.token == feedbackToken {
                        workerFeedbackByAgentID.removeValue(forKey: agent.id)
                    }
                }
            case .failure(let error):
                workerFeedbackByAgentID[agent.id] = (token: feedbackToken, text: error.localizedDescription, isError: true)
            }
        }
    }

    func submitWorkerPromptViaParent(for agent: PCodeInspectorAgentItem, isAnswer: Bool) {
        let body = draftMessages[agent.id] ?? ""
        let prompt = isAnswer
            ? Self.answerActionPrompt(for: agent, body: body)
            : Self.messageActionPrompt(for: agent, body: body)
        actions.prefillWorkerAction(prompt)
        draftMessages[agent.id] = ""
    }

    func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .padding(.top, 1)
            Text(error)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.red.opacity(isDark ? 0.16 : 0.08))
        )
    }

    // MARK: - Nested Tool Calls

    func nestedCallsSection(agentID: String, calls: [PCodePeekToolCall]) -> some View {
        let settledCalls = calls.filter { !$0.isRunning }
        let runningCalls = calls.filter(\.isRunning)
        let shouldFoldSettled = settledCalls.count >= 2
        let isSettledExpanded = !shouldFoldSettled || expandedToolListAgentIDs.contains(agentID)
        let failedCount = settledCalls.filter(\.failed).count

        return VStack(alignment: .leading, spacing: 4) {
            if shouldFoldSettled {
                Button {
                    withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                        if expandedToolListAgentIDs.contains(agentID) {
                            expandedToolListAgentIDs.remove(agentID)
                        } else {
                            expandedToolListAgentIDs.insert(agentID)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isSettledExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)

                        Text("\(settledCalls.count) tool calls")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.primary)

                        let breakdown = Self.toolCallBreakdown(settledCalls)
                        if !breakdown.isEmpty {
                            Text("· \(breakdown)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer(minLength: 4)

                        if failedCount > 0 {
                            Text("\(failedCount) failed")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(isDark ? 0.06 : 0.04))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Text("Tool Calls (\(calls.count))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            if isSettledExpanded && !settledCalls.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(settledCalls) { call in
                        nestedCallRow(agentID: agentID, call: call)
                    }
                }
                .padding(.leading, shouldFoldSettled ? 8 : 0)
            }

            if !runningCalls.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(runningCalls) { call in
                        nestedCallRow(agentID: agentID, call: call)
                    }
                }
            }
        }
    }

    func nestedCallRow(agentID: String, call: PCodePeekToolCall) -> some View {
        let key = "\(agentID)::\(call.id)"
        let trimmedOutput = call.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = call.command.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetails = !trimmedOutput.isEmpty || !trimmedCommand.isEmpty
        let isExpanded = expandedNestedCallKeys.contains(key)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetails else { return }
                withAnimation(PCodeMotion.disclosure(reduceMotion: reduceMotion)) {
                    if expandedNestedCallKeys.contains(key) {
                        expandedNestedCallKeys.remove(key)
                    } else {
                        expandedNestedCallKeys.insert(key)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    nestedCallIcon(for: call)

                    Text(call.displayName)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if !call.summaryText.isEmpty {
                        Text(call.summaryText)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 4)

                    if let elapsed = call.formattedElapsed {
                        Text(elapsed)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }

                    if hasDetails {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded && hasDetails {
                VStack(alignment: .leading, spacing: 4) {
                    if !trimmedCommand.isEmpty {
                        Text("$ \(trimmedCommand)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(4)
                    }
                    if !trimmedOutput.isEmpty {
                        Text(Self.truncatedCallOutput(trimmedOutput))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.85))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(isDark ? 0.04 : 0.025))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.05 : 0.035))
        )
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    static func toolCallBreakdown(_ calls: [PCodePeekToolCall]) -> String {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for call in calls {
            let label = call.spokenDisplayName
            if counts[label] == nil {
                order.append(label)
            }
            counts[label, default: 0] += 1
        }
        let sorted = order.sorted { (counts[$0] ?? 0) > (counts[$1] ?? 0) }
        return sorted.prefix(3).map { "\($0) ×\(counts[$0] ?? 0)" }.joined(separator: " · ")
    }

    static func truncatedCallOutput(_ text: String, maxLines: Int = 18, maxChars: Int = 1200) -> String {
        var result = text
        let lines = result.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > maxLines {
            let extra = lines.count - maxLines
            result = lines.prefix(maxLines).joined(separator: "\n") + "\n… (\(extra) more line\(extra == 1 ? "" : "s"))"
        }
        if result.count > maxChars {
            result = String(result.prefix(maxChars)) + "…"
        }
        return result
    }

    @ViewBuilder
    func nestedCallIcon(for call: PCodePeekToolCall) -> some View {
        if call.isRunning {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
        } else if call.failed {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.red)
                .frame(width: 12, height: 12)
        } else if call.exitedNonZero {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.orange)
                .frame(width: 12, height: 12)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(.green.opacity(0.85))
                .frame(width: 12, height: 12)
        }
    }

    // MARK: - Markdown Report

    func reportSection(agent: PCodeInspectorAgentItem) -> some View {
        let isCopied = copiedReportID == agent.id
        let spill = PCodeAgentReportResolver.parseSpill(agent.reportMarkdown)
        let loadedSpill = spill.flatMap { resolvedSpilledReports[$0.handle] }
        let spillUnavailable = spill.map { failedSpillHandles.contains($0.handle) } ?? false
        let fullMarkdown: String = {
            if let loadedSpill {
                return loadedSpill
            }
            if let spill {
                return spill.previewBody
            }
            return PCodeAgentReportResolver.stripWorkerHeader(agent.reportMarkdown)
        }()

        let currentLimit = reportLineLimits[agent.id] ?? PCodeAgentReportResolver.initialLineLimit
        let slice = PCodeAgentReportResolver.sliceLines(fullMarkdown, lineLimit: currentLimit)
        let canCollapse = currentLimit == 0 || (currentLimit > PCodeAgentReportResolver.initialLineLimit && slice.totalLines > PCodeAgentReportResolver.initialLineLimit + PCodeAgentReportResolver.lineLimitTolerance)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Report")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let spill, loadedSpill == nil {
                    Text(spillUnavailable ? "Preview only" : "Loading full report…")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else if slice.totalLines > PCodeAgentReportResolver.initialLineLimit + PCodeAgentReportResolver.lineLimitTolerance {
                    Text("\(slice.totalLines) lines")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button {
                    actions.copyToClipboard(fullMarkdown)
                    copiedReportID = agent.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if copiedReportID == agent.id {
                            copiedReportID = nil
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10))
                        Text(isCopied ? "Copied" : "Copy")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(isCopied ? .green : .secondary)
                }
                .buttonStyle(.borderless)
                .help("Copy full Markdown report")
            }

            VStack(alignment: .leading, spacing: 0) {
                PCodeInspectorMarkdownView(
                    markdown: slice.text,
                    isDark: isDark,
                    onOpenFileLink: { path, startLine, endLine in
                        actions.openSource(path, startLine, endLine)
                    }
                )
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if slice.isTruncated || canCollapse {
                    Divider()
                        .opacity(0.4)
                    HStack(spacing: 10) {
                        if slice.isTruncated {
                            let step = min(PCodeAgentReportResolver.pageSize, slice.remainingLines)
                            Button {
                                reportLineLimits[agent.id] = slice.shownLines + PCodeAgentReportResolver.pageSize
                            } label: {
                                Text(
                                    step == slice.remainingLines
                                        ? "Show \(slice.remainingLines) more \(slice.remainingLines == 1 ? "line" : "lines")"
                                        : "Show \(step) more lines (\(slice.remainingLines) remaining)"
                                )
                                .font(.system(size: 10.5, weight: .medium))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(Color.accentColor)

                            if slice.remainingLines > PCodeAgentReportResolver.pageSize {
                                Button("Show all") {
                                    reportLineLimits[agent.id] = 0
                                }
                                .font(.system(size: 10.5))
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 4)

                        if canCollapse {
                            Button("Show less") {
                                reportLineLimits.removeValue(forKey: agent.id)
                            }
                            .font(.system(size: 10.5))
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(isDark ? 0.03 : 0.02))
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(isDark ? 0.04 : 0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(isDark ? 0.1 : 0.08), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .task(id: spill?.handle) {
            guard let handle = spill?.handle,
                  resolvedSpilledReports[handle] == nil,
                  !failedSpillHandles.contains(handle)
            else { return }
            let loaded = await Task.detached(priority: .userInitiated) {
                PCodeAgentReportResolver.loadSpilledReportWithMetadata(handle: handle)
            }.value
            if let loaded {
                resolvedSpilledReports[handle] = loaded.body
                if let metadata = loaded.metadata {
                    agentsStore.applySpilledMetadata(callID: agent.id, metadata: metadata)
                }
            } else {
                failedSpillHandles.insert(handle)
            }
        }
    }
}

// MARK: - Lightweight Markdown Report Renderer

private struct PCodeInspectorMarkdownView: View {
    let markdown: String
    let isDark: Bool
    var onOpenFileLink: ((_ path: String, _ startLine: Int?, _ endLine: Int?) -> Void)? = nil

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case code(id: Int, language: String?, text: String)
        case bullet(id: Int, text: String)
        case quote(id: Int, text: String)
        case paragraph(id: Int, text: String)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .code(let id, _, _),
                 .bullet(let id, _),
                 .quote(let id, _),
                 .paragraph(let id, _):
                return id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(parseBlocks(markdown)) { block in
                switch block {
                case .heading(_, let level, let text):
                    inlineMarkdownText(text)
                        .font(.system(size: level <= 2 ? 13 : 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.top, 2)
                case .code(_, let language, let code):
                    VStack(alignment: .leading, spacing: 3) {
                        if let language, !language.isEmpty {
                            Text(language)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(isDark ? 0.08 : 0.045))
                    )
                case .bullet(_, let text):
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        inlineMarkdownText(text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.primary)
                    }
                case .quote(_, let text):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 2)
                        inlineMarkdownText(text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                case .paragraph(_, let text):
                    inlineMarkdownText(text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                }
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard PCodeTranscriptMarkdown.isAllowedLinkURL(url) else {
                return .discarded
            }
            if url.scheme?.lowercased() == "file" {
                if let onOpenFileLink,
                   let target = PCodeExternalEditor.inspectorFileTarget(for: url),
                   PCodeExternalEditor.canOpenInInspectorFiles(atPath: target.path)
                {
                    onOpenFileLink(target.path, target.startLine, target.endLine)
                    return .handled
                }
                if !PCodeExternalEditor.open(fileURL: url) {
                    NSSound.beep()
                }
                return .handled
            }
            return .systemAction
        })
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        if var attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in attributed.runs {
                if let url = run.link, !PCodeTranscriptMarkdown.isAllowedLinkURL(url) {
                    attributed[run.range].link = nil
                }
            }
            return Text(attributed)
        }
        return Text(raw)
    }

    private func parseBlocks(_ source: String) -> [Block] {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [Block] = []
        var nextID = 0
        var idx = 0
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            paragraphBuffer.removeAll()
            guard !joined.isEmpty else { return }
            blocks.append(.paragraph(id: nextID, text: joined))
            nextID += 1
        }

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushParagraph()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                idx += 1
                var codeLines: [String] = []
                while idx < lines.count && !lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[idx])
                    idx += 1
                }
                if idx < lines.count { idx += 1 }
                blocks.append(.code(id: nextID, language: language.isEmpty ? nil : language, text: codeLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                idx += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix { $0 == "#" }
                let rest = trimmed.dropFirst(hashes.count)
                if hashes.count <= 6 && rest.first == " " {
                    flushParagraph()
                    blocks.append(.heading(
                        id: nextID,
                        level: hashes.count,
                        text: rest.trimmingCharacters(in: .whitespaces)
                    ))
                    nextID += 1
                    idx += 1
                    continue
                }
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                blocks.append(.bullet(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
                idx += 1
                continue
            }

            if trimmed.hasPrefix("> ") {
                flushParagraph()
                blocks.append(.quote(id: nextID, text: String(trimmed.dropFirst(2))))
                nextID += 1
                idx += 1
                continue
            }

            paragraphBuffer.append(line)
            idx += 1
        }

        flushParagraph()
        return blocks
    }
}

/// Cleans model-facing report wrappers (`[Tool output too large ...]` / YAML frontmatter / `[worker wN]`),
/// loads full spilled reports from `~/.local/state/pcode/tool-results`, and slices long reports.
enum PCodeAgentReportResolver {
    struct FrontmatterMetadata: Equatable, Sendable {
        let workerID: String?
        let workspaceMode: String?
        let branch: String?
        let model: String?
    }

    struct ParsedSpill: Equatable {
        let handle: String
        let previewBody: String
    }

    struct VisibleSlice: Equatable {
        let text: String
        let totalLines: Int
        let shownLines: Int

        var remainingLines: Int { max(0, totalLines - shownLines) }
        var isTruncated: Bool { remainingLines > 0 }
    }

    static let initialLineLimit = 40
    static let lineLimitTolerance = 10
    static let pageSize = 120

    static var defaultToolResultsDirectory: URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_STATE_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("pcode", isDirectory: true)
                .appendingPathComponent("tool-results", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("pcode", isDirectory: true)
            .appendingPathComponent("tool-results", isDirectory: true)
    }

    static func parseSpill(_ raw: String) -> ParsedSpill? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[Tool output too large (") else { return nil }
        let header: String
        let remainder: String
        if let firstNewline = trimmed.firstIndex(of: "\n") {
            header = String(trimmed[..<firstNewline])
            remainder = String(trimmed[trimmed.index(after: firstNewline)...])
        } else {
            header = trimmed
            remainder = ""
        }
        guard header.hasSuffix("]"), let handle = extractHandle(from: header) else { return nil }
        return ParsedSpill(handle: handle, previewBody: stripWorkerHeader(remainder))
    }

    static func stripWorkerHeader(_ raw: String) -> String {
        let trimmedLeading = raw.drop(while: \.isNewline)
        let text = String(trimmedLeading)
        if let stripped = stripFrontmatter(text) {
            return stripped
        }
        guard text.hasPrefix("[worker ") else { return raw }
        let pattern = #"^\[worker\s+w\d+(?:\.\d+)*\]\r?\n?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return raw }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return raw }
        return ns.substring(from: match.range.upperBound)
    }

    private static let frontmatterKeyRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9_-]+:(?:\s|$)"#)

    /// Strips a leading worker YAML frontmatter block (`---\nworker_id: ...\n---\n\n`) and returns
    /// the Markdown body, or `nil` if the text does not start with valid worker frontmatter.
    private static func stripFrontmatter(_ text: String) -> String? {
        guard text.hasPrefix("---\n") || text.hasPrefix("---\r\n") else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count >= 3 else { return nil }
        var closingIndex: Int?
        for idx in 1..<lines.count {
            if lines[idx] == "---" {
                closingIndex = idx
                break
            }
        }
        guard let end = closingIndex, end > 1 else { return nil }
        guard let keyRegex = frontmatterKeyRegex else { return nil }
        var hasWorkerID = false
        for idx in 1..<end {
            let line = String(lines[idx])
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            guard keyRegex.firstMatch(in: line, options: [], range: range) != nil else {
                return nil
            }
            if line.hasPrefix("worker_id:") {
                hasWorkerID = true
            }
        }
        guard hasWorkerID else { return nil }
        var bodyStart = end + 1
        while bodyStart < lines.count && lines[bodyStart].isEmpty {
            bodyStart += 1
        }
        if bodyStart >= lines.count {
            return ""
        }
        return lines[bodyStart...].joined(separator: "\n")
    }

    static let maxSpillBytes = 4 * 1024 * 1024

    private static let safeSegmentRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9._-]+$"#)

    private static func isSafeSegment(_ segment: Substring) -> Bool {
        guard !segment.isEmpty, segment != ".", segment != ".." else { return false }
        guard let regex = safeSegmentRegex else { return false }
        let str = String(segment)
        let ns = str as NSString
        return regex.firstMatch(in: str, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func isOwnedNonSymlinkDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid()
    }

    /// Extracts `worker_id`, `workspace_mode`, `branch`, and `model` from a leading YAML frontmatter
    /// block (`---\n...\n---`), including when preceded by a `[Tool output too large ...]` header line.
    static func parseFrontmatterMetadata(_ raw: String) -> FrontmatterMetadata? {
        var text = String(raw.drop(while: \.isNewline))
        if text.hasPrefix("[Tool output too large ("), let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...].drop(while: \.isNewline))
        }
        guard text.hasPrefix("---\n") || text.hasPrefix("---\r\n") else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count >= 3 else { return nil }
        var closingIndex: Int?
        for idx in 1..<lines.count {
            if lines[idx] == "---" {
                closingIndex = idx
                break
            }
        }
        guard let end = closingIndex, end > 1, let keyRegex = frontmatterKeyRegex else { return nil }
        var fields: [String: String] = [:]
        for idx in 1..<end {
            let line = String(lines[idx])
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            guard keyRegex.firstMatch(in: line, options: [], range: range) != nil,
                  let colon = line.firstIndex(of: ":")
            else { return nil }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if (value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2)
                || (value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2)
            {
                value = String(value.dropFirst().dropLast())
            }
            if !value.isEmpty {
                fields[key] = value
            }
        }
        let workerID = fields["worker_id"]
        let workspaceMode = fields["workspace_mode"]
        let branch = fields["branch"]
        let model = fields["model"]
        guard workerID != nil || workspaceMode != nil || branch != nil || model != nil else { return nil }
        return FrontmatterMetadata(
            workerID: workerID,
            workspaceMode: workspaceMode,
            branch: branch,
            model: model
        )
    }

    static func loadSpilledReport(
        handle: String,
        baseDirectory: URL = defaultToolResultsDirectory
    ) -> String? {
        loadSpilledReportWithMetadata(handle: handle, baseDirectory: baseDirectory)?.body
    }

    static func loadSpilledReportWithMetadata(
        handle: String,
        baseDirectory: URL = defaultToolResultsDirectory
    ) -> (body: String, metadata: FrontmatterMetadata?)? {
        guard let raw = loadRawSpilledText(handle: handle, baseDirectory: baseDirectory) else {
            return nil
        }
        let metadata = parseFrontmatterMetadata(raw)
        return (body: stripWorkerHeader(raw), metadata: metadata)
    }

    /// Loads raw spilled tool output text from `baseDirectory` (strictly validated against symlinks,
    /// foreign ownership, and `maxSpillBytes`), without stripping worker headers.
    static func loadRawSpilledText(
        handle: String,
        baseDirectory: URL = defaultToolResultsDirectory
    ) -> String? {
        let cleanedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedHandle.isEmpty,
              !cleanedHandle.hasPrefix("/"),
              !cleanedHandle.contains("\\")
        else { return nil }

        let components = cleanedHandle.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy(isSafeSegment) else { return nil }

        let basePath = baseDirectory.standardizedFileURL.path
        guard isOwnedNonSymlinkDirectory(basePath) else { return nil }

        // Verify every intermediate directory segment is a non-symlink directory owned by us.
        var current = URL(fileURLWithPath: basePath, isDirectory: true)
        if components.count > 1 {
            for dirSegment in components.dropLast() {
                current.appendPathComponent(String(dirSegment), isDirectory: true)
                guard isOwnedNonSymlinkDirectory(current.path) else { return nil }
            }
        }

        let leaf = String(components.last!)
        let candidatePaths = [
            current.appendingPathComponent(leaf, isDirectory: false).path,
            current.appendingPathComponent(leaf + ".content", isDirectory: false).path,
        ]

        for filePath in candidatePaths {
            let fd = Darwin.open(filePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }

            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == getuid()
            else { continue }

            let fileSize = Int(st.st_size)
            guard fileSize >= 0, fileSize <= maxSpillBytes else { continue }

            var data = Data()
            data.reserveCapacity(min(fileSize, maxSpillBytes))
            var buffer = [UInt8](repeating: 0, count: 16_384)
            var readFailed = false
            while data.count <= maxSpillBytes {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    if data.count + n > maxSpillBytes {
                        readFailed = true
                        break
                    }
                    data.append(contentsOf: buffer.prefix(n))
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    readFailed = true
                    break
                }
            }
            guard !readFailed, let text = String(data: data, encoding: .utf8) else { continue }
            return text
        }
        return nil
    }

    static func sliceLines(_ markdown: String, lineLimit: Int) -> VisibleSlice {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        let total = lines.count
        if lineLimit <= 0 || total <= lineLimit + lineLimitTolerance {
            return VisibleSlice(text: markdown, totalLines: total, shownLines: total)
        }
        let clipped = lines.prefix(lineLimit).joined(separator: "\n")
        return VisibleSlice(text: clipped, totalLines: total, shownLines: lineLimit)
    }

    private static func extractHandle(from header: String) -> String? {
        let pattern = #"stored to handle '([^']+)'"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = header as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: header, options: [], range: range),
              match.numberOfRanges > 1
        else { return nil }
        let capture = match.range(at: 1)
        guard capture.location != NSNotFound else { return nil }
        let handle = ns.substring(with: capture).trimmingCharacters(in: .whitespacesAndNewlines)
        return handle.isEmpty ? nil : handle
    }
}
