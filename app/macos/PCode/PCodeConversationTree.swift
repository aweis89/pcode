import Darwin
import Foundation

// MARK: - Conversation Tree Data Model

/// Something a turn told the user besides its final answer: a response the model stopped on
/// before a background report started it again, or its reply to a message sent mid-turn.
struct PCodeTurnReply: Equatable, Sendable {
    let markdown: String
    let at: Date?
    /// The mid-turn message it replies to; nil when it speaks to the turn's own request.
    var question: String? = nil
    /// Who sent that message (its journal `source`): empty for the user.
    var questionSource = ""
    /// Sent with `message_user`: meant for the user, whatever the model did next.
    var toUser = false
}

/// One node in a session's conversation tree, reconstructed directly from `transcript.jsonl`
/// and kept current with live `PCodeHostEvent` updates.
///
/// Mirrors Python's `pcode.conversation_tree.TurnNode` so any feature in Pcode.app
/// (the Tree Inspector tab, scroll-spy, branch previews, Peek, native `/copy`) can share
/// one branch-aware representation without extra read RPCs.
struct PCodeConversationTurnNode: Identifiable, Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case turn
        case compaction
        case aside
    }

    enum Status: String, Equatable, Sendable {
        case running
        case completed
        case failed
        case cancelled
        case interrupted
    }

    let id: String
    let parentID: String?
    var kind: Kind
    var prompt: String
    var response: String
    var earlierResponses: [String]
    var status: Status
    var continuation: Bool
    var continuationKind: PCodeContinuationKind? = nil
    var isSide: Bool
    var toolCount: Int
    var failedToolCount: Int
    var editCount: Int
    /// Insertion sequence for deterministic sibling ordering.
    let order: Int
    /// A top-level tool call or edit came after `response`, so the transcript shows that
    /// message as a progress note and the turn has no answer row.
    var toolAfterResponse = false
    /// When the turn ended (the journal record's `time`); nil while it runs or streams live.
    var endedAt: Date? = nil
    /// A finished job started this turn (`source: "job"`), so its prompt is pcode's notice
    /// and not something the user asked.
    var startedByJob = false
    /// What the turn told the user along the way, oldest first. The last can be the final
    /// answer itself. Read from the journal only: live events don't say where a response ends.
    private(set) var replies: [PCodeTurnReply] = []
    /// The current response's messages, until its `ResponseEnd` says whether the model stopped.
    private var openReplies: [PCodeTurnReply] = []
    /// Mid-turn messages that nothing has followed yet, and who sent them.
    private var openQuestion: (text: String, source: String)? {
        get { openQuestionText.map { ($0, openQuestionSource) } }
        set { openQuestionText = newValue?.text; openQuestionSource = newValue?.source ?? "" }
    }
    private var openQuestionText: String?
    private var openQuestionSource = ""
    /// The mid-turn messages since the last `message_user`, which can answer them after a
    /// lookup, long after `openQuestion` has closed.
    private var askedText: String?
    private var askedSource = ""

    /// Whether the session went on by itself here: a job or a worker reported back.
    var isAutomatic: Bool { startedByJob || continuationKind == .background }
    /// Whether this turn worked on a request, so that how it ended is how the request stands:
    /// not a report that came in on its own, nor another wording of an answer already given.
    var drivesRequest: Bool { !isAutomatic && continuationKind != .regenerate }

    mutating func noteMessage(_ markdown: String, at: Date?, toUser: Bool = false) {
        if toUser {
            // The answer itself replaces "let me check" as the reply to the question.
            if let askedText, let last = replies.last, last.question == askedText, !last.toUser {
                replies.removeLast()
            }
            replies.append(PCodeTurnReply(
                markdown: markdown, at: at, question: askedText, questionSource: askedSource, toUser: true))
            (askedText, askedSource) = (nil, "")
            openQuestion = nil
            return
        }
        if let question = openQuestion {
            // The transcript's rule too (`PCodeNarration.project`): text right after a steering
            // message answers it, whatever the model does next.
            openQuestion = nil
            replies.append(PCodeTurnReply(
                markdown: markdown, at: at, question: question.text, questionSource: question.source))
        } else if (openReplies.last ?? replies.last)?.markdown != markdown {
            openReplies.append(PCodeTurnReply(markdown: markdown, at: at))
        }
    }

    mutating func noteSteering(_ text: String, source: String) {
        openReplies = []
        // Several at once get one reply; the user's own message names it if there is one.
        openQuestion = openQuestion.map {
            ($0.text + "\n\n" + text, $0.source == source ? source : "")
        } ?? (text, source)
        askedSource = askedText == nil || askedSource == source ? source : ""
        askedText = askedText.map { $0 + "\n\n" + text } ?? text
    }

    /// See `dev/response-boundaries.md`: no calls to run means the model stopped here.
    mutating func noteResponseEnd(toolCalls: Int) {
        if toolCalls == 0 { replies += openReplies }
        openReplies = []
    }

    /// The model went on working: what it just said was a note, and it left any mid-turn
    /// message without a reply of its own.
    mutating func noteToolCall() {
        openReplies = []
        openQuestion = nil
    }

    /// The turn's final answer as the transcript marks it (the row that gets the copy
    /// button in `PCodeTranscriptDocumentView.finishStreamingTurn`): the last top-level
    /// message of a completed turn with nothing tool-like after it. `response` alone is
    /// not that: it is whatever message came last, also in a running, failed or cancelled
    /// turn, and also when the model went back to work after writing it. A reply to a
    /// mid-turn steering message is an earlier message, so it is never the final answer.
    var finalAnswer: String? {
        guard kind == .turn, status == .completed, !toolAfterResponse,
              !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return response
    }

    var isSyntheticLive: Bool {
        id.hasPrefix("__live_turn_") || id.hasPrefix("history-turn-")
    }

    var promptExcerpt: String {
        Self.singleLineExcerpt(prompt, limit: 120)
    }

    var responseExcerpt: String {
        if !response.isEmpty {
            return Self.singleLineExcerpt(Self.stripInlineMarkdown(response), limit: 140)
        }
        switch status {
        case .running:
            return "Working…"
        case .completed:
            return toolCount > 0 ? "\(toolCount) tool call\(toolCount == 1 ? "" : "s")" : ""
        case .failed:
            return "Turn failed"
        case .cancelled:
            return "Cancelled"
        case .interrupted:
            return "Interrupted"
        }
    }

    static func stripInlineMarkdown(_ text: String) -> String {
        var cleaned = text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        // Strip leading markdown heading markers on the first line.
        while cleaned.hasPrefix("#") || cleaned.hasPrefix(">") {
            cleaned.removeFirst()
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func singleLineExcerpt(_ text: String, limit: Int) -> String {
        guard !text.isEmpty, limit > 0 else { return "" }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        let end = collapsed.index(collapsed.startIndex, offsetBy: max(1, limit - 1))
        return String(collapsed[..<end]).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// One flattened visual row for rendering `PCodeConversationTree` as a git-graph outline.
struct PCodeConversationTreeRow: Identifiable, Equatable, Sendable {
    enum RailTone: Equatable, Sendable {
        case active
        case inactive
        case aside
    }

    enum RailSegment: Equatable, Sendable {
        case empty
        case vertical(tone: RailTone)
        /// Curved elbow peeling off from this lane into the next lane on the right.
        case branch(trunkAbove: RailTone, trunkBelow: RailTone?, arm: RailTone)
    }

    let id: String
    let node: PCodeConversationTurnNode
    /// 1-based depth along this node's branch (counts normal turns & compactions from root).
    let turnNumber: Int
    /// Parent's 1-based turn number (nil when parent is Conversation start).
    let parentTurnNumber: Int?
    /// Parent node's kind (nil when parent is Conversation start).
    let parentKind: PCodeConversationTurnNode.Kind?
    let isOnActivePath: Bool
    let isActiveHead: Bool
    /// Visual lane index (0 = active/primary spine, +1 for each branch peeling off).
    let indentLevel: Int
    /// Segments for ancestor lanes `0 ..< indentLevel`.
    let railColumns: [RailSegment]
    /// Incoming vertical segment into this node's own lane (top of row to dot).
    /// Nil when this row enters via a curved `branch` arm from `indentLevel - 1`.
    let incomingLaneTone: RailTone?
    /// Outgoing vertical segment from this node's dot to the bottom of the row.
    /// Non-nil whenever this node has visible children below it (and is not collapsed).
    let outgoingLaneTone: RailTone?
    /// Number of visible direct children of this node (> 1 indicates a fork point).
    let visibleChildCount: Int
    /// True when this node peels off to a deeper lane from its parent (branch root or `/btw`).
    let isForkChild: Bool
    let isLastSibling: Bool
    /// Number of hidden descendant nodes when this node is collapsed as an inactive branch root.
    let collapsedDescendantCount: Int
    /// Whether this node starts an inactive side branch that can be collapsed/expanded.
    let isCollapsibleBranchRoot: Bool
    let isCollapsed: Bool
}

/// Sibling-branch metadata for a main conversation turn that shares its `parentID` with
/// at least one other main turn (e.g. after editing & forking a prompt or branching).
struct PCodeTurnSiblingInfo: Equatable, Sendable {
    /// Zero-based index of this turn among its main-turn siblings (in insertion order).
    let index: Int
    /// Total number of main-turn siblings (`>= 2`).
    let count: Int
    /// Preferred branch-tip node ID to navigate to when stepping to the previous sibling (`nil` at index 0).
    let previousTargetID: String?
    /// Preferred branch-tip node ID to navigate to when stepping to the next sibling (`nil` at last index).
    let nextTargetID: String?
}

/// Compact per-session tree state projected into `PCodeTranscriptDocumentView` for inline
/// branch switchers, turn hover actions, and busy-state disabling.
struct PCodeTranscriptTreeSnapshot: Equatable, Sendable {
    var activePromptTurnIDs: [String] = []
    /// Non-synthetic continuation turn IDs on `activePath()`, grouped by their enclosing
    /// main prompt turn ID (in execution order). Scoping by owning prompt prevents unseen
    /// auto-retries from shifting later live `/continue` dividers off by one.
    var continuationsByPromptTurnID: [String: [String]] = [:]
    var activeHeadTurnID: String? = nil
    var siblingInfoByTurnID: [String: PCodeTurnSiblingInfo] = [:]
    var turnNumberByID: [String: Int] = [:]
    var isBusy: Bool = false
}

/// Pure value-type conversation tree reconstructed by folding `transcript.jsonl` records.
struct PCodeConversationTree: Equatable, Sendable {
    private(set) var nodesByID: [String: PCodeConversationTurnNode] = [:]
    private(set) var insertionOrder: [String] = []
    private(set) var activeID: String?
    /// Legacy fallback for journal records that omit `run_id`.
    private var recordingID: String?
    /// Top-level `ToolStarted` call IDs already counted per turn, preventing duplicate counts.
    private var seenToolCallIDsByTurn: [String: Set<String>] = [:]

    var isEmpty: Bool { nodesByID.isEmpty }
    var turnCount: Int { nodesByID.count }

    /// Root-to-active node IDs on the currently selected branch (cycle-safe).
    func activePath() -> [String] {
        path(to: activeID)
    }

    /// Root-to-`targetID` node IDs (cycle-safe).
    func path(to targetID: String?) -> [String] {
        guard var current = targetID else { return [] }
        var result: [String] = []
        var visited: Set<String> = []
        while let node = nodesByID[current], !visited.contains(current) {
            visited.insert(current)
            result.append(current)
            guard let parent = node.parentID else { break }
            current = parent
        }
        return result.reversed()
    }

    func activePathSet() -> Set<String> {
        Set(activePath())
    }

    /// Children grouped by `parentID` (nil key = root nodes), in insertion order.
    func childrenByParent() -> [String?: [PCodeConversationTurnNode]] {
        var map: [String?: [PCodeConversationTurnNode]] = [:]
        for id in insertionOrder {
            guard let node = nodesByID[id] else { continue }
            map[node.parentID, default: []].append(node)
        }
        return map
    }

    /// Non-side main turns sharing the same `parentID` as `nodeID`, in insertion order.
    func mainTurnSiblings(of nodeID: String) -> [PCodeConversationTurnNode] {
        guard let node = nodesByID[nodeID], node.kind == .turn, !node.isSide else { return [] }
        let children = childrenByParent()
        return (children[node.parentID] ?? []).filter { $0.kind == .turn && !$0.isSide }
    }

    /// Follow the latest non-side child chain from `nodeID` down to a branch tip (cycle-safe),
    /// so switching to an alternate sibling opens its full branch instead of truncating at the fork.
    func preferredBranchTip(from nodeID: String) -> String {
        preferredBranchTip(from: nodeID, children: childrenByParent())
    }

    private func preferredBranchTip(
        from nodeID: String,
        children: [String?: [PCodeConversationTurnNode]]
    ) -> String {
        var current = nodeID
        var visited: Set<String> = [current]
        while let kids = children[current],
              let next = kids.last(where: { !$0.isSide }),
              visited.insert(next.id).inserted
        {
            current = next.id
        }
        return current
    }

    /// Sibling-branch switcher metadata for `nodeID`, or `nil` if it has no alternate main-turn siblings.
    func siblingInfo(for nodeID: String) -> PCodeTurnSiblingInfo? {
        guard let node = nodesByID[nodeID], node.kind == .turn, !node.isSide else { return nil }
        let children = childrenByParent()
        return siblingInfo(for: node, children: children)
    }

    private func siblingInfo(
        for node: PCodeConversationTurnNode,
        children: [String?: [PCodeConversationTurnNode]]
    ) -> PCodeTurnSiblingInfo? {
        guard node.kind == .turn, !node.isSide else { return nil }
        let siblings = (children[node.parentID] ?? []).filter { $0.kind == .turn && !$0.isSide }
        guard siblings.count > 1,
              let index = siblings.firstIndex(where: { $0.id == node.id })
        else { return nil }
        let prevTarget = index > 0
            ? preferredBranchTip(from: siblings[index - 1].id, children: children)
            : nil
        let nextTarget = (index + 1) < siblings.count
            ? preferredBranchTip(from: siblings[index + 1].id, children: children)
            : nil
        return PCodeTurnSiblingInfo(
            index: index,
            count: siblings.count,
            previousTargetID: prevTarget,
            nextTargetID: nextTarget)
    }

    /// Sibling-branch metadata for every turn on `activePath()` that has alternate branches.
    func activeTurnSiblingInfoByID() -> [String: PCodeTurnSiblingInfo] {
        guard !nodesByID.isEmpty else { return [:] }
        let children = childrenByParent()
        var map: [String: PCodeTurnSiblingInfo] = [:]
        for id in activePath() {
            guard let node = nodesByID[id],
                  let info = siblingInfo(for: node, children: children)
            else { continue }
            map[id] = info
        }
        return map
    }

    /// 1-based depth along `activePath()` for each active node (matching `PCodeConversationTreeRow.turnNumber`).
    func activeTurnNumberByID() -> [String: Int] {
        var map: [String: Int] = [:]
        for (offset, id) in activePath().enumerated() {
            map[id] = offset + 1
        }
        return map
    }

    /// Number of leaf nodes (distinct branch tips) in the tree.
    var branchTipCount: Int {
        guard !nodesByID.isEmpty else { return 0 }
        let children = childrenByParent()
        return nodesByID.keys.reduce(0) { count, id in
            count + ((children[id]?.isEmpty ?? true) ? 1 : 0)
        }
    }

    /// Whether the session has more than one linear path (forks or `/btw` branches).
    var hasBranches: Bool {
        let children = childrenByParent()
        if (children[nil]?.count ?? 0) > 1 { return true }
        for (parentID, kids) in children {
            if kids.count > 1 { return true }
            if let parentID, let parent = nodesByID[parentID], !parent.isSide, kids.contains(where: \.isSide) {
                return true
            }
            if parentID == nil, kids.contains(where: \.isSide) {
                return true
            }
        }
        return false
    }

    /// Number of inactive nodes (turns/branches not on the active path).
    var inactiveNodeCount: Int {
        let activeSet = activePathSet()
        return nodesByID.keys.reduce(0) { $0 + (activeSet.contains($1) ? 0 : 1) }
    }

    /// Consume one decoded JSON record from `transcript.jsonl`.
    mutating func consume(record: [String: Any]) {
        guard let kind = record["kind"] as? String else { return }
        switch kind {
        case "turn_started":
            guard let id = record["run_id"] as? String, !id.isEmpty else { return }
            let isMain = PCodeJournalBranches.isMainTurnStart(record)
            let parent: String? = record.keys.contains("parent_id")
                ? (record["parent_id"] as? String)
                : activeID
            if let parent, nodesByID[parent] == nil { return }
            let prompt = (record["prompt"] as? String) ?? ""
            let isAside = (record["aside"] as? Bool) == true
            let continuationKind = isMain
                ? PCodeHostEventDecoder.decodeContinuationKind(from: record, prompt: prompt)
                : nil
            let continuation = continuationKind != nil
            var node = PCodeConversationTurnNode(
                id: id,
                parentID: parent,
                kind: isAside || !isMain ? .aside : .turn,
                prompt: prompt,
                response: "",
                earlierResponses: [],
                status: .interrupted,
                continuation: continuation,
                continuationKind: continuationKind,
                isSide: !isMain,
                toolCount: 0,
                failedToolCount: 0,
                editCount: 0,
                order: insertionOrder.count
            )
            node.startedByJob = isMain && record["source"] as? String == "job"
            if nodesByID[id] == nil {
                insertionOrder.append(id)
            }
            nodesByID[id] = node
            if isMain {
                activeID = id
                recordingID = id
            }

        case "compaction_checkpoint":
            guard let id = record["node_id"] as? String, !id.isEmpty else { return }
            let parent = record["parent_id"] as? String
            if let parent, nodesByID[parent] == nil { return }
            let focus = (record["focus"] as? String) ?? ""
            let before = (record["before"] as? NSNumber)?.intValue
            let after = (record["after"] as? NSNumber)?.intValue
            let summary: String
            if let before, let after {
                summary = "Context compacted: ~\(before) → ~\(after) tokens"
            } else {
                summary = "Context compacted"
            }
            let node = PCodeConversationTurnNode(
                id: id,
                parentID: parent,
                kind: .compaction,
                prompt: focus,
                response: summary,
                earlierResponses: [],
                status: .completed,
                continuation: false,
                isSide: false,
                toolCount: 0,
                failedToolCount: 0,
                editCount: 0,
                order: insertionOrder.count
            )
            if nodesByID[id] == nil {
                insertionOrder.append(id)
            }
            nodesByID[id] = node
            activeID = id
            recordingID = nil

        case "tree_selected":
            if let id = record["node_id"] as? String, !id.isEmpty {
                if nodesByID[id] != nil {
                    activeID = id
                }
            } else if record["node_id"] == nil || record["node_id"] is NSNull {
                // `node_id: null` selects Conversation Start (empty context).
                activeID = nil
            }

        default:
            let runID = (record["run_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recordingID
            guard let targetID = runID, var node = nodesByID[targetID] else { return }
            switch kind {
            case "Message":
                if let markdown = record["markdown"] as? String {
                    let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, markdown != node.response {
                        if !node.response.isEmpty {
                            node.earlierResponses.append(node.response)
                        }
                        node.response = markdown
                    }
                    if !trimmed.isEmpty {
                        node.toolAfterResponse = false
                        node.noteMessage(
                            markdown, at: Self.journalTime(record), toUser: PCodeNarration.isToUser(record: record))
                    }
                }
            case "ResponseEnd":
                node.noteResponseEnd(toolCalls: (record["tool_calls"] as? NSNumber)?.intValue ?? 0)
            case "steering":
                let text = ((record["prompt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { node.noteSteering(text, source: (record["source"] as? String) ?? "") }
            case "ToolStarted":
                let parentCall = (record["parent_call_id"] as? String) ?? ""
                if parentCall.isEmpty {
                    let callID = (record["call_id"] as? String) ?? ""
                    if callID.isEmpty || seenToolCallIDsByTurn[targetID, default: []].insert(callID).inserted {
                        node.toolCount += 1
                    }
                    node.noteToolCall()
                    if !node.response.isEmpty { node.toolAfterResponse = true }
                }
            case "ToolSummary":
                let parentCall = (record["parent_call_id"] as? String) ?? ""
                if parentCall.isEmpty, (record["failed"] as? Bool) == true {
                    node.failedToolCount += 1
                }
            case "EditCompleted":
                let parentCall = (record["parent_call_id"] as? String) ?? ""
                if parentCall.isEmpty {
                    node.editCount += 1
                    node.noteToolCall()
                    if !node.response.isEmpty { node.toolAfterResponse = true }
                }
            case "turn_completed":
                node.status = .completed
                node.endedAt = Self.journalTime(record)
            case "turn_failed":
                node.status = .failed
                node.endedAt = Self.journalTime(record)
            case "turn_cancelled":
                node.status = .cancelled
                node.endedAt = Self.journalTime(record)
            default:
                return
            }
            nodesByID[targetID] = node
        }
    }

    /// Append or update a synthetic in-flight turn node while a turn streams live
    /// (before the settled record is re-read from `transcript.jsonl`).
    mutating func upsertLiveTurn(
        id: String,
        parentID: String?,
        prompt: String,
        isSide: Bool,
        continuation: PCodeContinuationKind? = nil,
        source: String = ""
    ) {
        let continuationKind = isSide ? nil : continuation
        if var existing = nodesByID[id] {
            existing.prompt = prompt
            existing.status = .running
            existing.continuation = continuationKind != nil
            existing.continuationKind = continuationKind
            existing.startedByJob = !isSide && source == "job"
            nodesByID[id] = existing
            if !isSide { activeID = id }
            return
        }
        var node = PCodeConversationTurnNode(
            id: id,
            parentID: parentID,
            kind: isSide ? .aside : .turn,
            prompt: prompt,
            response: "",
            earlierResponses: [],
            status: .running,
            continuation: continuationKind != nil,
            continuationKind: continuationKind,
            isSide: isSide,
            toolCount: 0,
            failedToolCount: 0,
            editCount: 0,
            order: insertionOrder.count
        )
        node.startedByJob = !isSide && source == "job"
        insertionOrder.append(id)
        nodesByID[id] = node
        if !isSide {
            activeID = id
            recordingID = id
        }
    }

    mutating func updateLiveTurn(
        id: String,
        response: String? = nil,
        status: PCodeConversationTurnNode.Status? = nil,
        incrementTools: Bool = false,
        incrementFailedTools: Bool = false,
        incrementEdits: Bool = false
    ) {
        guard var node = nodesByID[id] else { return }
        if let response, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            node.response = response
            node.toolAfterResponse = false
        }
        if let status {
            node.status = status
        }
        if incrementTools { node.toolCount += 1 }
        if incrementFailedTools { node.failedToolCount += 1 }
        if incrementEdits { node.editCount += 1 }
        if (incrementTools || incrementEdits), !node.response.isEmpty { node.toolAfterResponse = true }
        nodesByID[id] = node
    }

    /// A journal record's `time` (ISO 8601 with microseconds, as Python's `isoformat` writes it).
    static func journalTime(_ record: [String: Any]) -> Date? {
        guard let raw = record["time"] as? String, !raw.isEmpty else { return nil }
        // `ISO8601DateFormatter` takes milliseconds at most: drop the fraction.
        var text = raw
        if let dot = text.firstIndex(of: ".") {
            let zone = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) ?? text.endIndex
            text.removeSubrange(dot..<zone)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    // MARK: - Journal Parsing

    /// Journal kinds that never affect the conversation tree, skipped before JSON parsing.
    private static let skippedKinds: Set<String> = [
        "TextDelta", "ThinkingDelta", "Thinking", "RunStatus", "PlanUpdated", "PlanPreview",
        "ChildText", "ChildPlan", "WorkerStatus", "CacheBust", "request", "response",
        "EditPreview", "CommandOutput", "shell_result", "note", "warning", "error",
    ]

    /// Parse a full `transcript.jsonl` buffer into a `PCodeConversationTree`.
    static func parse(journalData data: Data) -> PCodeConversationTree {
        var tree = PCodeConversationTree()
        var scan = 0
        while scan < data.count {
            let nl = data[scan...].firstIndex(of: 0x0A) ?? data.count
            let line = data[scan..<nl]
            scan = nl < data.count ? nl + 1 : data.count
            guard !line.isEmpty else { continue }
            if let kind = PCodeLiveTranscriptController.sniffJournalKind(line),
               skippedKinds.contains(kind) {
                continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }
            tree.consume(record: obj)
        }
        return tree
    }

    static func loadFromDisk(sessionID: String) -> PCodeConversationTree? {
        readJournal(sessionID: sessionID).map { parse(journalData: $0.data) }
    }

    /// Read `transcript.jsonl` safely (matching `preloadJournal`'s `O_NOFOLLOW` + UID checks),
    /// with the version of the file that was read.
    static func readJournal(
        sessionID: String, root: URL = PCodeSessionInfo.root
    ) -> (data: Data, stamp: PCodeJournalStamp)? {
        guard !sessionID.isEmpty, PCode.valid(sessionID, length: 1...64) else { return nil }
        let dir = root.appendingPathComponent(sessionID)
        let path = dir.appendingPathComponent("transcript.jsonl").path

        var dirStat = stat()
        guard Darwin.lstat(dir.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == Darwin.getuid()
        else { return nil }

        var fileStat = stat()
        guard Darwin.lstat(path, &fileStat) == 0,
              (fileStat.st_mode & S_IFMT) == S_IFREG,
              fileStat.st_uid == Darwin.getuid()
        else { return nil }

        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var fdStat = stat()
        guard Darwin.fstat(fd, &fdStat) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFREG,
              fdStat.st_uid == Darwin.getuid()
        else { return nil }

        let size = max(0, Int(fdStat.st_size))
        let stamp = PCodeJournalStamp(stat: fdStat)
        guard size > 0 else { return (Data(), stamp) }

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
        return (data, stamp)
    }

    // MARK: - Flattened Outline Projection

    /// Depth-first flattened rows for the Tree Inspector tab.
    ///
    /// Matches Python's `ConversationTree.rows()` nesting rules: linear continuations stay
    /// aligned at the same indent level, and only actual forks (or `/btw` side branches) add
    /// a visual rail column.
    func flattenedRows(
        collapsedBranchRoots: Set<String> = [],
        includeAsides: Bool = true,
        includeCompactions: Bool = true,
        activeBranchOnly: Bool = false,
        searchQuery: String = ""
    ) -> [PCodeConversationTreeRow] {
        guard !nodesByID.isEmpty else { return [] }
        let activeSet = activePathSet()
        let allChildren = childrenByParent()
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func isVisible(_ node: PCodeConversationTurnNode) -> Bool {
            if activeBranchOnly && !activeSet.contains(node.id) { return false }
            if !includeAsides && node.kind == .aside { return false }
            if !includeCompactions && node.kind == .compaction { return false }
            return true
        }

        // Collect nearest visible descendants under `parentID`, splicing through hidden nodes
        // (so hiding Compactions or /btw never prunes turns that come after them).
        func visibleChildren(of parentID: String?) -> [PCodeConversationTurnNode] {
            var result: [PCodeConversationTurnNode] = []
            var seen: Set<String> = []
            func collect(from pid: String?) {
                for child in allChildren[pid] ?? [] {
                    guard seen.insert(child.id).inserted else { continue }
                    if isVisible(child) {
                        result.append(child)
                    } else if !activeBranchOnly || activeSet.contains(child.id) {
                        collect(from: child.id)
                    }
                }
            }
            collect(from: parentID)
            return result
        }

        // Count visible descendants under any node (for collapsed branch badges).
        var descendantCountCache: [String: Int] = [:]
        func countDescendants(of nodeID: String, visited: inout Set<String>) -> Int {
            if let cached = descendantCountCache[nodeID] { return cached }
            guard !visited.contains(nodeID) else { return 0 }
            visited.insert(nodeID)
            var total = 0
            for child in visibleChildren(of: nodeID) {
                total += 1 + countDescendants(of: child.id, visited: &visited)
            }
            descendantCountCache[nodeID] = total
            return total
        }

        func tone(of node: PCodeConversationTurnNode) -> PCodeConversationTreeRow.RailTone {
            if activeSet.contains(node.id) { return .active }
            if node.kind == .aside { return .aside }
            return .inactive
        }

        func dominantTone(of slice: ArraySlice<PCodeConversationTurnNode>) -> PCodeConversationTreeRow.RailTone? {
            guard !slice.isEmpty else { return nil }
            if slice.contains(where: { activeSet.contains($0.id) }) { return .active }
            if slice.allSatisfy({ $0.kind == .aside }) { return .aside }
            return .inactive
        }

        /// Pick the single child (if any) that continues straight down the parent's lane.
        /// All other children peel off to `lane + 1` immediately beneath the parent so
        /// the active spine stays unbroken on lane 0 and every fork/aside visibly branches
        /// right out of its parent.
        func pickInLaneChild(
            from kids: [PCodeConversationTurnNode],
            parent: PCodeConversationTurnNode?
        ) -> PCodeConversationTurnNode? {
            guard !kids.isEmpty else { return nil }
            if let activeChild = kids.first(where: { activeSet.contains($0.id) }) {
                return activeChild
            }
            // If the parent is on the active path (i.e. it is HEAD, or Conversation start
            // when activeID == nil), none of its children continue the active spine, so all
            // children peel off to lane + 1 as inactive/aside branches.
            if parent == nil || activeSet.contains(parent!.id) {
                return nil
            }
            // On an inactive branch: a `/btw` thread's follow-ups stay in-line; otherwise
            // the last non-side child continues in-line and earlier forks / `/btw`s peel off.
            if parent?.isSide == true {
                return kids.last
            }
            return kids.last(where: { !$0.isSide })
        }

        func orderChildren(
            _ kids: [PCodeConversationTurnNode],
            inLaneChild: PCodeConversationTurnNode?
        ) -> [PCodeConversationTurnNode] {
            guard let inLaneChild else { return kids }
            var ordered = kids.filter { $0.id != inLaneChild.id }
            ordered.append(inLaneChild)
            return ordered
        }

        var rows: [PCodeConversationTreeRow] = []
        var visited: Set<String> = []

        func walk(
            node: PCodeConversationTurnNode,
            turnDepth: Int,
            parentTurnNumber: Int?,
            parentKind: PCodeConversationTurnNode.Kind?,
            indentLevel: Int,
            ancestorRails: [PCodeConversationTreeRow.RailSegment],
            ownRail: PCodeConversationTreeRow.RailSegment?,
            incomingLaneTone: PCodeConversationTreeRow.RailTone?,
            isForkChild: Bool,
            isLastSibling: Bool,
            nextAncestorRailForSubtree: PCodeConversationTreeRow.RailSegment?,
            parentOnActivePath: Bool
        ) {
            guard !visited.contains(node.id) else { return }
            visited.insert(node.id)

            let onActive = activeSet.contains(node.id)
            let isHead = (node.id == activeID)
            let isInactiveBranchRoot = !onActive && parentOnActivePath
            var descVisited: Set<String> = []
            let descendants = countDescendants(of: node.id, visited: &descVisited)
            let isCollapsible = isInactiveBranchRoot && descendants > 0 && trimmedQuery.isEmpty
            let isCollapsed = isCollapsible && collapsedBranchRoots.contains(node.id)

            let kids = visibleChildren(of: node.id)
            let inLaneChild = pickInLaneChild(from: kids, parent: node)
            let orderedKids = orderChildren(kids, inLaneChild: inLaneChild)
            let outgoingTone = isCollapsed ? nil : dominantTone(of: orderedKids[...])

            var rails = ancestorRails
            if let ownRail {
                rails.append(ownRail)
            }

            let row = PCodeConversationTreeRow(
                id: node.id,
                node: node,
                turnNumber: turnDepth,
                parentTurnNumber: parentTurnNumber,
                parentKind: parentKind,
                isOnActivePath: onActive,
                isActiveHead: isHead,
                indentLevel: indentLevel,
                railColumns: rails,
                incomingLaneTone: incomingLaneTone,
                outgoingLaneTone: outgoingTone,
                visibleChildCount: kids.count,
                isForkChild: isForkChild,
                isLastSibling: isLastSibling,
                collapsedDescendantCount: isCollapsed ? descendants : 0,
                isCollapsibleBranchRoot: isCollapsible,
                isCollapsed: isCollapsed
            )
            rows.append(row)

            if isCollapsed { return }

            var childBaseRails = ancestorRails
            if let nextAncestorRailForSubtree {
                childBaseRails.append(nextAncestorRailForSubtree)
            }

            for (index, child) in orderedKids.enumerated() {
                let isPeeled = (child.id != inLaneChild?.id)
                let followingTone = dominantTone(of: orderedKids[(index + 1)...])
                let childTone = tone(of: child)
                if isPeeled {
                    let trunkAbove = dominantTone(of: orderedKids[index...]) ?? childTone
                    let branchRail: PCodeConversationTreeRow.RailSegment = .branch(
                        trunkAbove: trunkAbove,
                        trunkBelow: followingTone,
                        arm: childTone
                    )
                    let subtreeRail: PCodeConversationTreeRow.RailSegment = followingTone.map { .vertical(tone: $0) } ?? .empty
                    walk(
                        node: child,
                        turnDepth: turnDepth + 1,
                        parentTurnNumber: turnDepth,
                        parentKind: node.kind,
                        indentLevel: indentLevel + 1,
                        ancestorRails: childBaseRails,
                        ownRail: branchRail,
                        incomingLaneTone: nil,
                        isForkChild: true,
                        isLastSibling: followingTone == nil,
                        nextAncestorRailForSubtree: subtreeRail,
                        parentOnActivePath: onActive
                    )
                } else {
                    walk(
                        node: child,
                        turnDepth: turnDepth + 1,
                        parentTurnNumber: turnDepth,
                        parentKind: node.kind,
                        indentLevel: indentLevel,
                        ancestorRails: childBaseRails,
                        ownRail: nil,
                        incomingLaneTone: childTone,
                        isForkChild: false,
                        isLastSibling: true,
                        nextAncestorRailForSubtree: nil,
                        parentOnActivePath: onActive
                    )
                }
            }
        }

        let roots = visibleChildren(of: nil)
        let inLaneRoot = pickInLaneChild(from: roots, parent: nil)
        let orderedRoots = orderChildren(roots, inLaneChild: inLaneRoot)
        for (index, root) in orderedRoots.enumerated() {
            let isPeeled = (root.id != inLaneRoot?.id)
            let followingTone = dominantTone(of: orderedRoots[(index + 1)...])
            let rootTone = tone(of: root)
            if isPeeled {
                let trunkAbove = dominantTone(of: orderedRoots[index...]) ?? rootTone
                let branchRail: PCodeConversationTreeRow.RailSegment = .branch(
                    trunkAbove: trunkAbove,
                    trunkBelow: followingTone,
                    arm: rootTone
                )
                let subtreeRail: PCodeConversationTreeRow.RailSegment = followingTone.map { .vertical(tone: $0) } ?? .empty
                walk(
                    node: root,
                    turnDepth: 1,
                    parentTurnNumber: nil,
                    parentKind: nil,
                    indentLevel: 1,
                    ancestorRails: [],
                    ownRail: branchRail,
                    incomingLaneTone: nil,
                    isForkChild: true,
                    isLastSibling: followingTone == nil,
                    nextAncestorRailForSubtree: subtreeRail,
                    parentOnActivePath: true
                )
            } else {
                walk(
                    node: root,
                    turnDepth: 1,
                    parentTurnNumber: nil,
                    parentKind: nil,
                    indentLevel: 0,
                    ancestorRails: [],
                    ownRail: nil,
                    incomingLaneTone: rootTone,
                    isForkChild: false,
                    isLastSibling: true,
                    nextAncestorRailForSubtree: nil,
                    parentOnActivePath: true
                )
            }
        }

        if !trimmedQuery.isEmpty {
            rows = rows.compactMap { row in
                let matches = row.node.prompt.lowercased().contains(trimmedQuery)
                    || row.node.response.lowercased().contains(trimmedQuery)
                    || row.node.id.lowercased().contains(trimmedQuery)
                guard matches else { return nil }
                return PCodeConversationTreeRow(
                    id: row.id,
                    node: row.node,
                    turnNumber: row.turnNumber,
                    parentTurnNumber: row.parentTurnNumber,
                    parentKind: row.parentKind,
                    isOnActivePath: row.isOnActivePath,
                    isActiveHead: row.isActiveHead,
                    indentLevel: 0,
                    railColumns: [],
                    incomingLaneTone: nil,
                    outgoingLaneTone: nil,
                    visibleChildCount: row.visibleChildCount,
                    isForkChild: row.isForkChild,
                    isLastSibling: row.isLastSibling,
                    collapsedDescendantCount: 0,
                    isCollapsibleBranchRoot: false,
                    isCollapsed: false
                )
            }
        }
        return rows
    }
}

// MARK: - Live Per-Session Store

/// Per-session observable store holding the full `PCodeConversationTree` (all branches),
/// synchronized from `transcript.jsonl` on disk and live `PCodeHostEvent` notifications.
@MainActor
final class PCodeConversationTreeStore: ObservableObject {
    @Published private(set) var tree = PCodeConversationTree()
    /// Turn ID currently visible near the top/focus of the native transcript (scroll-spy).
    @Published var visibleTurnID: String?
    /// True while the host reports an active/running turn (mutating tree actions are disabled).
    @Published private(set) var isBusy: Bool = false
    /// True while a transcript-initiated `navigate_tree` RPC is in flight (prevents duplicate submissions).
    var isNavigatingTree: Bool = false

    /// Called whenever the active branch's non-compaction turn IDs update, so the native
    /// transcript can backfill `turnID` on live-streamed prompt rows.
    var onActivePromptTurnIDsChanged: (([String]) -> Void)?
    /// Called whenever tree topology or busy state updates, so the native transcript stays
    /// synced with sibling branch badges, HEAD state, and disabled states.
    var onTreeSnapshotChanged: ((PCodeTranscriptTreeSnapshot) -> Void)?

    @Published private(set) var sessionID: String?
    private var reloadGeneration: UInt64 = 0
    private var liveTurnCounter: Int = 0
    private var activeLiveTurnID: String?
    private var isReplayingHistory: Bool = false

    init(sessionID: String? = nil) {
        self.sessionID = sessionID
        if let sessionID, !sessionID.isEmpty {
            reloadFromDisk(sessionID: sessionID)
        }
    }

    func setSessionID(_ newID: String?) {
        let normalized = (newID?.isEmpty == false) ? newID : nil
        guard normalized != sessionID else { return }
        guard let normalized else {
            reset()
            return
        }
        sessionID = normalized
        tree = PCodeConversationTree()
        visibleTurnID = nil
        notifyTreeStateChanged()
        reloadFromDisk(sessionID: normalized)
    }

    func reset() {
        reloadGeneration &+= 1
        sessionID = nil
        activeLiveTurnID = nil
        tree = PCodeConversationTree()
        visibleTurnID = nil
        notifyTreeStateChanged()
    }

    func currentTranscriptSnapshot() -> PCodeTranscriptTreeSnapshot {
        let path = tree.activePath()
        var activePromptIDs: [String] = []
        var continuationsByPrompt: [String: [String]] = [:]
        var currentPromptID: String?
        for id in path {
            guard let node = tree.nodesByID[id] else { continue }
            if node.kind == .compaction {
                currentPromptID = nil
                continue
            }
            guard !node.isSyntheticLive else { continue }
            if node.continuation {
                if let owner = currentPromptID {
                    continuationsByPrompt[owner, default: []].append(id)
                }
            } else {
                activePromptIDs.append(id)
                currentPromptID = id
            }
        }
        let headTurnID: String?
        if let activeID = tree.activeID,
           let headNode = tree.nodesByID[activeID],
           !headNode.isSyntheticLive
        {
            headTurnID = activeID
        } else {
            headTurnID = path.last { id in
                guard let node = tree.nodesByID[id] else { return false }
                return node.kind != .compaction && !node.isSyntheticLive
            }
        }
        return PCodeTranscriptTreeSnapshot(
            activePromptTurnIDs: activePromptIDs,
            continuationsByPromptTurnID: continuationsByPrompt,
            activeHeadTurnID: headTurnID,
            siblingInfoByTurnID: tree.activeTurnSiblingInfoByID(),
            turnNumberByID: tree.activeTurnNumberByID(),
            isBusy: isBusy)
    }

    private func notifyTreeStateChanged() {
        let snapshot = currentTranscriptSnapshot()
        if !snapshot.activePromptTurnIDs.isEmpty {
            onActivePromptTurnIDsChanged?(snapshot.activePromptTurnIDs)
        }
        onTreeSnapshotChanged?(snapshot)
    }

    func reloadFromDisk(sessionID overrideID: String? = nil) {
        let targetID = overrideID ?? sessionID
        guard let targetID, !targetID.isEmpty else { return }
        sessionID = targetID
        reloadGeneration &+= 1
        let gen = reloadGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let parsed = PCodeConversationTree.loadFromDisk(sessionID: targetID) else { return }
            DispatchQueue.main.async {
                guard let self, self.reloadGeneration == gen else { return }
                var next = parsed
                // Reconcile an in-flight synthetic live turn against what Python already synced to disk:
                // if disk already has the real UUID for this running turn, adopt it instead of duplicating.
                if let liveID = self.activeLiveTurnID,
                   let liveNode = self.tree.nodesByID[liveID],
                   liveNode.isSyntheticLive
                {
                    if let diskActiveID = next.activeID,
                       let diskNode = next.nodesByID[diskActiveID],
                       !liveNode.isSide,
                       diskActiveID != liveNode.parentID,
                       self.tree.nodesByID[diskActiveID] == nil,
                       (diskNode.prompt == liveNode.prompt
                           || (liveNode.continuation && diskNode.continuation)
                           || (self.isBusy && diskNode.status == .interrupted))
                    {
                        self.activeLiveTurnID = diskActiveID
                        next.updateLiveTurn(
                            id: diskActiveID,
                            response: liveNode.response.isEmpty ? nil : liveNode.response,
                            status: self.isBusy ? .running : diskNode.status
                        )
                    } else if next.nodesByID[liveID] == nil {
                        next.upsertLiveTurn(
                            id: liveID,
                            parentID: next.activeID,
                            prompt: liveNode.prompt,
                            isSide: liveNode.isSide,
                            continuation: liveNode.continuationKind,
                            source: liveNode.startedByJob ? "job" : ""
                        )
                        next.updateLiveTurn(
                            id: liveID,
                            response: liveNode.response.isEmpty ? nil : liveNode.response,
                            status: .running
                        )
                    }
                }
                if next != self.tree {
                    self.tree = next
                }
                self.notifyTreeStateChanged()
            }
        }
    }

    /// Fold one host event into the live tree store.
    func apply(_ event: PCodeHostEvent) {
        switch event {
        case .conversationReset:
            reset()

        case .sessionChanged(let newID):
            if !newID.isEmpty {
                if newID != sessionID {
                    setSessionID(newID)
                } else {
                    // `/compact` emits `session_changed` with the same ID after writing a checkpoint.
                    reloadFromDisk(sessionID: newID)
                }
            }

        case .sessionState(let delta):
            if let busy = delta.busy, isBusy != busy {
                isBusy = busy
                notifyTreeStateChanged()
            }

        case .history(let events):
            // `history` carries only the active branch, so re-read `transcript.jsonl` to get
            // all branches; if disk isn't available yet (e.g. unit tests), fold the history
            // events directly as a fallback.
            isReplayingHistory = true
            defer { isReplayingHistory = false }
            activeLiveTurnID = nil
            if let sid = sessionID, !sid.isEmpty {
                reloadFromDisk(sessionID: sid)
            }
            if tree.isEmpty, !events.isEmpty {
                var fallback = PCodeConversationTree()
                var currentID: String?
                var seq = 0
                for item in events {
                    switch item {
                    case .turnStarted(let prompt, let isSide, let runID, let continuation, let source):
                        seq += 1
                        let id = runID.isEmpty ? "history-turn-\(seq)" : runID
                        fallback.upsertLiveTurn(
                            id: id,
                            parentID: fallback.activeID,
                            prompt: prompt,
                            isSide: isSide,
                            continuation: continuation,
                            source: source)
                        currentID = id
                    case .message(let markdown, _):
                        if let currentID {
                            fallback.updateLiveTurn(id: currentID, response: markdown)
                        }
                    case .toolStarted(_, let parentCallID, _, _, _, _, _, _, _, _, _, _, _, _):
                        if parentCallID.isEmpty, let currentID {
                            fallback.updateLiveTurn(id: currentID, incrementTools: true)
                        }
                    case .toolSummary(_, let parentCallID, _, _, _, let failed, _, _, _, _, _, _, _, _, _, _, _):
                        if parentCallID.isEmpty, failed, let currentID {
                            fallback.updateLiveTurn(id: currentID, incrementFailedTools: true)
                        }
                    case .editCompleted(_, let parentCallID, _, _, _, _, _, _):
                        if parentCallID.isEmpty, let currentID {
                            fallback.updateLiveTurn(id: currentID, incrementEdits: true)
                        }
                    case .turnEnded(let status, _):
                        if let currentID {
                            let mapped: PCodeConversationTurnNode.Status
                            switch status {
                            case .complete: mapped = .completed
                            case .failed: mapped = .failed
                            case .cancelled: mapped = .cancelled
                            case .interrupted: mapped = .interrupted
                            case .running: mapped = .running
                            }
                            fallback.updateLiveTurn(id: currentID, status: mapped)
                        }
                    default:
                        break
                    }
                }
                tree = fallback
                notifyTreeStateChanged()
            }

        case .turnStarted(let prompt, let isSide, let runID, let continuation, let source):
            let id: String
            if !runID.isEmpty {
                id = runID
            } else {
                liveTurnCounter += 1
                id = "__live_turn_\(liveTurnCounter)"
            }
            activeLiveTurnID = id
            var next = tree
            next.upsertLiveTurn(
                id: id,
                parentID: next.activeID,
                prompt: prompt,
                isSide: isSide,
                continuation: continuation,
                source: source)
            tree = next
            notifyTreeStateChanged()

        case .message(let markdown, _):
            guard let id = activeLiveTurnID ?? tree.activeID else { return }
            var next = tree
            next.updateLiveTurn(id: id, response: markdown)
            tree = next

        case .toolStarted(_, let parentCallID, _, _, _, _, _, _, _, _, _, _, _, _):
            guard parentCallID.isEmpty, let id = activeLiveTurnID ?? tree.activeID else { return }
            var next = tree
            next.updateLiveTurn(id: id, incrementTools: true)
            tree = next

        case .toolSummary(_, let parentCallID, _, _, _, let failed, _, _, _, _, _, _, _, _, _, _, _):
            guard parentCallID.isEmpty, failed, let id = activeLiveTurnID ?? tree.activeID else { return }
            var next = tree
            next.updateLiveTurn(id: id, incrementFailedTools: true)
            tree = next

        case .editCompleted(_, let parentCallID, _, _, _, _, _, _):
            guard parentCallID.isEmpty, let id = activeLiveTurnID ?? tree.activeID else { return }
            var next = tree
            next.updateLiveTurn(id: id, incrementEdits: true)
            tree = next

        case .turnEnded(let status, _):
            let finishedID = activeLiveTurnID ?? tree.activeID
            activeLiveTurnID = nil
            if let finishedID {
                let mapped: PCodeConversationTurnNode.Status
                switch status {
                case .complete: mapped = .completed
                case .failed: mapped = .failed
                case .cancelled: mapped = .cancelled
                case .interrupted: mapped = .interrupted
                case .running: mapped = .running
                }
                var next = tree
                next.updateLiveTurn(id: finishedID, status: mapped)
                tree = next
            }
            if !isReplayingHistory, let sid = sessionID, !sid.isEmpty {
                reloadFromDisk(sessionID: sid)
            } else {
                notifyTreeStateChanged()
            }

        default:
            break
        }
    }
}
