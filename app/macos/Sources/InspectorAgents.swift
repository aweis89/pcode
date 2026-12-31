import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

// MARK: - Agents Store

/// Per-session live store aggregating delegated sub-agents and their nested tool calls
/// from `HostEvent` streams.
@MainActor
final class InspectorAgentsStore: ObservableObject {
    @Published private(set) var agents: [InspectorAgentItem] = []
    let overview = AgentOverviewState()

    /// Number of active (`.running` or `.waiting`) sub-agents, used for the Inspector tab badge.
    var activeCount: Int {
        agents.reduce(0) { $0 + ($1.isActive ? 1 : 0) }
    }

    private struct NestedCallRecord {
        let callID: String
        var call: PeekToolCall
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
        var livePlan: [PlanItem]
        var hasLiveOutput: Bool
        var status: InspectorAgentItem.Status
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

        func makeItem() -> InspectorAgentItem {
            InspectorAgentItem(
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
                hasLiveOutput: hasLiveOutput,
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
    private var runsByWorker: [String: [InspectorAgentItem]] = [:]

    // manage_worker names a worker, not a delegation. Resolve it against the runs
    // already started at the time, even if only a later report reveals the worker ID.
    private struct Exchange {
        var id: String
        let agentID: String?
        let workerID: String?
        let sequence: Int
        let author: String
        let text: String
    }
    private var exchanges: [Exchange] = []
    private var exchangeIDs: Set<String> = []
    private var exchangesByAgent: [String: [AgentMessage]] = [:]
    private var openQuestions: [String: String] = [:]
    private var pendingChildrenByParent: [String: [NestedCallRecord]] = [:]
    private var childParentByCallID: [String: String] = [:]
    private var nestedIntIDByCallID: [String: Int] = [:]
    private var nextNestedIntID: Int = 1
    private var syntheticAgentCounter: Int = 0
    private var sequence: Int = 0
    /// The main turn the session is on (1-based, 0 before the first). `agents` holds every
    /// turn's workers; this tells the current turn's apart (`ActiveAgents`).
    private(set) var currentTurnIndex: Int = 0
    /// The latest turn something other than finished background work started (`AgentsPanelState`).
    private(set) var readerTurnIndex = 0
    private var currentTurnID: String?
    private var currentTurnTitle: String?

    /// Each agent's own events as a top-level stream (`AgentStreamLog`), keyed by its
    /// call id, and every addition to one as it happens. A detail's transcript replays
    /// the log and then follows the subject, so streaming never republishes `agents`.
    private var streamLogs: [String: AgentStreamLog] = [:]
    private let streamSubject = PassthroughSubject<(agentID: String, update: TranscriptFeedUpdate), Never>()

    /// Orders this store's records among the session's other activity (the pane hands its
    /// agents and commands stores one sequencer between them).
    private let sequencer: ActivitySequencer

    init(sequencer: ActivitySequencer = ActivitySequencer()) {
        self.sequencer = sequencer
    }

    // MARK: - Queries

    func agent(for id: String) -> InspectorAgentItem? {
        recordsByID[id]?.makeItem()
    }

    /// The store already resolved numeric worker aliases and nested worker namespaces at send time.
    func agentForExchange(_ messageID: String) -> InspectorAgentItem? {
        guard messageID.hasPrefix("tool:"),
              let run = exchangesByAgent.first(where: { $0.value.contains { $0.id == messageID } }) else { return nil }
        return agent(for: run.key)
    }

    func conversationAgents(for agent: InspectorAgentItem) -> [InspectorAgentItem] {
        guard let current = recordsByID[agent.id] else { return [] }
        if let workerID = current.workerID, let runs = runsByWorker[workerID] { return runs }
        return [current.makeItem()]
    }

    func currentConversationAgent(_ id: String) -> InspectorAgentItem? {
        agent(for: id).flatMap { conversationAgents(for: $0).last }
    }

    // WorkerHub accepts a bare number relative to the issuing worker's namespace.
    private func resolveWorkerID(_ id: String, parent: String) -> String? {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        guard key.allSatisfy(\.isNumber) else { return key }
        if parent.isEmpty { return "w" + key }
        return recordsByID[parent]?.workerID.map { "\($0).\(key)" }
    }

    func conversation(for agent: InspectorAgentItem) -> [AgentMessage] {
        var messages: [AgentMessage] = []
        for run in conversationAgents(for: agent) {
            let brief = run.taskPrompt.isEmpty ? run.role : run.taskPrompt
            if !brief.isEmpty, brief != "Sub-agent" {
                messages.append(.init(id: "brief:\(run.id)", author: "Parent", text: brief, agentID: run.id))
            }
            messages += exchangesByAgent[run.id] ?? []
            if !run.reportMarkdown.isEmpty {
                messages.append(.init(id: "report:\(run.id)", author: "Worker", text: run.reportMarkdown,
                                      agentID: run.id, isReport: true))
            }
        }
        return messages
    }

    /// Direct steering has no tool start in the journal. Record only accepted sends.
    func recordUserMessage(agentID: String, text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard recordsByID[agentID] != nil, !body.isEmpty else { return }
        exchanges.append(Exchange(id: "user:\(exchanges.count)", agentID: agentID, workerID: nil,
                                  sequence: sequence, author: "You", text: body))
        rebuildAgents()
    }

    /// Top-level agents (those with no parent agent, or whose parent isn't tracked in this store).
    var rootAgents: [InspectorAgentItem] {
        agents.filter { item in
            guard let parentID = item.parentAgentID, !parentID.isEmpty else { return true }
            return recordsByID[parentID] == nil
        }
    }

    /// Ancestor agent IDs from immediate parent upward (cycle-safe), to unfold the rows above a focus target.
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
        overview.dismiss()
        agents = []
        streamSubject.send(("", .reload))
    }

    /// What `agentID` has done so far, as `streamFeed` replays it.
    func streamEvents(for agentID: String) -> [HostEvent] {
        streamLogs[agentID]?.events ?? []
    }

    /// `agentID`'s own activity for an embedded transcript: its text, thinking and nested
    /// calls in the order they happened, then each new one live.
    func streamFeed(for agentID: String) -> TranscriptEventFeed {
        TranscriptEventFeed(
            id: "agents-\(ObjectIdentifier(self).hashValue):\(agentID)",
            history: { [weak self] in self?.streamEvents(for: agentID) ?? [] },
            updates: streamSubject
                .filter { $0.agentID == agentID || $0.agentID.isEmpty }
                .map(\.update)
                .eraseToAnyPublisher())
    }

    /// Apply `change` to `agentID`'s log and send what it returns live (not while replaying).
    private func appendStream(
        _ agentID: String,
        replayingHistory: Bool,
        _ change: (inout AgentStreamLog) -> [HostEvent]
    ) {
        guard !agentID.isEmpty else { return }
        let live = change(&streamLogs[agentID, default: AgentStreamLog()])
        guard !replayingHistory else { return }
        for event in live {
            streamSubject.send((agentID, .event(event)))
        }
    }

    /// A tool event nested under an agent, recast to top level for its transcript.
    private func appendNestedTool(_ event: HostEvent, callID: String, agentID: String, replayingHistory: Bool) {
        appendStream(agentID, replayingHistory: replayingHistory) { $0.tool(event, callID: callID) }
    }

    // MARK: - Event Ingestion

    private var rebuildBatchDepth = 0
    private var rebuildPending = false

    /// Apply a burst of live events (a host's catch-up on connect) with one rebuild of
    /// `agents` at the end instead of a full re-sort per event.
    func coalescingRebuilds(_ body: () -> Void) {
        let previousTurn = currentTurnIndex
        rebuildBatchDepth += 1
        defer {
            rebuildBatchDepth -= 1
            if rebuildBatchDepth == 0 {
                // A welcome replays turn_started even for the turn we just left. Its
                // RPC carries no run ID; compare the main-turn ordinal after replay.
                if previousTurn > 0, currentTurnIndex > previousTurn { overview.dismiss() }
                if rebuildPending {
                    rebuildPending = false
                    rebuildAgents()
                }
            }
        }
        body()
    }

    func apply(_ event: HostEvent, now: Date = Date()) {
        applyInternal(event, now: now, replayingHistory: false)
    }

    /// Optional hook for `WorkerStatus` notifications (waiting question, worker ID, status, metadata).
    func updateWorkerState(
        callID: String,
        workerID: String? = nil,
        status: InspectorAgentItem.Status? = nil,
        pendingQuestion: String? = nil,
        fallback: String? = nil,
        tokens: Int? = nil,
        review: String? = nil,
        workspace: String? = nil,
        model: String? = nil,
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
        if let model {
            let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, record.model != trimmed {
                record.model = trimmed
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
                    recordQuestion(trimmed, agentID: callID, id: "status:\(exchanges.count)")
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
        if record.pendingQuestion == nil, clearPendingQuestion || !isCurrentlyActive || pendingQuestion != nil {
            openQuestions[callID] = nil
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
    func applySpilledMetadata(callID: String, metadata: AgentReportResolver.FrontmatterMetadata) {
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
        if let upgradedModel = Self.backfillModel(existing: record.model, incoming: metadata.model) {
            record.model = upgradedModel
            changed = true
        }
        guard changed else { return }
        recordsByID[callID] = record
        rebuildAgents()
    }

    private func applyInternal(_ event: HostEvent, now: Date, replayingHistory: Bool) {
        switch event {
        case .turnStarted(let prompt, let isSide, let runID, let continuation, let source):
            guard !isSide else { return }
            // Still open from a turn with no recorded end (its host died): settle it now, or
            // this turn's end would settle it as its own.
            if replayingHistory {
                _ = settleActiveAgents(as: .incomplete, stream: .interrupted, now: now, replayingHistory: true)
            }
            if continuation != nil, currentTurnIndex > 0 {
                if !runID.isEmpty { currentTurnID = runID }
                return
            }
            if !replayingHistory, rebuildBatchDepth == 0, activeCount == 0 { overview.dismiss() }
            currentTurnIndex += 1
            if !["job", "handback"].contains(PromptOrigin(source).kind) { readerTurnIndex = currentTurnIndex }
            currentTurnID = runID.isEmpty ? nil : runID
            currentTurnTitle = Self.firstLineSnippet(prompt)

        case .user(let text, _):
            if currentTurnIndex == 0 {
                currentTurnIndex = 1
                readerTurnIndex = 1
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
            let activity,
            _,
            _,
            _,
            _
        ):
            guard !callID.isEmpty else { return }
            var changed = false

            if !parentCallID.isEmpty {
                appendNestedTool(
                    .toolStarted(
                        callID: callID, parentCallID: "", name: name, detail: detail, command: command,
                        purpose: purpose, arguments: arguments, agent: agent, task: task, activity: activity),
                    callID: callID, agentID: parentCallID, replayingHistory: replayingHistory)
            }

            if let prompt = WorkerPrompt.started(name: name, arguments: arguments, parentWorkerID: parentCallID),
               exchangeIDs.insert(callID).inserted,
               let newline = prompt.text.firstIndex(of: "\n") {
                let body = String(prompt.text[prompt.text.index(after: newline)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if name == "ask_parent" {
                    recordQuestion(body, agentID: parentCallID, id: "tool:\(callID)")
                } else {
                    let target = resolveWorkerID(String(prompt.text[..<newline]), parent: parentCallID)
                    exchanges.append(Exchange(id: "tool:\(callID)", agentID: nil, workerID: target,
                                              sequence: sequence, author: "Parent", text: body))
                }
                changed = true
            }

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
            let exitCode,
            _,
            _,
            _,
            _,
            _,
            _,
            let picture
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

            if name == "ask_parent" { openQuestions[resolvedParent] = nil }
            if name == "manage_worker", failed {
                exchanges.removeAll { $0.id == "tool:\(callID)" }
                changed = true
            }
            if !resolvedParent.isEmpty {
                appendNestedTool(
                    .toolSummary(
                        callID: callID, parentCallID: "", name: name, detail: detail, command: command,
                        failed: failed, elapsedSeconds: elapsedSeconds, error: error, result: result,
                        isBackgroundJob: isBackgroundJob, exitCode: exitCode, picture: picture),
                    callID: callID, agentID: resolvedParent, replayingHistory: replayingHistory)
            }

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
            appendStream(parentID, replayingHistory: replayingHistory) { $0.update(event) }
            // Only the detail's transcript draws output, so the list needn't redraw for it.
            _ = updateChildOutput(callID: callID, parentID: parentID, command: command, output: output)

        case .editPreview(let callID, _, _, _, _):
            guard !callID.isEmpty, let parentID = childParentByCallID[callID] else { return }
            appendStream(parentID, replayingHistory: replayingHistory) { $0.update(event) }

        case .editCompleted(let callID, let parentCallID, let path, let operation, let patch, let added, let removed, let truncated):
            let parentID = !parentCallID.isEmpty ? parentCallID : (childParentByCallID[callID] ?? "")
            guard !parentID.isEmpty else { return }
            appendNestedTool(
                .editCompleted(
                    callID: callID, parentCallID: "", path: path, operation: operation, patch: patch,
                    added: added, removed: removed, truncated: truncated),
                callID: callID, agentID: parentID, replayingHistory: replayingHistory)

        case .dropOutput(let callID):
            guard !callID.isEmpty, let parentID = childParentByCallID[callID] else { return }
            appendStream(parentID, replayingHistory: replayingHistory) { $0.update(event) }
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
            let workspace,
            let model, _, _
        ):
            let mappedStatus: InspectorAgentItem.Status? = {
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
                model: model,
                clearPendingQuestion: answered != nil,
                now: now,
                replayingHistory: replayingHistory
            )

        case .childText(let callID, let text, let thinking, let start):
            guard !callID.isEmpty, !text.isEmpty, var record = recordsByID[callID] else { return }
            appendStream(callID, replayingHistory: replayingHistory) {
                $0.text(text, thinking: thinking, start: start)
            }
            // The list only needs to know that there is output; each token goes to the stream.
            guard !record.hasLiveOutput else { return }
            record.hasLiveOutput = true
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
            // No turn end was recorded for these, so nothing says they succeeded.
            _ = settleActiveAgents(as: .incomplete, stream: .interrupted, now: now, replayingHistory: true)
            rebuildAgents()
            streamSubject.send(("", .reload))

        case .conversationReset:
            resetInternal()
            overview.dismiss()
            agents = []
            streamSubject.send(("", .reload))

        default:
            break
        }
    }

    // MARK: - Internal Helpers

    private func recordQuestion(_ text: String, agentID: String, id: String) {
        // WorkerStatus echoes ask_parent. Either can arrive first or be absent.
        if openQuestions[agentID] == text {
            // When status arrived first, give the echo its stable transcript link.
            if id.hasPrefix("tool:"), let index = exchanges.lastIndex(where: { $0.agentID == agentID && $0.author == "Worker" }),
               exchanges[index].id.hasPrefix("status:") { exchanges[index].id = id }
            return
        }
        openQuestions[agentID] = text
        exchanges.append(Exchange(id: id, agentID: agentID, workerID: nil, sequence: sequence,
                                  author: "Worker", text: text))
    }

    private func resetInternal() {
        recordsByID.removeAll()
        runsByWorker.removeAll()
        exchanges.removeAll()
        exchangesByAgent.removeAll()
        openQuestions.removeAll()
        exchangeIDs.removeAll()
        pendingChildrenByParent.removeAll()
        childParentByCallID.removeAll()
        nestedIntIDByCallID.removeAll()
        nextNestedIntID = 1
        syntheticAgentCounter = 0
        sequence = 0
        currentTurnIndex = 0
        readerTurnIndex = 0
        currentTurnID = nil
        currentTurnTitle = nil
        streamLogs.removeAll()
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
        let incomingWorkerID = parsedArgs.continueWorker.flatMap { resolveWorkerID($0, parent: trimmedParent) }
            ?? Self.extractWorkerID(from: trimmedDetail)
            ?? Self.extractWorkerID(from: trimmedPurpose)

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
                if let extracted = incomingWorkerID {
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

        let workerID = incomingWorkerID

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
            hasLiveOutput: false,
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

        let frontmatter = result.flatMap(AgentReportResolver.parseFrontmatterMetadata(_:))
        var workerID = existing?.workerID
            ?? frontmatter?.workerID
            ?? Self.extractWorkerID(from: trimmedDetail)
            ?? result.flatMap(Self.extractWorkerID(from:))
        // A rejected resume can name the still-running worker in both its
        // arguments and error. It never took over that worker's conversation.
        if failed, let target = workerID, recordsByID.values.contains(where: {
            $0.id != callID && $0.workerID == target && ($0.status == .running || $0.status == .waiting)
        }) {
            workerID = nil
        }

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

        let status: InspectorAgentItem.Status = {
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
            model: Self.backfillModel(existing: existing?.model, incoming: frontmatter?.model)
                ?? existing?.model
                ?? frontmatter?.model,
            workspaceMode: existing?.workspaceMode ?? frontmatter?.workspaceMode,
            branch: existing?.branch ?? frontmatter?.branch,
            planStep: existing?.planStep,
            tokens: existing?.tokens,
            review: existing?.review,
            fallback: nil,
            livePlan: existing?.livePlan ?? [],
            hasLiveOutput: existing?.hasLiveOutput ?? false,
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
        // Judged on the stream, not the status: a background worker the main turn already
        // settled can keep streaming, and its last paragraph only shows once closed.
        if streamLogs[callID]?.needsFinish == true {
            appendStream(callID, replayingHistory: replayingHistory) {
                $0.finish(status == .completed ? .complete : (status == .cancelled ? .cancelled : .failed))
            }
        }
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

    private func existingChildCall(callID: String, parentID: String) -> PeekToolCall? {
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
        let call = PeekToolCall(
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
            ?? PeekToolCall.inferredExitCode(fromOutput: resolvedOutput)
        let call = PeekToolCall(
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
            list[idx].call = PeekToolCall(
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
        for turnStatus: PeekTurn.Status,
        now: Date,
        replayingHistory: Bool
    ) -> Bool {
        let targetStatus: InspectorAgentItem.Status
        let childFailed: Bool
        switch turnStatus {
        case .cancelled:
            targetStatus = .cancelled
            childFailed = false
        case .failed, .interrupted:
            targetStatus = .failed
            childFailed = true
        case .complete, .running:
            targetStatus = .completed
            childFailed = false
        }
        return settleActiveAgents(
            as: targetStatus, stream: turnStatus == .running ? .complete : turnStatus,
            childFailed: childFailed, now: now, replayingHistory: replayingHistory)
    }

    private func settleActiveAgents(
        as targetStatus: InspectorAgentItem.Status,
        stream streamStatus: PeekTurn.Status,
        childFailed: Bool = false,
        now: Date,
        replayingHistory: Bool
    ) -> Bool {
        var changed = false
        for (id, var record) in recordsByID {
            var recordChanged = false
            if record.status == .running || record.status == .waiting {
                appendStream(id, replayingHistory: replayingHistory) { $0.finish(streamStatus) }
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

    private static func settling(_ call: PeekToolCall, failed: Bool) -> PeekToolCall {
        PeekToolCall(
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
        guard rebuildBatchDepth == 0 else {
            rebuildPending = true
            return
        }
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
        let items = sorted.map { $0.makeItem() }
        runsByWorker.removeAll(keepingCapacity: true)
        for item in items.sorted(by: { $0.createdSequence < $1.createdSequence }) {
            if let worker = item.workerID { runsByWorker[worker, default: []].append(item) }
        }
        exchangesByAgent.removeAll(keepingCapacity: true)
        for exchange in exchanges {
            guard let id = exchange.agentID ?? exchange.workerID.flatMap({ worker in
                runsByWorker[worker]?.last(where: { $0.createdSequence <= exchange.sequence })?.id
            }) else { continue }
            exchangesByAgent[id, default: []].append(.init(
                id: exchange.id, author: exchange.author, text: exchange.text, agentID: id))
        }
        agents = items
        overview.workersChanged(agents)
    }

    static func isDelegateTool(_ name: String) -> Bool {
        ToolGrouper.isDelegateTool(name)
    }

    /// Returns `incoming` when `existing` is missing or unresolved (bare name, unknown tag,
    /// `chain:...`, or `@*` wildcard) and `incoming` carries a concrete provider-qualified spec.
    private static func backfillModel(existing: String?, incoming: String?) -> String? {
        let trimmedIncoming = (incoming ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedIncoming.isEmpty else { return nil }
        let trimmedExisting = (existing ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedExisting.isEmpty {
            return trimmedIncoming
        }
        guard let incomingParsed = AgentModelPresentation.parse(trimmedIncoming),
              Self.hasConcreteProvider(incomingParsed)
        else { return nil }
        let existingParsed = AgentModelPresentation.parse(trimmedExisting)
        if existingParsed == nil || !Self.hasConcreteProvider(existingParsed!) {
            return trimmedIncoming
        }
        return nil
    }

    private static func hasConcreteProvider(_ presentation: AgentModelPresentation) -> Bool {
        guard let providerID = presentation.providerID, providerID != "chain" else { return false }
        return presentation.profile != "*"
    }

    struct DelegateArguments: Equatable, Sendable {
        let model: String?
        let workspaceMode: String?
        let planStep: String?
        let taskPrompt: String?
        var continueWorker: String? = nil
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
            taskPrompt: prompt,
            continueWorker: stringOption("continue_worker")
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
/// nested tool calls, Markdown report) and the Stop / Message / Answer actions relayed to
/// it. Its own sub-agents are rows of their own under it (`AgentOutline`).
extension InspectorActivityView {
    // MARK: - Relay Prompt Formatters

    static func targetLabel(for agent: InspectorAgentItem) -> String {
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

    static func stopActionPrompt(for agent: InspectorAgentItem) -> String {
        ComposerInsertion.workerStopPrompt(
            id: agent.workerID ?? "",
            role: agent.role
        )
    }

    static func messageActionPrompt(for agent: InspectorAgentItem, body: String = "") -> String {
        ComposerInsertion.workerMessagePrompt(
            id: agent.workerID ?? "",
            role: agent.role,
            message: body
        )
    }

    static func answerActionPrompt(for agent: InspectorAgentItem, body: String = "") -> String {
        ComposerInsertion.workerAnswerPrompt(
            id: agent.workerID ?? "",
            role: agent.role,
            answer: body
        )
    }


    // MARK: - Agent Card

    /// One outline row: `row` places the agent in the tree.
    func agentCard(
        _ agent: InspectorAgentItem,
        row: AgentOutline.Row,
        position: ActivityRowPosition = .only
    ) -> AnyView {
        let isExpanded = expandedAgentIDs.contains(agent.id)
        // The header's middle until the card has measured it: a one-line row is at its
        // minimum height, a subtitle adds a line.
        let headerMiddle: CGFloat = Self.agentSubtitle(for: agent) == nil ? 14 : 20.5
        let rails = ActivityRails(
            row: row,
            elbowY: headerMiddle + (position.isFirst ? 0 : 0.5),
            // An open detail fills the space under the status mark.
            hasChildStub: row.descendantCount > 0 && !row.isFolded && !isExpanded)

        return AnyView(
            ActivityCard(
                isSelected: selectedEntryID == ActivityEntry.id(agent: agent.id),
                isExpanded: isExpanded,
                position: position,
                tint: ActivityRowProminence.forAgent(status: agent.status).tint,
                rails: rails
            ) {
                agentHeaderRow(agent, row: row, isExpanded: isExpanded)
            } detail: {
                VStack(alignment: .leading, spacing: 10) {
                    agentMetaLine(agent)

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

                    if let openWorker = actions.openWorker {
                        workerHistoryActions(agent, open: openWorker)
                    } else if agent.isActive {
                        // Terminal panes have no native transcript or composer to switch to.
                        activeActionBar(for: agent)
                    }

                    if let error = agent.error, !error.isEmpty {
                        errorBanner(error)
                    }

                    if agent.hasLiveOutput || !agent.nestedCalls.isEmpty {
                        agentActivitySection(agent)
                    }

                    if !agent.reportMarkdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        reportSection(agent: agent)
                    } else if agent.isActive && !agent.hasLiveOutput && agent.nestedCalls.isEmpty
                        && row.descendantCount == 0 && agent.livePlan.isEmpty
                    {
                        Text("Waiting for agent activity…")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 2)
                    }
                }
                .padding(10)
            }
        )
    }

    static func cleanAgentTitle(for agent: InspectorAgentItem) -> String {
        let stripped = InspectorAgentsStore.stripLeadingAgentPrefix(agent.role, agentType: agent.agentType)
        return stripped.isEmpty ? "Sub-agent" : stripped
    }

    static func agentSubtitle(for agent: InspectorAgentItem) -> String? {
        var tokens: [String] = []
        // Several providers serve the same model. Keep the exact spec ahead of
        // secondary metadata so a collapsed row truncates the latter first.
        if let model = agent.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            tokens.append(model)
        }
        tokens.append(contentsOf: agentSecondaryTokens(for: agent))
        let title = cleanAgentTitle(for: agent)
        let distinct = tokens.filter { $0.caseInsensitiveCompare(title) != .orderedSame }
        return distinct.isEmpty ? nil : distinct.joined(separator: " · ")
    }

    /// Secondary metadata rendered beside the provider+model badge on an agent row.
    static func agentSecondarySubtitle(for agent: InspectorAgentItem) -> String? {
        let title = cleanAgentTitle(for: agent)
        let distinct = agentSecondaryTokens(for: agent).filter {
            $0.caseInsensitiveCompare(title) != .orderedSame
        }
        return distinct.isEmpty ? nil : distinct.joined(separator: " · ")
    }

    private static func agentSecondaryTokens(for agent: InspectorAgentItem) -> [String] {
        var tokens: [String] = []
        let agentType = agent.agentType.trimmingCharacters(in: .whitespacesAndNewlines)
        if !agentType.isEmpty && agentType.lowercased() != "worker" {
            tokens.append(agentType)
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
        return tokens
    }

    func agentHeaderRow(
        _ agent: InspectorAgentItem, row: AgentOutline.Row, isExpanded: Bool
    ) -> some View {
        let title = Self.cleanAgentTitle(for: agent)
        let subtitle = Self.agentSubtitle(for: agent)
        let modelPresentation = AgentModelPresentation.parse(agent.model)
        let secondarySubtitle = Self.agentSecondarySubtitle(for: agent)
        let prominence = ActivityRowProminence.forAgent(status: agent.status)
        let isQuiet = prominence.isQuiet && !isExpanded
        let subtreeChip: AnyView? = row.descendantCount == 0 ? nil : AnyView(
            AgentSubtreeChip(
                count: row.descendantCount, isFolded: row.isFolded, rollup: row.rollup
            ) {
                withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) {
                    subtreeFoldOverrides[agent.id] = !row.isFolded
                }
            })
        return ActivityRowHeader(
            title: title,
            subtitle: subtitle,
            titleIsCode: false,
            kindSystemImage: "person.2",
            kindLabel: row.depth > 0 ? "Sub-agent, level \(row.depth + 1)" : "Sub-agent",
            statusLabel: Self.statusLabel(for: agent.status),
            isExpanded: isExpanded,
            prominence: prominence,
            accessory: subtreeChip,
            status: { statusIndicator(for: agent.status) },
            trailing: {
                if let workerID = agent.workerID, !workerID.isEmpty {
                    ActivityChip(text: workerID)
                }
                elapsedLabel(for: agent)
            },
            subtitleContent: {
                if modelPresentation != nil || secondarySubtitle != nil {
                    HStack(alignment: .center, spacing: 6) {
                        if let modelPresentation {
                            AgentModelBadge(
                                presentation: modelPresentation,
                                isQuiet: isQuiet
                            )
                            .layoutPriority(1)
                        }
                        if let secondarySubtitle {
                            Text(secondarySubtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(isExpanded ? 3 : 1)
                                .truncationMode(.tail)
                        }
                    }
                }
            },
            action: {
                withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) {
                    selectedEntryID = ActivityEntry.id(agent: agent.id)
                    if state.focusedAgentID != agent.id {
                        state.focusedAgentID = agent.id
                    }
                    if state.focusedCommandID != nil {
                        state.focusedCommandID = nil
                    }
                    if expandedAgentIDs.contains(agent.id) {
                        expandedAgentIDs.remove(agent.id)
                    } else {
                        expandedAgentIDs.insert(agent.id)
                    }
                }
            }
        )
        .help(subtitle.map { "\(title) — \($0)" } ?? title)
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
                withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) {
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

    func agentLivePlanSection(items: [PlanItem]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Plan (\(PlanProgress.countLabel(items)))")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2.5) {
                ForEach(Array(PlanProgress.rows(items).enumerated()), id: \.offset) { _, entry in
                    let item = entry.item
                    let status = PlanProgress.Status(item.status)
                    HStack(alignment: .top, spacing: 5) {
                        Text(PlanProgress.glyph(item.status))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(status == .completed ? .pcodeSuccess : (status == .inProgress ? Color.pcodeRunning : .secondary))
                            .frame(width: 12, alignment: .center)
                        Text(PlanProgress.title(item))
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

    /// What the agent did, in order (its text, thinking and tool calls), drawn by the
    /// session pane's transcript so it streams the same way. Open while the agent runs
    /// (and after, if it was shown then); otherwise folded to a one-line summary.
    func agentActivitySection(_ agent: InspectorAgentItem) -> some View {
        let isOpen = activityOpenOverrides[agent.id] ?? agent.isActive
        let calls = agent.nestedCalls
        let failedCount = calls.filter(\.failed).count
        let breakdown = Self.toolCallBreakdown(calls)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(Motion.disclosure(reduceMotion: reduceMotion)) {
                    activityOpenOverrides[agent.id] = !isOpen
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)

                    Text(calls.isEmpty ? "Activity" : "\(calls.count) tool \(calls.count == 1 ? "call" : "calls")")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)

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
                            .foregroundStyle(.pcodeError)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(shape.fill(Color.primary.opacity(isDark ? 0.06 : 0.04)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? "Hide activity" : "Show activity")

            if isOpen {
                FittedEventTranscript(
                    feed: agentsStore.streamFeed(for: agent.id),
                    theme: activityTranscriptTheme,
                    typographyTransform: Self.reportTypography,
                    maxHeight: 320,
                    onInspectFile: { path, startLine, endLine in
                        actions.openSource(path, startLine, endLine)
                    })
                    .padding(.vertical, 4)
                    .background(shape.fill(Color.primary.opacity(isDark ? 0.03 : 0.02)))
                    .overlay(shape.stroke(Color.primary.opacity(isDark ? 0.09 : 0.07), lineWidth: 1))
                    .clipShape(shape)
            }
        }
        .onAppear {
            // Shown while live, it stays open when the agent finishes: folding (even for one
            // frame) would tear down the transcript someone is watching and rebuild it.
            if agent.isActive && activityOpenOverrides[agent.id] == nil {
                activityOpenOverrides[agent.id] = true
            }
        }
    }

    /// The transcript palette on the inspector's own background.
    var activityTranscriptTheme: TranscriptTheme {
        TranscriptTheme.make(
            background: NSColor(surfaceBackground ?? Color(nsColor: .windowBackgroundColor)),
            foreground: foregroundColor ?? .labelColor)
    }

    /// Status in words and what the agent has done so far, at the top of its detail.
    func agentMetaLine(_ agent: InspectorAgentItem) -> some View {
        HStack(spacing: 8) {
            statusBadgeText(for: agent.status)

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

    static func statusLabel(for status: InspectorAgentItem.Status) -> String {
        switch status {
        case .running: return "Running"
        case .waiting: return "Waiting"
        case .completed: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        case .incomplete: return "Did not complete"
        }
    }

    @ViewBuilder
    func statusIndicator(for status: InspectorAgentItem.Status) -> some View {
        switch status {
        case .running:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 14, height: 14)
        case .waiting:
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.pcodeAttention)
                .frame(width: 14, height: 14)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.pcodeSuccess)
                .frame(width: 14, height: 14)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(.pcodeError)
                .frame(width: 14, height: 14)
        case .cancelled, .incomplete:
            Image(systemName: "slash.circle")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: 14)
        }
    }

    func statusBadgeText(for status: InspectorAgentItem.Status) -> some View {
        let color: Color
        switch status {
        case .running: color = .pcodeRunning
        case .waiting: color = .pcodeAttention
        case .completed: color = .pcodeSuccess
        case .failed: color = .pcodeError
        case .cancelled, .incomplete: color = .secondary
        }
        return Text(Self.statusLabel(for: status))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
    }

    @ViewBuilder
    func elapsedLabel(for agent: InspectorAgentItem) -> some View {
        if agent.isActive, let startedAt = agent.startedAt {
            AppKitElapsedLabel(
                startedAt: startedAt,
                minWidth: 30,
                alignment: .right
            ) { elapsed in
                ElapsedLabelStyle(
                    text: PeekToolCall.formatDuration(elapsed),
                    fontSize: 10.5,
                    weight: .regular,
                    color: NSColor.secondaryLabelColor
                )
            }
            .fixedSize()
        } else if let elapsed = agent.elapsedSeconds, elapsed >= 0.05 {
            Text(PeekToolCall.formatDuration(elapsed))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(minWidth: 30, alignment: .trailing)
        }
    }

    // MARK: - Pending Question & Active Controls

    func pendingQuestionBanner(agent: InspectorAgentItem, question: String) -> some View {
        let workerID = agent.workerID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canSteerDirectly = !workerID.isEmpty && !workerID.contains(".") && actions.manageWorker != nil

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.pcodeAttention)
                Text("Question from \(Self.targetLabel(for: agent))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.pcodeAttention)
                Spacer(minLength: 4)
                if !canSteerDirectly && actions.openWorker == nil {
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
                .fill(Color.pcodeAttention.opacity(isDark ? 0.16 : 0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.pcodeAttention.opacity(0.35), lineWidth: 1)
        )
    }

    private func workerHistoryActions(_ agent: InspectorAgentItem, open: @escaping @MainActor (String) -> Void) -> some View {
        let waiting = SessionAgents.isWaiting(agent)
        let answerIfRequested = {
            guard state.pendingAnswerAgentID == agent.id, waiting else { return }
            state.pendingAnswerAgentID = nil
            open(agent.id)
        }
        return VStack(alignment: .leading) {
            HStack {
                Button(waiting ? "Answer in transcript" : "Full transcript") { open(agent.id) }
                if agent.isActive {
                    Button("Stop", role: .destructive) {
                        if let id = AgentOverviewSteering.directID(agent, actions: actions) {
                            sendDirectWorkerAction(for: agent, workerID: id, action: "stop")
                        } else {
                            actions.prefillWorkerAction(Self.stopActionPrompt(for: agent))
                        }
                    }.disabled(inFlightWorkerAgentIDs.contains(agent.id))
                }
            }
            .controlSize(.small)
            if let feedback = workerFeedbackByAgentID[agent.id] {
                Text(feedback.text).font(.caption).foregroundStyle(feedback.isError ? Color.pcodeError : Color.pcodeSuccess)
            }
        }
        .onAppear { answerIfRequested() }
        .onChange(of: state.activityRevealToken) { _ in answerIfRequested() }
    }

    private func focusRequestedAnswer(for agent: InspectorAgentItem) {
        guard state.pendingAnswerAgentID == agent.id else { return }
        state.pendingAnswerAgentID = nil
        if SessionAgents.isWaiting(agent) { focusedReplyAgentID = agent.id }
    }

    func activeActionBar(for agent: InspectorAgentItem) -> some View {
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
                .focused($focusedReplyAgentID, equals: agent.id)
                .onAppear { focusRequestedAnswer(for: agent) }
                .onChange(of: state.activityRevealToken) { _ in focusRequestedAnswer(for: agent) }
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
                .tint(.pcodeError)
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
                .foregroundStyle(feedback.isError ? Color.pcodeError : Color.pcodeSuccess)
            }
        }
    }

    func sendDirectWorkerAction(
        for agent: InspectorAgentItem,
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

    func submitWorkerPromptViaParent(for agent: InspectorAgentItem, isAnswer: Bool) {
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
                .foregroundStyle(.pcodeError)
                .padding(.top, 1)
            Text(error)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.pcodeError)
                .textSelection(.enabled)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.pcodeError.opacity(isDark ? 0.16 : 0.08))
        )
    }

    // MARK: - Nested Tool Calls

    static func toolCallBreakdown(_ calls: [PeekToolCall]) -> String {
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

    // MARK: - Markdown Report

    /// The transcript typography shrunk to the inspector's dense chrome (about 13pt at the
    /// default 16pt), still following ⌘+/⌘-.
    static func reportTypography(_ base: TypographySnapshot) -> TypographySnapshot {
        TypographySnapshot(
            style: base.style,
            size: max(Typography.minSize, (base.size * 0.8).rounded()),
            weight: base.weight,
            codeFamilyAvailable: base.codeFamilyAvailable,
            proseFamily: base.proseFamily,
            codeFamily: base.codeFamily,
            proseWidth: base.proseWidth
        )
    }

    func reportSection(agent: InspectorAgentItem) -> some View {
        let isCopied = copiedReportID == agent.id
        let spill = AgentReportResolver.parseSpill(agent.reportMarkdown)
        let loadedSpill = spill.flatMap { resolvedSpilledReports[$0.handle] }
        let spillUnavailable = spill.map { failedSpillHandles.contains($0.handle) } ?? false
        let fullMarkdown: String = {
            if let loadedSpill {
                return loadedSpill
            }
            if let spill {
                return spill.previewBody
            }
            return AgentReportResolver.stripWorkerHeader(agent.reportMarkdown)
        }()

        let currentLimit = reportLineLimits[agent.id] ?? AgentReportResolver.initialLineLimit
        let slice = AgentReportResolver.sliceLines(fullMarkdown, lineLimit: currentLimit)
        let canCollapse = currentLimit == 0 || (currentLimit > AgentReportResolver.initialLineLimit && slice.totalLines > AgentReportResolver.initialLineLimit + AgentReportResolver.lineLimitTolerance)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Report")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let spill, loadedSpill == nil {
                    Text(spillUnavailable ? "Preview only" : "Loading full report…")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                } else if slice.totalLines > AgentReportResolver.initialLineLimit + AgentReportResolver.lineLimitTolerance {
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
                    .foregroundStyle(isCopied ? .pcodeSuccess : .secondary)
                }
                .buttonStyle(.borderless)
                .help("Copy full Markdown report")
            }

            VStack(alignment: .leading, spacing: 0) {
                // The Files tab's Markdown reader, so links are real AppKit hit targets that
                // open files in the viewer like the main transcript (SwiftUI `Text` links
                // didn't respond under `.textSelection`).
                MarkdownReaderView(
                    markdown: slice.text,
                    typography: Self.reportTypography(Typography.shared.snapshot),
                    surfaceBackground: surfaceBackground ?? Color(nsColor: .windowBackgroundColor),
                    foregroundColor: foregroundColor ?? .labelColor,
                    isDark: isDark,
                    embedInScrollView: false,
                    maxContentWidth: nil,
                    contentPadding: EdgeInsets(),
                    emptyMessage: "Empty report",
                    onCopyCode: { code in actions.copyToClipboard(code) },
                    onOpenFileLink: { path, startLine, endLine in
                        actions.openSource(path, startLine, endLine)
                    },
                    // A worker's relative paths name files in the session's checkout (an
                    // isolated worker's branch has the same layout).
                    pathBaseDirectories: sessionDirectory.map { [$0] } ?? []
                )
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if slice.isTruncated || canCollapse {
                    Divider()
                        .opacity(0.4)
                    HStack(spacing: 10) {
                        if slice.isTruncated {
                            let step = min(AgentReportResolver.pageSize, slice.remainingLines)
                            Button {
                                reportLineLimits[agent.id] = slice.shownLines + AgentReportResolver.pageSize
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

                            if slice.remainingLines > AgentReportResolver.pageSize {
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
                AgentReportResolver.loadSpilledReportWithMetadata(handle: handle)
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

/// Parsed provider + model presentation for a sub-agent row badge.
struct AgentModelPresentation: Equatable, Sendable {
    enum Palette: Equatable, Sendable {
        case antigravity
        case claude
        case anthropic
        case openai
        case google
        case googleCloud
        case chain
        case other
        case neutral

        func tint(isDark: Bool) -> Color {
            switch self {
            case .antigravity:
                return isDark
                    ? Color(red: 0.48, green: 0.58, blue: 1.0)
                    : Color(red: 0.27, green: 0.36, blue: 0.80)
            case .claude:
                return isDark
                    ? Color(red: 0.90, green: 0.56, blue: 0.38)
                    : Color(red: 0.68, green: 0.35, blue: 0.16)
            case .anthropic:
                return isDark
                    ? Color(red: 0.84, green: 0.62, blue: 0.32)
                    : Color(red: 0.62, green: 0.40, blue: 0.12)
            case .openai:
                return isDark
                    ? Color(red: 0.26, green: 0.78, blue: 0.66)
                    : Color(red: 0.08, green: 0.52, blue: 0.43)
            case .google:
                return isDark
                    ? Color(red: 0.38, green: 0.68, blue: 1.0)
                    : Color(red: 0.14, green: 0.44, blue: 0.84)
            case .googleCloud:
                return isDark
                    ? Color(red: 0.30, green: 0.76, blue: 0.96)
                    : Color(red: 0.08, green: 0.48, blue: 0.72)
            case .chain:
                return isDark
                    ? Color(red: 0.74, green: 0.54, blue: 1.0)
                    : Color(red: 0.48, green: 0.28, blue: 0.76)
            case .other:
                return isDark
                    ? Color(red: 0.72, green: 0.58, blue: 0.92)
                    : Color(red: 0.46, green: 0.32, blue: 0.70)
            case .neutral:
                return .secondary
            }
        }
    }

    let rawSpec: String
    let providerID: String?
    let profile: String?
    let providerLabel: String?
    let modelName: String
    let palette: Palette

    nonisolated static func parse(_ raw: String?) -> AgentModelPresentation? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let parts = SessionMetadataDisplay.splitModel(trimmed)
        if let rawProvider = parts.provider {
            let providerSegments = rawProvider.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            let baseProvider = String(providerSegments[0]).lowercased()
            let profile: String? = providerSegments.count > 1 && !providerSegments[1].isEmpty
                ? String(providerSegments[1])
                : nil
            if ProfileStore.knownProviderNames.contains(baseProvider) || baseProvider == "chain" {
                let baseLabel = displayProviderLabel(for: baseProvider)
                let label = profile.map { "\(baseLabel)@\($0)" } ?? baseLabel
                return AgentModelPresentation(
                    rawSpec: trimmed,
                    providerID: baseProvider,
                    profile: profile,
                    providerLabel: label,
                    modelName: parts.name,
                    palette: palette(for: baseProvider)
                )
            }
        }
        return AgentModelPresentation(
            rawSpec: trimmed,
            providerID: nil,
            profile: nil,
            providerLabel: nil,
            modelName: trimmed,
            palette: .neutral
        )
    }

    nonisolated private static func displayProviderLabel(for provider: String) -> String {
        switch provider {
        case "antigravity": return "Antigravity"
        case "grok": return "Grok Build"
        case "claude": return "Claude"
        case "anthropic": return "Anthropic"
        case "openai-codex": return "Codex"
        case "openai": return "OpenAI"
        case "openai-chat": return "OpenAI (chat)"
        case "openai-responses": return "OpenAI (resp)"
        case "google": return "Google"
        case "google-cloud": return "Google Cloud"
        case "chain": return "Chain"
        default: return NativeCommands.providerNames[provider] ?? provider
        }
    }

    nonisolated private static func palette(for provider: String) -> Palette {
        switch provider {
        case "antigravity": return .antigravity
        case "claude": return .claude
        case "anthropic": return .anthropic
        case "openai-codex", "openai", "openai-chat", "openai-responses", "azure": return .openai
        case "google": return .google
        case "google-cloud": return .googleCloud
        case "chain": return .chain
        default: return .other
        }
    }
}

/// Two-tone split pill (`[Provider | model]`) making a sub-agent's provider and model
/// immediately scannable in the Activity / Sub-agents panel.
struct AgentModelBadge: View {
    let presentation: AgentModelPresentation
    var isQuiet: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    private static let cornerRadius: CGFloat = 4.5

    var body: some View {
        let isDark = colorScheme == .dark
        let tint = presentation.palette.tint(isDark: isDark)
        let hasProvider = presentation.providerLabel != nil
        let borderShape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let leadingShape = UnevenRoundedRectangle(
            topLeadingRadius: Self.cornerRadius,
            bottomLeadingRadius: Self.cornerRadius,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0,
            style: .continuous
        )
        let trailingShape = UnevenRoundedRectangle(
            topLeadingRadius: hasProvider ? 0 : Self.cornerRadius,
            bottomLeadingRadius: hasProvider ? 0 : Self.cornerRadius,
            bottomTrailingRadius: Self.cornerRadius,
            topTrailingRadius: Self.cornerRadius,
            style: .continuous
        )

        HStack(spacing: 0) {
            if let providerLabel = presentation.providerLabel {
                Text(providerLabel)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(leadingShape.fill(tint.opacity(isDark ? 0.22 : 0.14)))
                    .fixedSize()

                Rectangle()
                    .fill(tint.opacity(isDark ? 0.28 : 0.20))
                    .frame(width: 0.5)
            }

            Text(presentation.modelName)
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isQuiet ? Color.primary.opacity(0.75) : Color.primary.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    trailingShape.fill(
                        hasProvider
                            ? tint.opacity(isDark ? 0.08 : 0.045)
                            : Color.primary.opacity(isDark ? 0.09 : 0.06)
                    )
                )
        }
        .fixedSize(horizontal: false, vertical: true)
        .overlay(
            borderShape.stroke(
                hasProvider
                    ? tint.opacity(isDark ? 0.30 : 0.22)
                    : Color.primary.opacity(isDark ? 0.14 : 0.10),
                lineWidth: 0.5
            )
        )
        .opacity(isQuiet ? 0.88 : 1.0)
        .help(presentation.rawSpec)
    }
}

/// Cleans model-facing report wrappers (`[Tool output too large ...]` / YAML frontmatter / `[worker wN]`),
/// loads full spilled reports from `~/.local/state/pcode/tool-results`, and slices long reports.
enum AgentReportResolver {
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
