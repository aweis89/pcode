import Foundation

/// An assistant message shown demoted because a tool call or edit followed it in the same
/// turn: one dimmed row clamped to two lines, which expands back into the message's own rows.
struct NarrationPayload: Equatable {
    /// Stable key of the message (the id prefix its rows share); expand state is keyed by it.
    let messageID: String
    /// The whole message's Markdown, for copy.
    let markdown: String
    /// Markdown the collapsed row draws: the first prose row, or a one-line stand-in when the
    /// message opens with a code block or table.
    let excerpt: String
    let referenceDefinitions: String
    /// True when the message has rows beyond the excerpt (more prose, a code block, a table),
    /// so it can expand even when the excerpt itself fits in two lines.
    let hasMore: Bool
    /// True for the small "Show less" header above an expanded message's own rows.
    let isExpanded: Bool
}

/// Pure projection that demotes intermediary assistant messages.
///
/// Whether a message is intermediary is purely structural, never a judgement on its text:
/// it is when at least one tool call or edit row follows it before the turn ends. The turn's
/// last message (nothing tool-like after it) is the answer and passes through untouched, as
/// does every message until a tool row shows up after it.
///
/// One message with tools after it is still an answer: the first one written after a mid-turn
/// steering message, with no tool call in between. The user spoke and this is the reply, even
/// when the model then goes back to work.
enum Narration {
    struct Projection {
        let items: [TranscriptItem]
        /// Maps each folded message row ID to the narration row that stands in for it.
        let narrationIDByRawItemID: [String: String]
    }

    static let itemIDPrefix = "narration-"

    static func itemID(forMessageID messageID: String) -> String {
        itemIDPrefix + messageID
    }

    /// In the ID of a message sent with `message_user`, so every row of it says so.
    static let toUserMarker = "-told-"

    /// Whether the model sent this message to the user on purpose. It is never a note on the
    /// way into a tool call: it stays in full wherever the turn goes next.
    static func isToUser(messageID: String) -> Bool { messageID.contains(toUserMarker) }

    /// The same, of a `Message` or `TextDelta` as the host sends and journals it.
    static func isToUser(record: [String: Any]) -> Bool { record["phase"] as? String == "to_user" }

    /// The message a row belongs to, or nil for rows that are not assistant Markdown.
    ///
    /// A message's rows share an id prefix and differ in the last component:
    /// `turn-<t>-md-<block>-<n>` / `-actions` when replayed, `<message>-b<n>` / `-actions`
    /// while streaming. Only top-level rows count; a sub-agent's text is never demoted here.
    static func messageID(for item: TranscriptItem) -> String? {
        guard item.depth == 0 else { return nil }
        switch item.kind {
        case .prose, .codeBlock, .figure, .table, .answerActions:
            break
        default:
            return nil
        }
        guard let dash = item.id.lastIndex(of: "-") else { return item.id }
        return String(item.id[..<dash])
    }

    /// Rows that start a new turn (a prompt, steering included, or a continuation).
    static func isTurnBoundary(_ item: TranscriptItem) -> Bool {
        switch item.kind {
        case .prompt, .continuation: return true
        default: return false
        }
    }

    /// A user message that joined a running turn, as opposed to the prompt that started it.
    /// `!command` rows share the flags, but a tool row follows them, never a reply.
    /// A local stand-in has not reached the model yet, so nothing after it replies to it.
    static func isSteeringPrompt(_ item: TranscriptItem) -> Bool {
        guard case .prompt(_, _, let isSide) = item.payload else { return false }
        return !isSide && !item.isMainTurnPrompt && !item.id.hasPrefix(LocalPrompt.idPrefix)
    }

    static func isToolLike(_ item: TranscriptItem) -> Bool {
        switch item.payload {
        case .tool(let call, _):
            // `/btw` threads append a synthetic `.tool` row for running/error status;
            // it is not a tool call and must never demote the `/btw` answer above it.
            if item.id.hasPrefix("btw-") && item.id.hasSuffix("-status") { return false }
            // `JobFinished` is a delayed background-shell completion notice, not a tool
            // invocation by the model; arriving after a final answer must not demote it.
            if call.isJobFinished { return false }
            return true
        case .diff: return true
        // Steps that were only thoughts called nothing (`EarlierSteps`).
        case .toolGroup(let group): return !group.isBareHeading && !(group.section != nil && group.entries.isEmpty)
        default: return false
        }
    }

    static func project(rawItems: [TranscriptItem], expandedIDs: Set<String>) -> Projection {
        let count = rawItems.count
        guard count > 1 else { return Projection(items: rawItems, narrationIDByRawItemID: [:]) }

        // toolAfter[i]: a tool-like row follows row i before its turn ends.
        var toolAfter = [Bool](repeating: false, count: count)
        var seenTool = false
        for index in stride(from: count - 1, through: 0, by: -1) {
            toolAfter[index] = seenTool
            let item = rawItems[index]
            if isTurnBoundary(item) || !item.inlineQuestions.isEmpty {
                seenTool = false
            } else if isToolLike(item) {
                seenTool = true
            }
        }
        guard toolAfter.contains(true) else { return Projection(items: rawItems, narrationIDByRawItemID: [:]) }

        var out: [TranscriptItem] = []
        out.reserveCapacity(count)
        var map: [String: String] = [:]
        var chunkCountByID: [String: Int] = [:]
        // True from a steering prompt until its reply, or until a tool call shows the model
        // carried on without one. A sub-agent's nested calls say nothing about that.
        var awaitingSteeringReply = false
        var index = 0
        while index < count {
            guard let key = messageID(for: rawItems[index]) else {
                let item = rawItems[index]
                if isSteeringPrompt(item) {
                    awaitingSteeringReply = true
                } else if isTurnBoundary(item) || (item.depth == 0 && isToolLike(item)) {
                    awaitingSteeringReply = false
                }
                out.append(item)
                index += 1
                continue
            }
            var end = index + 1
            while end < count, messageID(for: rawItems[end]) == key {
                end += 1
            }
            let rows = rawItems[index..<end]
            index = end
            let repliesToSteering = awaitingSteeringReply
            awaitingSteeringReply = false
            guard toolAfter[end - 1], !repliesToSteering, !isToUser(messageID: key) else {
                out.append(contentsOf: rows)
                continue
            }
            // A message split by a tool row (a late delta after the call started) shows as
            // two chunks; keep their stand-in IDs unique.
            var narrationID = itemID(forMessageID: key)
            if let seen = chunkCountByID[narrationID] {
                chunkCountByID[narrationID] = seen + 1
                narrationID += "#\(seen + 1)"
            } else {
                chunkCountByID[narrationID] = 1
            }
            let isExpanded = expandedIDs.contains(narrationID)
            guard let payload = payload(for: rows, messageID: key, isExpanded: isExpanded) else {
                out.append(contentsOf: rows)
                continue
            }
            for row in rows {
                map[row.id] = narrationID
            }
            if isExpanded {
                out.append(TranscriptItem(id: narrationID, payload: .narration(payload), spacingAfter: 2))
                out.append(contentsOf: rows)
            } else {
                out.append(TranscriptItem(id: narrationID, payload: .narration(payload), spacingAfter: collapsedSpacingAfter))
            }
        }
        return Projection(items: out, narrationIDByRawItemID: map)
    }

    /// The current turn's answer as displayed: the message ID and first row of its last
    /// top-level assistant message, or nil while there is none (the turn has no message yet,
    /// or a tool call follows its last one, making that message narration).
    ///
    /// Same structural rule as `project`, read from the end so it is cheap enough to ask on
    /// every streamed frame: only the current turn's rows are scanned.
    static func latestAnswerStart(in items: [TranscriptItem]) -> (messageID: String, index: Int)? {
        var answer: (messageID: String, index: Int)?
        for index in items.indices.reversed() {
            let item = items[index]
            if let key = messageID(for: item) {
                if let found = answer, found.messageID != key { break }
                answer = (key, index)
                continue
            }
            if answer != nil || isTurnBoundary(item) { break }
            if isToolLike(item) { return nil }
        }
        return answer
    }

    /// Gap below a collapsed note, tighter than prose so a busy stretch of a turn reads compact.
    static let collapsedSpacingAfter: CGFloat = 6

    /// Build the stand-in for one message's rows, or nil when it has nothing to show.
    static func payload(
        for rows: ArraySlice<TranscriptItem>,
        messageID: String,
        isExpanded: Bool
    ) -> NarrationPayload? {
        let content = rows.filter { $0.kind != .answerActions }
        guard let first = content.first else { return nil }

        var excerpt = ""
        var referenceDefinitions = ""
        switch first.payload {
        case .prose(let markdown, let refDefs, _, _, _, _):
            excerpt = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            referenceDefinitions = refDefs
        case .codeBlock(let language, let code, _, _, _, _):
            excerpt = codeExcerpt(language: language, code: code)
        case .table(let table):
            excerpt = table.headers
                .map { $0.plainText.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
        default:
            break
        }
        guard !excerpt.isEmpty else { return nil }

        return NarrationPayload(
            messageID: messageID,
            markdown: fullMarkdown(of: rows),
            excerpt: excerpt,
            referenceDefinitions: referenceDefinitions,
            hasMore: content.count > 1,
            isExpanded: isExpanded)
    }

    /// One line standing in for a message that opens with code: its first non-empty line as a
    /// code span (plain text when the line itself has backticks).
    static func codeExcerpt(language: String?, code: String) -> String {
        let line = code
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let clipped = line.count > 160 ? String(line.prefix(160)) + "…" : line
        let label = (language?.isEmpty == false) ? "\(language!): " : ""
        if clipped.isEmpty { return label.isEmpty ? "" : String(label.dropLast(2)) }
        return clipped.contains("`") ? label + clipped : "\(label)`\(clipped)`"
    }

    /// The message's own Markdown: what its prose rows carry for copy, else rebuilt from rows.
    static func fullMarkdown(of rows: ArraySlice<TranscriptItem>) -> String {
        for row in rows {
            switch row.payload {
            case .prose(_, _, let copyMarkdown, _, _, _):
                if let copyMarkdown, !copyMarkdown.isEmpty { return copyMarkdown }
            case .answerActions(let copyMarkdown):
                if !copyMarkdown.isEmpty { return copyMarkdown }
            default:
                continue
            }
        }
        var parts: [String] = []
        for row in rows {
            switch row.payload {
            case .prose(let markdown, _, _, _, _, _):
                parts.append(markdown)
            case .codeBlock(let language, _, let fullCopyCode, let showHeader, _, _):
                // Every chunk of a split block carries the whole block; keep it once.
                guard showHeader else { continue }
                parts.append("```\(language ?? "")\n\(fullCopyCode)\n```")
            case .table(let table):
                parts.append(table.plainText)
            default:
                continue
            }
        }
        return parts.joined(separator: "\n\n")
    }
}
