import AppKit
import Combine
import Markdown
import QuartzCore
import QuickLookUI
import SwiftUI

/// One model thinking block: streamed text plus how long it took once settled.
struct ThinkingPayload: Equatable {
    var text: String
    /// True while `ThinkingDelta`s are still arriving.
    var isStreaming: Bool = false
    /// Seconds the block took; nil for older transcripts that never recorded it.
    var elapsedSeconds: Double?
    /// Set on the line that stands for several titled steps, of which this is the latest.
    var steps: ThinkingSteps?

    /// The title of a thought that is nothing else (`**Checking the tests**`), as some models
    /// write one per step: a caption for the calls that follow. Told by the text, not the
    /// model, and only by an explicit heading or strong span, so short sentences and richer
    /// Markdown stay thoughts.
    var caption: String? {
        // Asked on every delta: turn long thoughts away before reading them.
        guard text.utf8.count <= 400 else { return nil }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("**") || text.hasPrefix("__") || text.hasPrefix("#"),
              !text.contains(where: \.isNewline) else { return nil }
        if let title = Self.openTitle(text) { return title }
        let blocks = Array(Document(parsing: text).children)
        guard blocks.count == 1, let block = blocks.first else { return nil }
        let title: any Markup
        if let heading = block as? Heading {
            title = heading
        } else if block is Paragraph, block.childCount == 1, let strong = Array(block.children).first as? Strong {
            title = strong
        } else {
            return nil
        }
        guard title.childCount == 1, let label = Array(title.children).first as? Markdown.Text,
              label.string.count <= Self.maxCaptionLength else { return nil }
        return label.string
    }

    private static let maxCaptionLength = 96

    /// A strong span still arriving, or cut off there (`**Checking the`), so a title is set as
    /// one from its first word instead of showing its asterisks and then changing size.
    private static func openTitle(_ text: String) -> String? {
        guard text.hasPrefix("**") else { return nil }
        var title = text.dropFirst(2)
        // Every projection asks again, so plain titles never reach the Markdown parser.
        if title.count > 2, title.hasSuffix("**"), !title.contains(where: { "_\\&<".contains($0) }),
           title.first != " ", title.dropLast(2).last != " " { title = title.dropLast(2) }
        if title.hasSuffix("*"), !title.hasSuffix("**") { title = title.dropLast() }
        guard !title.contains(where: { "*`[".contains($0) }), title.count <= maxCaptionLength else { return nil }
        return String(title)
    }
}

/// One flat, virtualized row in `TranscriptView`.
struct TranscriptItem: Identifiable, Equatable {
    enum Kind: String {
        case prompt
        case prose
        case codeBlock
        /// A code block drawn as a chart or a comparison (`TranscriptFigure`).
        case figure
        case table
        case tool
        case toolGroup
        case diff
        case thinking
        case note
        case status
        case continuation
        /// Where a fork's copied conversation ends (`ForkOrigin`).
        case fork
        case answerActions
        case narration
        /// What is below a prompt being edited, folded away (`EditFold`).
        case editFold
    }

    enum Payload: Equatable {
        case prompt(label: String, text: String, isSide: Bool)
        case prose(
            markdown: String,
            referenceDefinitions: String,
            copyMarkdown: String?,
            showCopyButton: Bool = false,
            indent: MarkdownIndent = .none,
            quoteCopyText: String? = nil)
        case codeBlock(
            language: String?,
            code: String,
            fullCopyCode: String,
            showHeader: Bool,
            groupID: String?,
            indent: MarkdownIndent = .none)
        case table(MarkdownTable)
        case tool(PeekToolCall, isExpanded: Bool)
        case toolGroup(ToolGroupPayload)
        case diff(DiffPayload, isExpanded: Bool)
        case thinking(ThinkingPayload)
        case note(text: String, tone: NoteTone)
        case status(PeekTurn.Status)
        case continuation(ContinuationKind)
        case fork(ForkOrigin)
        case answerActions(copyMarkdown: String)
        case narration(NarrationPayload)
        case editFold(EditFoldMark)
    }

    let id: String
    let payload: Payload
    let spacingAfter: CGFloat
    /// Monotonic revision bumped when an item's payload mutates in place (e.g. expand/upsert).
    let revision: UInt64
    /// Flattened nesting depth (e.g. `1` for sub-agent tool/edit calls under `parent_call_id`).
    let depth: Int
    /// Optional conversation turn ID (`run_id`) anchoring prompt rows to `ConversationTree`.
    let turnID: String?
    /// True for main conversation turn prompts (eligible for `reconcilePromptTurnIDs`);
    /// false for side prompts, steering/`!command` prompts, and local pre-attach stand-ins.
    let isMainTurnPrompt: Bool
    /// Origin of this prompt (`""` for user, `"side"` for `/btw`, `"conductor"` for Conductor,
    /// `"job"` for a finished background job, `"handback"` for the GUI Sandbox's apps, `"schedule"` for a scheduled follow-up).
    let promptSource: String
    /// True when this main-thread prompt or steering message originated from a side thread
    /// (tinted like a side thread with a "From side thread" header while keeping main-turn actions).
    var fromSide: Bool { PromptOrigin(promptSource).kind == "side" }

    static func promptLabel(forSource source: String) -> String {
        let origin = PromptOrigin(source)
        switch origin.kind {
        case "side": return "From side thread"
        case "conductor": return origin.id.isEmpty ? "From Conductor" : "From session \(origin.id.prefix(8))"
        // pcode wrote this prompt, not the user: label it so it never reads as theirs.
        case "job": return "Job finished"
        case "handback": return "App handed back"
        case "schedule": return "Scheduled follow-up"
        case "worker": return "Worker report"
        case "worker_question": return "Worker question"
        case "worker_message": return "Message to worker"
        default: return ""
        }
    }

    static func usesMarkdown(forSource raw: String) -> Bool {
        let source = PromptOrigin(raw).kind
        return source == "side" || source == "conductor" || source == "worker"
            || source == "worker_question" || source == "worker_message"
    }

    var hasWorkerPrompt: Bool {
        if case .tool(let call, _) = payload { return call.workerPrompt != nil && !call.failed }
        return promptSource == "worker" || promptSource == "worker_question" || promptSource == "worker_message"
    }

    private static let workerReportPrefix = "worker-report-"

    /// The row of the delegation whose report this is.
    var reportingRowID: String? {
        guard id.hasPrefix(Self.workerReportPrefix) else { return nil }
        return String(id.dropFirst(Self.workerReportPrefix.count))
    }

    /// The line of its own a worker's question, message or report gets.
    private func exchangeRow(for prompt: WorkerPrompt) -> Self {
        Self(
            id: prompt.source == "worker" ? Self.workerReportPrefix + id : id,
            payload: .prompt(label: Self.promptLabel(forSource: prompt.source), text: prompt.text, isSide: false),
            spacingAfter: 12, revision: revision, isMainTurnPrompt: false, promptSource: prompt.source)
    }

    /// The report of the sub-agent whose row this is, as a line of its own.
    var workerReportRow: Self? {
        guard case .tool(let call, _) = payload, !call.failed,
              let prompt = call.workerPrompt, prompt.source == "worker" else { return nil }
        return exchangeRow(for: prompt)
    }

    /// Leave raw tool rows intact for inspectors, updates by call ID and replay.
    /// Questions should be visible even when the delegate's child tools are folded.
    /// Keep its whole child block contiguous, then show questions before the report.
    static func projectWorkerPrompts(in items: [Self]) -> [Self] {
        guard items.contains(where: \.hasWorkerPrompt) else { return items }
        var output: [Self] = []
        var indexByID: [String: Int] = [:]
        for (index, item) in items.enumerated() { indexByID[item.id] = index }
        var arrivals: [Int: [Self]] = [:]
        var pending: [Self] = []
        var pendingReports: [Self] = []
        // Consecutive exchanges read as one list, with normal spacing after the last.
        func appendExchange(_ row: Self) {
            if let last = output.last, last.kind == .prompt, last.hasWorkerPrompt {
                output[output.count - 1] = last.withSpacingAfter(2)
            }
            output.append(row)
        }
        // A report that came back with nothing said since its delegation: the sub-agent's own
        // row shows it (`ToolCardView.agentStatusText`), so it needs no line of its own. An
        // anchor that is gone proves nothing: a line already on screen must not vanish with it.
        // Where such rows share one line, the grouping pass adds the report under it (`isAgentReceipt`).
        func isShownByItsRow(_ prompt: WorkerPrompt, at index: Int) -> Bool {
            guard prompt.source == "worker", items[index].depth == 0 else { return false }
            guard let id = prompt.afterItemID else { return true }
            guard let anchor = indexByID[id] else { return false }
            return anchor <= index || items[(index + 1)...anchor].allSatisfy { item in
                // Thoughts can be hidden, so they don't count as something said.
                if item.depth > 0 || item.kind == .thinking { return true }
                if case .tool(let call, _) = item.payload { return call.isDelegate }
                return false
            }
        }
        for (index, item) in items.enumerated() {
            if case .tool(let call, _) = item.payload, !call.failed, let prompt = call.workerPrompt {
                let isReport = prompt.source == "worker"
                let row = item.exchangeRow(for: prompt)
                if isReport { output.append(item) }
                let anchor = prompt.afterItemID.flatMap { indexByID[$0] } ?? index
                if !isShownByItsRow(prompt, at: index) {
                    arrivals[max(index, anchor), default: []].append(row)
                }
            } else {
                output.append(item)
            }
            for row in arrivals.removeValue(forKey: index) ?? [] {
                if row.promptSource == "worker" { pendingReports.append(row) }
                else if row.promptSource == "worker_message" { appendExchange(row) }
                else { pending.append(row) }
            }
            if index + 1 == items.count || items[index + 1].depth == 0 {
                pending.forEach(appendExchange)
                pendingReports.forEach(appendExchange)
                pending.removeAll(keepingCapacity: true)
                pendingReports.removeAll(keepingCapacity: true)
            }
        }
        return output
    }

    /// The chart or comparison this fenced block describes; one long enough to be split isn't.
    var figure: TranscriptFigure? {
        guard case .codeBlock(let language, let code, let fullCode, let showHeader, _, let indent) = payload,
              showHeader, indent.quoteDepth == 0, code.utf8.count == (fullCode ?? code).utf8.count else { return nil }
        return .of(language: language, code: code)
    }

    var kind: Kind {
        switch payload {
        case .prompt: return .prompt
        case .prose: return .prose
        case .codeBlock: return figure == nil ? .codeBlock : .figure
        case .table: return .table
        case .tool: return .tool
        case .toolGroup: return .toolGroup
        case .diff: return .diff
        case .thinking: return .thinking
        case .note: return .note
        case .status: return .status
        case .continuation: return .continuation
        case .fork: return .fork
        case .answerActions: return .answerActions
        case .narration: return .narration
        case .editFold: return .editFold
        }
    }

    /// Whether a thought that is a title still has no words; nil for every other row.
    var isWordlessTitle: Bool? {
        if case .thinking(let thinking) = payload { return thinking.caption?.isEmpty }
        return nil
    }

    var isStreamingThought: Bool {
        if case .thinking(let thinking) = payload { return thinking.isStreaming }
        return false
    }

    var isProjectionOnly: Bool {
        switch payload {
        case .toolGroup, .narration, .editFold: return true
        case .thinking(let thinking): return thinking.steps != nil
        case .note(_, let tone): return tone.isProjected
        default: return false
        }
    }

    /// How far each level of sub-agent nesting shifts a row right.
    static let depthIndent: CGFloat = 16

    /// Points the row is shifted right: sub-agent nesting plus, for a code card split out of a
    /// list item or quote, that container's content column.
    func leadingIndent(typography: TypographySnapshot) -> CGFloat {
        var indent = CGFloat(depth) * Self.depthIndent
        if let markdownIndent = codeBlockMarkdownIndent {
            indent += markdownIndent.leadingInset(typography: typography)
        }
        return indent
    }

    /// List/quote nesting of a code card split out of its container (`nil` for other rows).
    var codeBlockMarkdownIndent: MarkdownIndent? {
        if case .codeBlock(_, _, _, _, _, let markdownIndent) = payload {
            return markdownIndent
        }
        return nil
    }

    /// Whether the row may grow past the prose measure into the wide column when its
    /// content needs the room (code, tables, top-level diffs and figures). Everything else,
    /// tool cards included, keeps the reading measure so the column's right edge stays even.
    /// A diff or figure listed inside an expanded tool group or sub-agent (depth > 0) stays
    /// inside the group's frame like its shell siblings.
    var usesWideMeasure: Bool {
        switch kind {
        case .codeBlock, .table: return true
        case .diff, .figure: return depth == 0
        case .prompt, .prose, .thinking, .note, .status, .continuation, .fork, .answerActions, .tool, .toolGroup, .narration, .editFold: return false
        }
    }

    /// Group ID shared across contiguous >200-line chunks of the same fenced code block.
    var codeBlockGroupID: String? {
        if case .codeBlock(_, _, _, _, let groupID, _) = payload {
            return groupID
        }
        return nil
    }

    /// Plain-text fallback representation (used for height estimates).
    var plainText: String {
        switch payload {
        case .prompt(let label, let text, _):
            return label.isEmpty ? text : "\(label)\n\(text)"
        case .prose(let markdown, _, _, _, _, _):
            return markdown
        case .codeBlock(_, let code, _, _, _, _):
            return code
        case .table(let table):
            return table.plainText
        case .tool(let call, _):
            let summary = call.collapsedSummaryText
            return summary.isEmpty ? call.displayName : "\(call.displayName) \(summary)"
        case .toolGroup(let group):
            return group.plainSummaryText
        case .diff(let diff, let isExpanded):
            return isExpanded ? "\(diff.path)\n\(diff.patch)" : DiffCardView.summaryLine(for: diff)
        case .thinking(let thinking):
            return thinking.text
        case .note(let text, _):
            return text
        case .status(let status):
            return StatusRowView.displayLabel(for: status)
        case .continuation(let kind):
            return kind.label
        case .fork(let mark):
            return mark.label
        case .editFold, .answerActions:
            return ""
        case .narration(let note):
            return note.isExpanded ? "" : note.excerpt
        }
    }

    init(
        id: String,
        payload: Payload,
        spacingAfter: CGFloat = 8,
        revision: UInt64 = 0,
        depth: Int = 0,
        turnID: String? = nil,
        isMainTurnPrompt: Bool = true,
        fromSide: Bool = false,
        promptSource: String = ""
    ) {
        self.id = id
        self.payload = payload
        self.spacingAfter = spacingAfter
        self.revision = revision
        self.depth = max(0, depth)
        self.turnID = turnID
        let resolvedSource = promptSource.isEmpty ? (fromSide ? "side" : "") : promptSource
        if case .prompt(_, _, let isSide) = payload {
            self.isMainTurnPrompt = isMainTurnPrompt && !isSide
            self.promptSource = isSide ? "" : resolvedSource
        } else {
            self.isMainTurnPrompt = false
            self.promptSource = ""
        }
    }

    /// Convenience initializer used by unit tests and simple synthetic items.
    init(
        id: String,
        kind: Kind,
        plainText: String,
        secondaryText: String = "",
        isSidePrompt: Bool = false,
        isFailed: Bool = false,
        elapsedText: String? = nil,
        spacingAfter: CGFloat = 8
    ) {
        self.id = id
        self.spacingAfter = spacingAfter
        self.revision = 0
        switch kind {
        case .prompt:
            self.payload = .prompt(
                label: secondaryText.isEmpty ? (isSidePrompt ? "/btw" : "") : secondaryText,
                text: plainText,
                isSide: isSidePrompt)
        case .prose:
            self.payload = .prose(markdown: plainText, referenceDefinitions: "", copyMarkdown: nil)
        case .codeBlock, .figure:
            self.payload = .codeBlock(
                language: secondaryText.isEmpty ? nil : secondaryText,
                code: plainText,
                fullCopyCode: plainText,
                showHeader: true,
                groupID: nil)
        case .table:
            let cell = MarkdownTableCell(markdown: plainText, plainText: plainText)
            self.payload = .table(MarkdownTable(headers: [cell], alignments: [.left], rows: []))
        case .tool:
            let call = PeekToolCall(
                id: 0,
                name: plainText,
                detail: secondaryText,
                failed: isFailed,
                elapsedSeconds: nil,
                command: "")
            self.payload = .tool(call, isExpanded: false)
        case .toolGroup:
            let call = PeekToolCall(
                id: 0,
                name: plainText,
                detail: secondaryText,
                failed: isFailed,
                elapsedSeconds: nil,
                command: "")
            self.payload = .toolGroup(ToolGroupPayload(
                entries: [ToolGroupEntry(id: id, content: .tool(call), depth: 0)],
                isExpanded: false))
        case .diff:
            self.payload = .diff(DiffPayload(
                callID: id,
                path: secondaryText,
                operation: "edit",
                patch: plainText,
                added: 0,
                removed: 0,
                isPreview: false,
                truncated: false,
                depth: 0), isExpanded: false)
        case .thinking:
            self.payload = .thinking(ThinkingPayload(text: plainText))
        case .note:
            self.payload = .note(text: plainText, tone: isFailed ? .error : .info)
        case .status:
            let status: PeekTurn.Status = isFailed ? .failed : (PeekTurn.Status(rawValue: plainText.lowercased()) ?? .running)
            self.payload = .status(status)
        case .continuation:
            let kind = ContinuationKind(rawValue: plainText.lowercased()) ?? .checkpoint
            self.payload = .continuation(kind)
        case .fork:
            self.payload = .fork(ForkOrigin(sourceID: "", title: plainText))
        case .answerActions:
            self.payload = .answerActions(copyMarkdown: plainText)
        case .editFold:
            self.payload = .editFold(EditFoldMark(laterTurns: 0, isExpanded: false))
        case .narration:
            self.payload = .narration(NarrationPayload(
                messageID: id,
                markdown: plainText,
                excerpt: plainText,
                referenceDefinitions: "",
                hasMore: false,
                isExpanded: false))
        }
        self.depth = 0
        self.turnID = nil
        self.isMainTurnPrompt = (kind == .prompt && !isSidePrompt)
        self.promptSource = ""
    }

    func withSpacingAfter(_ spacing: CGFloat) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: payload,
            spacingAfter: spacing,
            revision: revision,
            depth: depth,
            turnID: turnID,
            isMainTurnPrompt: isMainTurnPrompt,
            promptSource: promptSource)
    }

    func withPayload(_ newPayload: Payload) -> TranscriptItem {
        TranscriptItem(
            id: id,
            payload: newPayload,
            spacingAfter: spacingAfter,
            revision: revision,
            depth: depth,
            turnID: turnID,
            isMainTurnPrompt: isMainTurnPrompt,
            promptSource: promptSource)
    }

    func withDepth(_ newDepth: Int) -> TranscriptItem {
        guard newDepth != depth else { return self }
        return TranscriptItem(
            id: id,
            payload: payload,
            spacingAfter: spacingAfter,
            revision: revision,
            depth: newDepth,
            turnID: turnID,
            isMainTurnPrompt: isMainTurnPrompt,
            promptSource: promptSource)
    }

    /// Flatten `PeekTurn`s into virtualized transcript items, parsing Markdown messages
    /// into prose runs, syntax-highlighted code blocks, and GFM tables.
    static func flatten(turns: [PeekTurn], includeAnswerActions: Bool = true) -> [TranscriptItem] {
        var result: [TranscriptItem] = []
        result.reserveCapacity(turns.count * 4)
        for turn in turns {
            let promptLabel = turn.side ? "/btw" : Self.promptLabel(forSource: turn.promptSource)
            result.append(TranscriptItem(
                id: "turn-\(turn.id)-prompt",
                payload: .prompt(
                    label: promptLabel,
                    text: turn.prompt,
                    isSide: turn.side),
                spacingAfter: 12,
                turnID: turn.turnID,
                promptSource: turn.promptSource))

            let lastBlockIndex = turn.blocks.indices.last
            for (blockIdx, block) in turn.blocks.enumerated() {
                switch block {
                case .markdown(let blockID, let text, let toUser):
                    let messageID = "turn-\(turn.id)\(toUser ? Narration.toUserMarker : "-md-")\(blockID)"
                    let parsed = TranscriptMarkdown.parseBlocks(text)
                    var codeGroupCounter = 0
                    var activeCodeGroupID: String?

                    for (subIdx, mdBlock) in parsed.enumerated() {
                        // A heading pulls the previous row of the same message further away.
                        if subIdx > 0, let before = TranscriptMarkdown.rowSpacingBefore(mdBlock), let prev = result.last {
                            result[result.count - 1] = prev.withSpacingAfter(max(prev.spacingAfter, before))
                        }
                        switch mdBlock {
                        case .prose(let proseMD, let refDefs, let indent, let quoteCopyText):
                            activeCodeGroupID = nil
                            result.append(TranscriptItem(
                                id: "\(messageID)-\(subIdx)",
                                payload: .prose(
                                    markdown: proseMD,
                                    referenceDefinitions: refDefs,
                                    copyMarkdown: text,
                                    indent: indent,
                                    quoteCopyText: quoteCopyText),
                                spacingAfter: TranscriptMarkdown.rowSpacingAfter(mdBlock)))
                        case .codeBlock(let lang, let code, let fullCode, let chunkIdx, let totalChunks, let indent):
                            if chunkIdx == 0 {
                                activeCodeGroupID = "\(messageID)-code-\(codeGroupCounter)"
                                codeGroupCounter += 1
                            }
                            let isLastChunk = (chunkIdx == totalChunks - 1)
                            result.append(TranscriptItem(
                                id: "\(messageID)-\(subIdx)",
                                payload: .codeBlock(
                                    language: lang,
                                    code: code,
                                    fullCopyCode: fullCode,
                                    showHeader: chunkIdx == 0,
                                    groupID: totalChunks > 1 ? activeCodeGroupID : nil,
                                    indent: indent),
                                spacingAfter: isLastChunk ? 10 : 0))
                        case .table(let table):
                            activeCodeGroupID = nil
                            result.append(TranscriptItem(
                                id: "\(messageID)-\(subIdx)",
                                payload: .table(table),
                                spacingAfter: TranscriptMarkdown.rowSpacingAfter(mdBlock)))
                        }
                    }

                    if includeAnswerActions,
                       blockIdx == lastBlockIndex,
                       !parsed.isEmpty,
                       !text.isEmpty,
                       turn.status != .running,
                       let last = result.last
                    {
                        if case .prose(let md, let refDefs, let copyMD, _, let indent, nil) = last.payload,
                           indent.quoteDepth == 0
                        {
                            result[result.count - 1] = TranscriptItem(
                                id: last.id,
                                payload: .prose(
                                    markdown: md,
                                    referenceDefinitions: refDefs,
                                    copyMarkdown: copyMD,
                                    showCopyButton: true,
                                    indent: indent,
                                    quoteCopyText: nil),
                                spacingAfter: last.spacingAfter,
                                revision: last.revision,
                                depth: last.depth,
                                turnID: last.turnID)
                        } else {
                            result[result.count - 1] = last.withSpacingAfter(4)
                            result.append(TranscriptItem(
                                id: "\(messageID)-actions",
                                payload: .answerActions(copyMarkdown: text),
                                spacingAfter: 10))
                        }
                    }

                case .steering(let blockID, let text, let source):
                    result.append(TranscriptItem(
                        id: "turn-\(turn.id)-steer-\(blockID)",
                        payload: .prompt(
                            label: Self.promptLabel(forSource: source),
                            text: text,
                            isSide: false),
                        spacingAfter: 12,
                        isMainTurnPrompt: false,
                        promptSource: source))

                case .tool(let call):
                    result.append(TranscriptItem(
                        id: "turn-\(turn.id)-tool-\(call.id)",
                        payload: .tool(call, isExpanded: false),
                        spacingAfter: 4))
                }
            }

            if turn.status == .failed, let errorText = turn.error, !errorText.isEmpty {
                result.append(TranscriptItem(
                    id: "turn-\(turn.id)-error",
                    payload: .note(text: errorText, tone: .error),
                    spacingAfter: 6))
            }

            if turn.status != .complete {
                result.append(TranscriptItem(
                    id: "turn-\(turn.id)-status",
                    payload: .status(turn.status),
                    spacingAfter: 22))
            } else if !result.isEmpty {
                let last = result.removeLast()
                result.append(last.withSpacingAfter(28))
            }
        }
        return result
    }
}
